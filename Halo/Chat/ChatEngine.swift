import Foundation
import Observation
import SwiftData
#if os(iOS)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
#endif

/// Orchestrates chat turns: streaming, tool loops, approvals, cost tracking and background handoff.
@MainActor
@Observable
final class ChatEngine {
    private(set) var live: [UUID: LiveTurn] = [:]
    /// Replies being written side by side (a compare), by reply message.
    private(set) var compareLive: [UUID: LiveTurn] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var currentRequests: [UUID: ChatRequest] = [:]
    /// Approvals the user gave while the conversation was still busy; they run when it frees up.
    private var queuedApprovals: [UUID: [(messageID: UUID, params: ApprovalParams)]] = [:]
    /// Conversations whose tool batch became fully resolved (e.g. a decline) while busy.
    private var continueWhenIdle = Set<UUID>()
    /// Conversations whose reply just handed off to `.background`; picked up if the app returned mid-drain.
    private var handedOff = Set<UUID>()
    /// Conversations the user stopped; they are not resumed automatically until the user acts again.
    private var userStopped = Set<UUID>()
    private(set) var isAppActive = true
    /// Chats started from Siri or Shortcuts, answered briefly while the shortcut waits.
    var briefChats = Set<UUID>()
    /// The latest partial render of an image being streamed, by tool message; gone once it's saved.
    var imagePreviews: [UUID: PlatformImage] = [:]

    let client: OpenRouterClient
    let catalog: ModelCatalog
    let settings: AppSettings
    let account: AccountStore
    let context: ModelContext
    @ObservationIgnored lazy var tools = ToolExecutor(engine: self)

    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    private var handoffTimer: Task<Void, Never>?
    private let maxRounds = 10

    init(client: OpenRouterClient, catalog: ModelCatalog, settings: AppSettings, account: AccountStore, context: ModelContext) {
        self.client = client
        self.catalog = catalog
        self.settings = settings
        self.account = account
        self.context = context
    }

    func isBusy(_ conversation: Conversation) -> Bool { tasks[conversation.id] != nil }
    /// The user pressed Stop on the chat's running turn (rather than iOS ending it in the background).
    func wasStoppedByUser(_ conversation: Conversation) -> Bool { userStopped.contains(conversation.id) }

    /// Returns once the chat has stopped working, including any follow-up turn that starts as one ends.
    func waitUntilIdle(_ conversation: Conversation) async {
        while let task = tasks[conversation.id] { await task.value }
    }
    func liveTurn(for conversation: Conversation) -> LiveTurn? { live[conversation.id] }

    // MARK: - Lookups

    func persona(for conversation: Conversation) -> Persona? {
        guard let pid = conversation.personaID else { return nil }
        let descriptor = FetchDescriptor<Persona>(predicate: #Predicate { $0.id == pid })
        return try? context.fetch(descriptor).first
    }

    func artifacts(in conversation: Conversation) -> [Artifact] {
        let cid: UUID? = conversation.id
        let descriptor = FetchDescriptor<Artifact>(predicate: #Predicate { $0.conversationID == cid }, sortBy: [SortDescriptor(\.createdAt)])
        return (try? context.fetch(descriptor)) ?? []
    }

    func artifact(id: UUID) -> Artifact? {
        let descriptor = FetchDescriptor<Artifact>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    func conversation(id: UUID) -> Conversation? {
        let descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    func message(id: UUID) -> Message? {
        let descriptor = FetchDescriptor<Message>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    func save() {
        do { try context.save() } catch { print("Save failed: \(error)") }
    }

    // MARK: - Public actions

    func send(text: String, media: [MediaItem], in conversation: Conversation) {
        guard !isBusy(conversation), let message = appendUserMessage(text: text, media: media, in: conversation) else { return }
        if settings.notifyWhenDone { NotificationService.requestAuthorization() }
        if settings.longChatMode == LongChatMode.summarize.rawValue,
           let usage = contextUsage(for: conversation), usage.fraction >= ContextBudget.autoSummarizeAt,
           canSummarize(conversation, before: message) {
            summarize(conversation, before: message, thenReply: true)
        } else {
            startTurn(conversation)
        }
    }

    /// Adds the user's message at the end of the branch on screen; nil when there's nothing to send.
    private func appendUserMessage(text: String, media: [MediaItem], in conversation: Conversation) -> Message? {
        userStopped.remove(conversation.id)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !media.isEmpty else { return nil }
        let message = Message(role: .user, text: trimmed)
        message.media = media
        conversation.append(message)
        context.insert(message)
        conversation.updatedAt = .now
        conversation.isArchived = false
        if !conversation.titleIsSet, conversation.title == "New chat" {
            conversation.title = TitleExtractor.fallback(from: trimmed.isEmpty ? (media.first?.originalName ?? "Attachment") : trimmed)
        }
        save()
        Haptics.send()
        return message
    }

    // MARK: - Compare

    /// Sends one message to several models at once. Their replies are siblings under it, written
    /// side by side; the first model's stays on screen until another is chosen. Tools are left out,
    /// so the replies stay one message each and nothing needs approving several times over.
    func sendCompare(text: String, media: [MediaItem], models: [String], in conversation: Conversation) {
        guard !isBusy(conversation), models.count > 1,
              let user = appendUserMessage(text: text, media: media, in: conversation) else { return }
        user.isCompare = true
        let chosen = conversation.modelID
        var jobs: [(reply: Message, model: String, request: ChatRequest)] = []
        for model in models {
            // The builder reads the chat's model and branch, so point both at this reply's.
            conversation.modelID = model
            conversation.activeLeafID = user.id
            let builder = RequestBuilder(conversation: conversation, persona: persona(for: conversation), settings: settings,
                                         catalog: catalog, artifacts: artifacts(in: conversation), includeTitleInstruction: false)
            var request = builder.build()
            if request.tools != nil { request.toolChoice = "none" }
            let reply = Message(role: .assistant, modelID: model, status: .streaming)
            conversation.attach(reply, under: user.id)
            context.insert(reply)
            if builder.searchMode != .off { reply.searchConfig = builder.effectiveSearchConfig }
            jobs.append((reply, model, request))
        }
        conversation.modelID = models.contains(chosen) ? chosen : models[0]
        conversation.activeLeafID = jobs.first { $0.model == conversation.modelID }?.reply.id
        save()
        let id = conversation.id
        tasks[id] = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for job in jobs {
                    group.addTask { await self?.streamCompare(job.reply, model: job.model, request: job.request, in: conversation) }
                }
            }
            guard let self else { return }
            self.tasks[id] = nil
            self.save()
            if !self.userStopped.contains(id) { Haptics.success() }
            Task { await self.account.refresh() }
        }
    }

    private func streamCompare(_ reply: Message, model: String, request: ChatRequest, in conversation: Conversation) async {
        let live = LiveTurn(conversationID: conversation.id)
        live.smooth = settings.smoothStreaming
        live.beginMessage(reply.id)
        // A compare's replies think too; say so while they do (same as the turn's own stream).
        if let effort = request.reasoning?.effort, effort != "none" { live.phase = .reasoning }
        compareLive[reply.id] = live
        defer {
            live.stop()
            compareLive[reply.id] = nil
        }
        do {
            let outcome = try await stream(request, live: live, titleEnabled: false)
            await live.drain()
            apply(outcome, to: reply, in: conversation)
            // Kept as asked for (not the dated id the reply came back with), so choosing it continues with that model.
            reply.modelID = model
            if outcome.text.isEmpty, outcome.finishReason == "length" {
                reply.status = .failed
                reply.errorText = "The model used its whole budget thinking. Try a lower reasoning effort."
            }
        } catch {
            if isCancellation(error) { live.freeze() } else { await live.drain() }
            reply.text = live.displayed
            reply.reasoning = live.reasoning
            if isCancellation(error) {
                reply.status = .cancelled
            } else {
                reply.status = .failed
                reply.errorText = (error as? OpenRouterError)?.description(tier: ServiceTier(rawValue: request.serviceTier ?? "") ?? .standard)
                    ?? error.localizedDescription
            }
        }
        save()
    }

    /// Continues the chat from one of a compare's replies, with its model.
    func choose(_ reply: Message, in conversation: Conversation) {
        guard !isBusy(conversation) else { return }
        conversation.showBranch(through: reply)
        if let model = reply.modelID { conversation.switchModel(to: model) }
        save()
        Haptics.selection()
    }

    func stop(_ conversation: Conversation) {
        userStopped.insert(conversation.id)
        tasks[conversation.id]?.cancel()
        Haptics.tap()
    }

    /// Cancels the conversation's running turn and waits until it has fully wound down
    /// (so the conversation can be deleted without the turn touching deleted models).
    func stopAndWait(_ conversation: Conversation) async {
        let id = conversation.id
        userStopped.insert(id)
        if let task = tasks[id] {
            task.cancel()
            await task.value
        }
        queuedApprovals[id] = nil
        continueWhenIdle.remove(id)
    }

    /// Re-runs the reply to the user message preceding `message`, optionally with another model.
    /// The old reply stays as another branch unless it only holds a failure.
    func regenerate(_ message: Message, in conversation: Conversation, modelID: String? = nil) {
        guard !isBusy(conversation) else { return }
        conversation.threadIfNeeded()
        let ordered = conversation.orderedMessages
        guard let idx = ordered.firstIndex(where: { $0.id == message.id }) else { return }
        guard let userIdx = ordered[..<idx].lastIndex(where: { $0.role == .user }) else { return }
        userStopped.remove(conversation.id)
        let reply = ordered[(userIdx + 1)...]
        let onlyFailures = reply.allSatisfy { $0.role == .assistant && ($0.status == .failed || ($0.text.isEmpty && $0.toolCalls.isEmpty)) }
        if let first = reply.first, onlyFailures {
            conversation.deleteBranch(from: first, in: context)
        }
        conversation.activeLeafID = ordered[userIdx].id
        if let modelID { conversation.switchModel(to: modelID) }
        save()
        Haptics.tap()
        startTurn(conversation)
    }

    /// Retries after a failure at the end of the conversation. A failure after tool results only
    /// redoes the last step, so images, code runs and other tool work aren't paid for again.
    func retry(_ failure: Message, in conversation: Conversation) {
        guard !isBusy(conversation), failure.role == .assistant, failure.status == .failed,
              conversation.orderedMessages.last?.id == failure.id else { return }
        userStopped.remove(conversation.id)
        conversation.deleteBranch(from: failure, in: context)
        save()
        Haptics.tap()
        startTurn(conversation)
    }

    /// Sends an edited copy of a user message on a new branch. The original and its replies stay one tap away.
    func edit(_ message: Message, to text: String, in conversation: Conversation) {
        guard !isBusy(conversation), message.role == .user else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != message.text, !trimmed.isEmpty || !message.media.isEmpty else { return }
        userStopped.remove(conversation.id)
        conversation.threadIfNeeded()
        let edited = Message(role: .user, text: trimmed)
        edited.media = message.media
        conversation.attach(edited, under: message.parentID)
        context.insert(edited)
        conversation.updatedAt = .now
        conversation.isArchived = false
        save()
        Haptics.send()
        startTurn(conversation)
    }

    /// Switches to the branch that goes through `message` (an edit or an earlier reply).
    func showBranch(through message: Message, in conversation: Conversation) {
        guard !isBusy(conversation) else { return }
        conversation.showBranch(through: message)
        save()
        Haptics.selection()
    }

    /// Called from an approval card.
    func resolveApproval(_ toolMessage: Message, approve: Bool, params: ApprovalParams, in conversation: Conversation) {
        guard var state = toolMessage.toolState, state.status == .awaitingApproval else { return }
        userStopped.remove(conversation.id)
        if !approve {
            let isShell = state.name == ToolName.shell.rawValue || state.name == ToolName.runCommand.rawValue
            state.status = .declined
            state.summary = isShell ? "Denied" : "Skipped"
            toolMessage.toolState = state
            toolMessage.text = isShell
                ? "The user denied this command, so it did not run. Don't retry it; ask what they'd like instead."
                : "The user declined this request. Ask if they want something different."
            save()
            Haptics.tap()
            if isBusy(conversation) { continueWhenIdle.insert(conversation.id) } else { continueIfReady(conversation) }
            return
        }
        state.approval = params
        state.status = .running
        toolMessage.toolState = state
        save()
        Haptics.send()
        if isBusy(conversation) {
            // Another tool (or approval) is still running in this chat: run this one right after it.
            queuedApprovals[conversation.id, default: []].append((toolMessage.id, params))
            return
        }
        launchApproved([(toolMessage.id, params)], in: conversation)
    }

    private func launchApproved(_ items: [(messageID: UUID, params: ApprovalParams)], in conversation: Conversation) {
        launch(conversation) { [weak self] live in
            guard let self else { return }
            live.phase = .runningTools
            var pending = items
            while !pending.isEmpty {
                let item = pending.removeFirst()
                if let msg = self.message(id: item.messageID) {
                    if Task.isCancelled { self.tools.markStopped(msg) }
                    else { await self.tools.runApproved(msg, params: item.params, in: conversation) }
                }
                pending += self.queuedApprovals.removeValue(forKey: conversation.id) ?? []
            }
            if self.allToolCallsResolved(conversation) {
                await self.runLoop(conversation, live: live)
            }
        }
    }

    // MARK: - Long chats

    func contextUsage(for conversation: Conversation) -> ContextUsage? {
        ContextBudget.usage(path: conversation.orderedMessages, limit: catalog.model(conversation.modelID)?.contextLength)
    }

    /// Whether there's a finished exchange to summarize before `anchor` (or the end of the branch).
    func canSummarize(_ conversation: Conversation, before anchor: Message? = nil) -> Bool {
        var path = conversation.orderedMessages
        if let anchor {
            guard let i = path.firstIndex(where: { $0.id == anchor.id }) else { return false }
            path = Array(path[..<i])
        }
        // Not in the middle of a tool round: its results would end up on the wrong side of the summary.
        if let last = path.last, last.role == .tool || !last.toolCalls.isEmpty { return false }
        return ContextBudget.liveHistory(path).messages.filter { $0.role == .user || $0.role == .assistant }.count >= 2
    }

    /// Replaces the messages before `anchor` (or the whole branch) with a summary the model writes,
    /// so the chat fits the context window again. With `thenReply`, the turn continues afterwards.
    func summarize(_ conversation: Conversation, before anchor: Message? = nil, thenReply: Bool = false) {
        guard !isBusy(conversation), canSummarize(conversation, before: anchor) else { return }
        userStopped.remove(conversation.id)
        launch(conversation) { [weak self] live in
            guard let self else { return }
            let ok = await self.writeSummary(conversation, before: anchor, live: live, thenReply: thenReply)
            if ok, thenReply, !Task.isCancelled { await self.runLoop(conversation, live: live) }
        }
    }

    /// After a reply failed because the chat no longer fits: summarize, then send the last message again.
    /// Returns false when there's nothing before that message to summarize.
    @discardableResult
    func summarizeAndRetry(_ failure: Message, in conversation: Conversation) -> Bool {
        guard !isBusy(conversation), failure.role == .assistant, failure.status == .failed,
              conversation.orderedMessages.last?.id == failure.id else { return false }
        conversation.threadIfNeeded()
        let path = conversation.orderedMessages
        guard let userIdx = path.lastIndex(where: { $0.role == .user }) else { return false }
        let user = path[userIdx]
        guard canSummarize(conversation, before: user) else { return false }
        // Keep any completed tools after the question, just as a regular retry does.
        conversation.deleteBranch(from: failure, in: context)
        save()
        summarize(conversation, before: user, thenReply: true)
        return true
    }

    /// Takes a summary out again; the full history is sent from then on.
    func removeSummary(_ summary: Message, in conversation: Conversation) {
        guard !isBusy(conversation), summary.role == .system else { return }
        conversation.unlink(summary, in: context)
        save()
        Haptics.tap()
    }

    private struct EmptySummary: LocalizedError {
        var errorDescription: String? { "The model returned an empty summary." }
    }

    private func writeSummary(_ conversation: Conversation, before anchor: Message?, live: LiveTurn, thenReply: Bool) async -> Bool {
        let builder = RequestBuilder(conversation: conversation, persona: persona(for: conversation), settings: settings,
                                     catalog: catalog, artifacts: artifacts(in: conversation), includeTitleInstruction: false)
        let request = builder.buildSummaryRequest(excluding: anchor?.id)
        let summary = Message(role: .system, modelID: conversation.modelID, status: .streaming)
        if let anchor { conversation.insert(summary, before: anchor) } else { conversation.append(summary) }
        context.insert(summary)
        save()
        live.beginMessage(summary.id)
        do {
            let outcome = try await stream(request, live: live, titleEnabled: false)
            await live.drain()
            let text = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw EmptySummary() }
            summary.text = text
            summary.generationID = outcome.generationID
            summary.provider = outcome.provider
            if let m = outcome.model { summary.modelID = m }
            summary.usage = outcome.usage
            summary.latency = outcome.latency
            summary.firstDeltaLatency = outcome.firstDeltaLatency
            summary.duration = outcome.duration
            summary.status = .complete
            if let usage = outcome.usage {
                record(cost: usage.cost ?? 0, kind: .chat, model: summary.modelID ?? conversation.modelID,
                       conversation: conversation, message: summary, usage: usage)
            }
            conversation.updatedAt = .now
            save()
            Haptics.success()
            return true
        } catch {
            await live.drain()
            conversation.unlink(summary, in: context)
            let stoppedByUser = userStopped.contains(conversation.id)
            if thenReply && !stoppedByUser {
                // Leave an error under the message so it can be retried.
                let failed = Message(role: .assistant, modelID: conversation.modelID, status: .failed)
                failed.errorText = live.handingOff
                    ? "Halo was closed while it summarized this chat. Try again."
                    : "Couldn't summarize the chat: \(error.localizedDescription)"
                conversation.append(failed)
                context.insert(failed)
                Haptics.error()
            } else if !stoppedByUser && !isCancellation(error) {
                Haptics.error()
                AppModel.shared.showToast("Couldn't summarize: \(error.localizedDescription)")
            }
            save()
            return false
        }
    }

    // MARK: - Turn management

    private func startTurn(_ conversation: Conversation) {
        launch(conversation) { [weak self] live in
            await self?.runLoop(conversation, live: live)
        }
    }

    private func launch(_ conversation: Conversation, _ body: @escaping (LiveTurn) async -> Void) {
        guard tasks[conversation.id] == nil else { return }
        let turn = LiveTurn(conversationID: conversation.id)
        turn.smooth = settings.smoothStreaming
        live[conversation.id] = turn
        tasks[conversation.id] = Task { [weak self] in
            await body(turn)
            guard let self else { return }
            turn.stop()
            self.tasks[conversation.id] = nil
            self.live[conversation.id] = nil
            self.currentRequests[conversation.id] = nil
            self.rounds[conversation.id] = nil
            self.save()
            self.endBackgroundTaskIfIdle()
            self.turnDidEnd(conversation)
            Task { await self.account.refresh() }
        }
    }

    /// Picks up approvals or continuations that arrived while the turn was running.
    private func turnDidEnd(_ conversation: Conversation) {
        let id = conversation.id
        let queued = queuedApprovals.removeValue(forKey: id) ?? []
        if userStopped.contains(id) {
            continueWhenIdle.remove(id)
            for item in queued {
                if let msg = message(id: item.messageID) { tools.markStopped(msg) }
            }
            markStoppedAfterTools(conversation)
            save()
            // A video being rendered is paid for and carries on: keep watching it, off the turn.
            tools.resumeVideoJobs()
            return
        }
        if !queued.isEmpty {
            continueWhenIdle.remove(id)
            handedOff.remove(id)
            launchApproved(queued, in: conversation)
        } else if continueWhenIdle.remove(id) != nil {
            handedOff.remove(id)
            continueIfReady(conversation)
        } else if handedOff.remove(id) != nil, isAppActive {
            // The app came back while the handoff was draining, so `appDidBecomeActive` ran before
            // this turn freed up. Pick the background reply up now instead of leaving it spinning.
            resumeBackgroundReplies()
        }
    }

    /// A chat stopped right after its tools ran ends on their results, which would read as "ready to
    /// continue" at the next launch (the stop itself isn't saved). An empty stopped reply records it.
    private func markStoppedAfterTools(_ conversation: Conversation) {
        guard conversation.modelContext != nil else { return }
        let path = conversation.orderedMessages
        guard path.last?.role == .tool else { return }
        // A card still waiting for approval can continue the chat when approved; leave it reachable.
        let batch = path.reversed().prefix { $0.role == .tool }
        guard !batch.contains(where: { $0.toolState?.status == .awaitingApproval }) else { return }
        let stopped = Message(role: .assistant, modelID: conversation.modelID, status: .cancelled)
        conversation.append(stopped)
        context.insert(stopped)
    }

    private func continueIfReady(_ conversation: Conversation) {
        guard allToolCallsResolved(conversation), !isBusy(conversation) else { return }
        startTurn(conversation)
    }

    /// True when the last assistant tool-call batch has no pending/running tools.
    func allToolCallsResolved(_ conversation: Conversation) -> Bool {
        let ordered = conversation.orderedMessages
        guard let lastAssistant = ordered.last(where: { $0.role == .assistant }), !lastAssistant.toolCalls.isEmpty else { return false }
        let toolMsgs = ordered.filter { $0.role == .tool && $0.sortIndex > lastAssistant.sortIndex }
        let ids = Set(toolMsgs.compactMap(\.toolCallID))
        guard lastAssistant.toolCalls.allSatisfy({ ids.contains($0.id) }) else { return false }
        return toolMsgs.allSatisfy { m in
            guard let s = m.toolState?.status else { return true }
            return s != .awaitingApproval && s != .running
        }
    }

    /// A reply that was being written on the background session, picked up again by a turn.
    struct Adoption {
        var message: Message
        var job: BackgroundRunner.Job
        var events: AsyncThrowingStream<ChatStreamEvent, Error>
    }

    private func runLoop(_ conversation: Conversation, live: LiveTurn, adopting: Adoption? = nil) async {
        continueWhenIdle.remove(conversation.id)
        var adopting = adopting
        var round = 0
        while !Task.isCancelled {
            guard round < maxRounds else {
                // Without a reply at the end, the next launch would see unanswered tool results and carry on.
                let paused = Message(role: .assistant, modelID: conversation.modelID, status: .failed)
                paused.errorText = "Halo paused after \(maxRounds) tool steps in a row. Tap Try again to let it continue."
                conversation.append(paused)
                context.insert(paused)
                save()
                Haptics.warning()
                break
            }
            round += 1
            let assistant: Message
            let needsTitle: Bool
            let builder: RequestBuilder
            let events: AsyncThrowingStream<ChatStreamEvent, Error>
            let tier: ServiceTier
            /// Read from the background session rather than a stream of its own.
            let backgroundFed: Bool
            let adopted = adopting != nil
            if let adoption = adopting {
                // Continues a reply the background session kept writing while Halo was away.
                adopting = nil
                assistant = adoption.message
                needsTitle = adoption.job.titleEnabled ?? false
                builder = RequestBuilder(conversation: conversation, persona: persona(for: conversation), settings: settings,
                                         catalog: catalog, artifacts: artifacts(in: conversation), includeTitleInstruction: needsTitle,
                                         brief: briefChats.contains(conversation.id))
                tier = ServiceTier(rawValue: adoption.job.serviceTier ?? "") ?? .standard
                events = adoption.events
                backgroundFed = true
                assistant.status = .streaming
                live.beginMessage(assistant.id)
                // What arrived while away appears at once; `.caughtUp` turns smooth streaming back on.
                live.smooth = false
            } else {
                needsTitle = !conversation.titleIsSet
                assistant = Message(role: .assistant, modelID: conversation.modelID, status: .streaming)
                conversation.append(assistant)
                context.insert(assistant)
                live.beginMessage(assistant.id)

                builder = RequestBuilder(conversation: conversation, persona: persona(for: conversation), settings: settings,
                                         catalog: catalog, artifacts: artifacts(in: conversation), includeTitleInstruction: needsTitle,
                                         brief: briefChats.contains(conversation.id))
                let request = builder.build(excluding: assistant.id)
                currentRequests[conversation.id] = request
                // Thinking counts into the wait for the first token: while a reasoning effort is on,
                // say so from the start instead of the plain connecting spinner.
                if let effort = request.reasoning?.effort, effort != "none" { live.phase = .reasoning }
                tier = ServiceTier(rawValue: request.serviceTier ?? "") ?? .standard
                // Keeps host speed stats fresh for the next turn's routing without delaying this one.
                Task { await catalog.loadTiers(conversation.modelID) }
                if builder.searchMode != .off { assistant.searchConfig = builder.effectiveSearchConfig }
                if let viaSystem = streamThroughSystem(request, assistant: assistant, conversation: conversation, titleEnabled: needsTitle) {
                    events = viaSystem
                    backgroundFed = true
                } else {
                    events = client.streamChat(request)
                    backgroundFed = false
                }
            }
            rounds[conversation.id] = StreamingRound(messageID: assistant.id, titleEnabled: needsTitle, backgroundFed: backgroundFed)

            do {
                var outcome = try await stream(events, live: live, titleEnabled: needsTitle)
                await live.drain()
                live.toolDrafts = []
                rounds[conversation.id] = nil
                // The copy on the background session, if there was one, isn't needed any more.
                BackgroundRunner.shared.discard(assistant.id)
                if adopted {
                    // Started before Halo was opened again: its timings would skew the speed stats.
                    outcome.latency = nil
                    outcome.firstDeltaLatency = nil
                    outcome.duration = nil
                }
                apply(outcome, to: assistant, in: conversation)
                if needsTitle {
                    if let t = outcome.title, !t.isEmpty { conversation.title = t }
                    // A round that only called tools had no room for a title; the next round is asked again.
                    conversation.titleIsSet = outcome.title?.isEmpty == false || !outcome.text.isEmpty
                }
                save()
                if outcome.toolCalls.isEmpty {
                    if outcome.finishReason == "length" && outcome.text.isEmpty {
                        assistant.status = .failed
                        assistant.errorText = "The model used its whole budget thinking. Try a lower reasoning effort."
                    }
                    finishedReply(assistant, in: conversation)
                    break
                }
                live.phase = .runningTools
                let needsUser = await tools.execute(outcome.toolCalls, after: assistant, in: conversation)
                save()
                if needsUser {
                    live.phase = .waitingApproval
                    Haptics.warning()
                    if !isAppActive {
                        NotificationService.post(title: "Halo needs your OK", body: "A request in \"\(conversation.title)\" is waiting for you to approve it.", conversationID: conversation.id)
                    }
                    break
                }
            } catch {
                rounds[conversation.id] = nil
                // Halo left the screen: the reply carries on in the background session, from the copy
                // started as it left. A stream of its own that broke while Halo was away (the network
                // changed, iOS cut it off) also leaves the reply to that copy, when there is one.
                let handingOff = live.handingOff
                    || (!backgroundFed && !isAppActive && !isCancellation(error) && BackgroundRunner.shared.hasJob(assistant.id))
                // A stop ends the reply on what was on screen; a handoff keeps everything received.
                if isCancellation(error) && !handingOff { live.freeze() } else { await live.drain() }
                let partial = live.displayed
                if handingOff {
                    assistant.text = partial
                    assistant.reasoning = live.reasoning
                    assistant.status = .background
                    save()
                    BackgroundRunner.shared.release(assistant.id)
                    if !BackgroundRunner.shared.hasJob(assistant.id), let req = currentRequests[conversation.id] {
                        // No copy was started as Halo left. One started now, in the background, may be
                        // held by iOS; if it hasn't begun by the time Halo is opened, the reply starts over then.
                        handOff(request: req, assistant: assistant, conversation: conversation, inForeground: false)
                    }
                    // The copy may have finished already.
                    handedOff.insert(conversation.id)
                    DispatchQueue.main.async { BackgroundRunner.shared.drainPendingResults() }
                    break
                }
                BackgroundRunner.shared.discard(assistant.id)
                if error is BackgroundRunner.Interrupted {
                    // The background request was cut off (Halo was force-quit): write the reply again.
                    conversation.deleteBranch(from: assistant, in: context)
                    save()
                    continue
                }
                if !isCancellation(error), partial.isEmpty, builder.searchMode != .off, NativeSearchClash.matches(error),
                   !NativeSearchClash.contains(conversation.modelID) {
                    // The model's own search refused to run next to Halo's tools: try again at once
                    // through Exa, which later requests to this model use from the start.
                    NativeSearchClash.insert(conversation.modelID)
                    conversation.deleteBranch(from: assistant, in: context)
                    save()
                    continue
                }
                if !isCancellation(error), partial.isEmpty, builder.searchMode != .off, NativeSearchLimit.matches(error),
                   builder.effectiveSearchConfig != builder.effectiveSearchConfig.avoidingNativeSearch {
                    // Turned away while carrying the model's own search: try again at once through Exa,
                    // which this model keeps using for the next hour. Once it's on Exa this no longer
                    // matches, so a second 429 is shown rather than retried.
                    NativeSearchLimit.insert(conversation.modelID)
                    conversation.deleteBranch(from: assistant, in: context)
                    save()
                    continue
                }
                if isCancellation(error) {
                    assistant.text = partial
                    assistant.reasoning = live.reasoning
                    // Keep the stopped row so the user can regenerate even before the first token.
                    assistant.status = .cancelled
                } else {
                    assistant.text = partial
                    assistant.reasoning = live.reasoning
                    assistant.status = .failed
                    assistant.errorText = (error as? OpenRouterError)?.description(tier: tier) ?? error.localizedDescription
                    Haptics.error()
                }
                if needsTitle { conversation.titleIsSet = !partial.isEmpty }
                save()
                break
            }
        }
    }

    /// With "Stream through iOS" on, the reply's only request goes out on the background session from
    /// the start, and is read from there; nil to stream it normally.
    private func streamThroughSystem(_ request: ChatRequest, assistant: Message, conversation: Conversation,
                                     titleEnabled: Bool) -> AsyncThrowingStream<ChatStreamEvent, Error>? {
        #if os(iOS)
        guard settings.streamThroughSystem, isAppActive else { return nil }
        guard handOff(request: request, assistant: assistant, conversation: conversation, inForeground: true, titleEnabled: titleEnabled) else { return nil }
        guard let events = BackgroundRunner.shared.events(for: assistant.id) else {
            BackgroundRunner.shared.discard(assistant.id)
            return nil
        }
        return events
        #else
        return nil
        #endif
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return Task.isCancelled
    }

    private func finishedReply(_ assistant: Message, in conversation: Conversation) {
        Haptics.success()
        conversation.updatedAt = .now
        if !isAppActive, settings.notifyWhenDone {
            NotificationService.post(title: conversation.title, body: assistant.text.isEmpty ? "Reply ready" : assistant.text, conversationID: conversation.id)
        }
    }

    // MARK: - Streaming

    struct Outcome {
        var text = ""
        var reasoning = ""
        var reasoningDetails: [JSONValue] = []
        var toolCalls: [ToolCall] = []
        var annotations: [JSONValue] = []
        var usage: Usage?
        var finishReason: String?
        var generationID: String?
        var provider: String?
        var serviceTier: String?
        var model: String?
        var title: String?
        var latency: Double?
        var firstDeltaLatency: Double?
        var duration: Double?
    }

    /// Builds a reply's outcome from its stream events. Shared by the live stream and by replies saved
    /// from the background session's file while no one was watching.
    struct ReplyAccumulator {
        private(set) var outcome = Outcome()
        /// The thinking to show: the reasoning text, or the summaries of it when that's all the model sends.
        private(set) var shownReasoning = ""
        private var calls = ToolCallAccumulator()
        private var titles: TitleExtractor
        private let start = Date()

        /// What an event changed, for the live view.
        struct Change {
            var reasoning = false
            var text = ""
            var tools = false
        }

        init(titleEnabled: Bool) {
            titles = TitleExtractor(enabled: titleEnabled)
        }

        var toolDrafts: [(name: String, arguments: String)] { calls.drafts.map { ($0.name, $0.arguments) } }
        var lastToolName: String? { calls.drafts.last?.name }

        mutating func ingest(_ event: ChatStreamEvent) -> Change {
            var change = Change()
            switch event {
            case .generationID(let id):
                outcome.generationID = id
            case .keepAlive, .caughtUp:
                break
            case .chunk(let chunk):
                if outcome.generationID == nil { outcome.generationID = chunk.id }
                if let p = chunk.provider { outcome.provider = p }
                if let t = chunk.serviceTier { outcome.serviceTier = t }
                if let m = chunk.model { outcome.model = m }
                if let u = chunk.usage { outcome.usage = u }
                for choice in chunk.choices ?? [] {
                    if let d = choice.delta {
                        if outcome.firstDeltaLatency == nil,
                           d.reasoning?.isEmpty == false || d.reasoningDetails?.isEmpty == false
                            || d.content?.isEmpty == false || d.toolCalls?.isEmpty == false {
                            outcome.firstDeltaLatency = Date().timeIntervalSince(start)
                        }
                        if let r = d.reasoning, !r.isEmpty {
                            outcome.reasoning += r
                            shownReasoning = outcome.reasoning
                            change.reasoning = true
                        }
                        if let rd = d.reasoningDetails, !rd.isEmpty {
                            ReasoningDetailsMerger.merge(&outcome.reasoningDetails, rd)
                            if outcome.reasoning.isEmpty {
                                let summary = rd.compactMap { $0["summary"]?.stringValue ?? ($0["type"]?.stringValue == "reasoning.text" ? $0["text"]?.stringValue : nil) }.joined()
                                if !summary.isEmpty {
                                    shownReasoning += summary
                                    change.reasoning = true
                                }
                            }
                        }
                        if let content = d.content, !content.isEmpty {
                            if outcome.latency == nil { outcome.latency = Date().timeIntervalSince(start) }
                            let shown = titles.feed(content)
                            outcome.text += shown
                            change.text += shown
                        }
                        if let deltas = d.toolCalls, !deltas.isEmpty {
                            deltas.forEach { calls.add($0) }
                            change.tools = true
                        }
                        if let ann = d.annotations { outcome.annotations.append(contentsOf: ann) }
                    }
                    if let m = choice.message {
                        if let ann = m.annotations { outcome.annotations.append(contentsOf: ann) }
                    }
                    if let f = choice.finishReason { outcome.finishReason = f }
                }
            }
            return change
        }

        /// Ends the reply. `tail` is text the title reader held back, which the live view still needs.
        mutating func finish() -> (outcome: Outcome, tail: String) {
            let tail = titles.finish()
            outcome.text += tail
            if shownReasoning.count > outcome.reasoning.count { outcome.reasoning = shownReasoning }
            outcome.title = titles.title
            outcome.toolCalls = calls.finalized()
            outcome.duration = Date().timeIntervalSince(start)
            return (outcome, tail)
        }
    }

    private func stream(_ request: ChatRequest, live: LiveTurn, titleEnabled: Bool) async throws -> Outcome {
        try await stream(client.streamChat(request), live: live, titleEnabled: titleEnabled)
    }

    private func stream(_ events: AsyncThrowingStream<ChatStreamEvent, Error>, live: LiveTurn, titleEnabled: Bool) async throws -> Outcome {
        var reply = ReplyAccumulator(titleEnabled: titleEnabled)
        for try await event in events {
            if case .caughtUp = event { live.smooth = settings.smoothStreaming }
            let change = reply.ingest(event)
            if change.reasoning {
                live.reasoning = reply.shownReasoning
                if live.phase == .connecting { live.phase = .reasoning }
            }
            if !change.text.isEmpty { live.append(change.text) }
            if change.tools {
                live.toolDrafts = reply.toolDrafts
                if let name = reply.lastToolName { live.phase = .tool(name) }
            }
        }
        // Cancelling the task ends the stream quietly; surface it as an error so
        // stop / background handoff are handled instead of committing a "complete" reply.
        try Task.checkCancellation()
        let (outcome, tail) = reply.finish()
        if !tail.isEmpty { live.append(tail) }
        return outcome
    }

    private func apply(_ outcome: Outcome, to message: Message, in conversation: Conversation) {
        message.text = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
        message.reasoning = outcome.reasoning
        message.reasoningDetails = outcome.reasoningDetails
        message.toolCalls = outcome.toolCalls
        message.annotations = outcome.annotations
        if outcome.annotations.contains(where: { a in
            ((a["url_citation"] ?? a["web_search_citation"] ?? a)["url"]?.stringValue).map(GroundingLinks.isRedirect) == true
        }) {
            Task { [weak self] in
                guard let resolved = await GroundingLinks.resolve(outcome.annotations) else { return }
                guard let self, !message.isDeleted, message.modelContext != nil else { return }
                message.annotations = resolved
                self.save()
            }
        }
        message.generationID = outcome.generationID
        message.provider = outcome.provider
        message.serviceTier = outcome.serviceTier
        if let m = outcome.model { message.modelID = m }
        message.usage = outcome.usage
        message.latency = outcome.latency
        message.firstDeltaLatency = outcome.firstDeltaLatency
        message.duration = outcome.duration
        message.status = .complete
        if let usage = outcome.usage {
            record(cost: usage.cost ?? 0, kind: .chat, model: message.modelID ?? conversation.modelID, conversation: conversation, message: message, usage: usage)
        }
    }

    // MARK: - Read aloud

    private struct NothingToRead: LocalizedError {
        var errorDescription: String? { "There's no text to read." }
    }

    /// Speaks the replies with the voice model in pieces of up to 4,000 characters, handing each to
    /// `onChunk` as it's ready. The audio is kept on the last reply, so the next time it's free.
    @discardableResult
    func readAloud(_ messages: [Message], onChunk: @escaping (MediaItem) -> Void = { _ in }) async throws -> [MediaItem] {
        guard let owner = messages.last else { return [] }
        let cached = owner.spokenAudio
        if !cached.isEmpty, cached.allSatisfy({ FileManager.default.fileExists(atPath: MediaStore.url(for: $0).path) }) {
            cached.forEach(onChunk)
            return cached
        }
        let chunks = SpeechText.chunks(SpeechText.plain(messages.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")))
        guard !chunks.isEmpty else { throw NothingToRead() }
        let model = settings.speechModelID
        let voice = tools.speechVoice(nil, model: model)
        var items: [MediaItem] = []
        do {
            for chunk in chunks {
                try Task.checkCancellation()
                let result = try await tools.synthesize(chunk, voice: voice, instructions: nil, model: model)
                items.append(result.item)
                if let id = result.generationID { tools.recordSpeechCost(generationID: id, model: model, messageID: owner.id) }
                onChunk(result.item)
            }
            try Task.checkCancellation()
        } catch {
            // Half a reading isn't kept: the next tap starts over (what was made is still billed).
            items.forEach(MediaStore.delete)
            throw error
        }
        guard !owner.isDeleted, owner.modelContext != nil else {
            items.forEach(MediaStore.delete)
            return []
        }
        cached.forEach(MediaStore.delete)
        owner.spokenAudio = items
        save()
        return items
    }

    // MARK: - Costs

    func record(cost: Double, kind: UsageKind, model: String, conversation: Conversation?, message: Message?, usage: Usage? = nil) {
        let record = UsageRecord(kind: kind, modelID: model, cost: cost, conversationID: conversation?.id, messageID: message?.id,
                                 promptTokens: usage?.promptTokens ?? 0, completionTokens: usage?.completionTokens ?? 0,
                                 cachedTokens: usage?.cachedTokens ?? 0, reasoningTokens: usage?.reasoningTokens ?? 0)
        if let message, ModelSpeed.answerTokens(message) != nil {
            record.latency = message.latency
            record.duration = message.duration
        }
        context.insert(record)
        message?.cost += cost
        conversation?.totalCost += cost
    }

    // MARK: - App lifecycle & background handoff

    /// The reply a running turn is streaming, so it can be copied to the background session as Halo leaves.
    private struct StreamingRound {
        var messageID: UUID
        var titleEnabled: Bool
        /// Read from the background session already (picked up again, or "Stream through iOS").
        var backgroundFed: Bool
    }
    @ObservationIgnored private var rounds: [UUID: StreamingRound] = [:]

    /// Whether Halo is on screen. A launch by iOS in the background (to save a reply that finished)
    /// starts with no scene, so `isAppActive` isn't known yet.
    private var isInForeground: Bool {
        #if os(iOS)
        return UIApplication.shared.applicationState != .background && isAppActive
        #else
        return isAppActive
        #endif
    }

    /// Halo is leaving the screen (the phone is locked, or the user went home), while it's still in the
    /// foreground. Each reply that's streaming gets a copy of its request on the background session now:
    /// iOS runs that straight away, where one started once Halo is in the background may be held until
    /// the phone is charging on Wi-Fi. The reply keeps its own stream too; whichever is needed is kept.
    func appWillResignActive() {
        #if os(iOS)
        for (id, round) in rounds where tasks[id] != nil && !round.backgroundFed {
            guard let turn = live[id], turn.messageID == round.messageID, !turn.handingOff,
                  let request = currentRequests[id], let assistant = message(id: round.messageID),
                  !BackgroundRunner.shared.hasJob(round.messageID) else { continue }
            switch turn.phase {
            case .connecting, .reasoning, .writing, .tool:
                guard let conversation = self.conversation(id: id) else { continue }
                handOff(request: request, assistant: assistant, conversation: conversation, inForeground: true, titleEnabled: round.titleEnabled)
            case .runningTools, .waitingApproval:
                continue
            }
        }
        #endif
    }

    func appDidBecomeActive() {
        isAppActive = true
        handoffTimer?.cancel()
        handoffTimer = nil
        // Back before a reply needed its copy: its own stream is still going, so the copy is stopped
        // (a streamed request, so the model stops on it and billing does too, where the provider allows).
        for (id, round) in rounds where tasks[id] != nil && !round.backgroundFed && live[id]?.handingOff != true {
            BackgroundRunner.shared.discard(round.messageID)
        }
        BackgroundRunner.shared.drainPendingResults()
        resumeBackgroundReplies()
        tools.resumeVideoJobs()
        resumePendingToolCalls()
        // Background time is only needed while suspended; give it back now.
        endBackgroundTaskIfIdle(force: true)
        Task { await account.refresh() }
    }

    func appDidEnterBackground() {
        isAppActive = false
        #if os(iOS)
        guard !tasks.isEmpty else { return }
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "halo.reply") { [weak self] in
                // Called on the main thread; the task must be ended before this returns.
                MainActor.assumeIsolated {
                    self?.handOffAll()
                    self?.endBackgroundTaskIfIdle(force: true)
                }
            }
        }
        handoffTimer?.cancel()
        handoffTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 24_000_000_000)
            guard !Task.isCancelled else { return }
            self?.handOffAll()
        }
        #endif
        // A Mac keeps running in the background, so replies just carry on.
    }

    private func handOffAll() {
        for (id, turn) in live where tasks[id] != nil {
            switch turn.phase {
            case .connecting, .reasoning, .writing, .tool:
                turn.handingOff = true
                tasks[id]?.cancel()
            case .runningTools, .waitingApproval:
                tasks[id]?.cancel()   // tools (e.g. video polling) resume when the app returns
            }
        }
        // Give the loops a moment to save their replies.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.endBackgroundTaskIfIdle(force: true)
        }
    }

    private func endBackgroundTaskIfIdle(force: Bool = false) {
        #if os(iOS)
        guard backgroundTaskID != .invalid, force || tasks.isEmpty else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
        #endif
    }

    /// Starts the reply's request on the background session. False (with the reply marked failed when
    /// it was already waiting on it) when the request couldn't be made.
    @discardableResult
    private func handOff(request: ChatRequest, assistant: Message, conversation: Conversation,
                         inForeground: Bool, titleEnabled: Bool? = nil) -> Bool {
        do {
            let (urlRequest, body) = try client.backgroundChatRequest(request)
            let job = BackgroundRunner.Job(conversationID: conversation.id, messageID: assistant.id,
                                           titleEnabled: titleEnabled ?? rounds[conversation.id]?.titleEnabled ?? !conversation.titleIsSet,
                                           serviceTier: request.serviceTier, startedAt: .now, startedInForeground: inForeground)
            try BackgroundRunner.shared.enqueue(urlRequest, body: body, job: job)
            return true
        } catch {
            if assistant.status == .background {
                assistant.status = .failed
                assistant.errorText = "Couldn't continue in the background: \(error.localizedDescription)"
                save()
            }
            return false
        }
    }

    /// Picks up the replies left writing in the background: one still streaming is shown live again
    /// from where it is, one whose request never began (or was lost) starts over. Finished ones are
    /// saved by `applyBackgroundResult`.
    private func resumeBackgroundReplies() {
        let waiting = MessageStatus.background.rawValue
        let descriptor = FetchDescriptor<Message>(predicate: #Predicate { $0.statusRaw == waiting })
        guard let messages = try? context.fetch(descriptor), !messages.isEmpty else { return }
        let ids = messages.map(\.id)
        Task { [weak self] in
            for id in ids {
                let state = await BackgroundRunner.shared.state(of: id)
                guard let self, self.isAppActive, let message = self.message(id: id), message.status == .background,
                      let conversation = message.conversation, !self.isBusy(conversation) else { continue }
                switch state {
                case .finished:
                    BackgroundRunner.shared.drainPendingResults()
                case let .running(job, bytes):
                    let age = Date().timeIntervalSince(job.startedAt ?? .distantPast)
                    if bytes == 0 && age > 15 {
                        // iOS is holding it (it was started once Halo was already in the background).
                        self.startOver(message, in: conversation)
                    } else if let events = BackgroundRunner.shared.events(for: id) {
                        self.launch(conversation) { [weak self] live in
                            await self?.runLoop(conversation, live: live, adopting: Adoption(message: message, job: job, events: events))
                        }
                    }
                case let .missing(hadJob):
                    if hadJob {
                        self.startOver(message, in: conversation)
                    } else {
                        // From before this version of Halo, or its request is gone: say so rather than spend on it again unasked.
                        message.status = .failed
                        message.errorText = "Halo lost this reply while it was closed. Try again."
                        self.save()
                    }
                }
            }
        }
    }

    /// Writes a reply that was lost in the background again, now that Halo is open.
    private func startOver(_ message: Message, in conversation: Conversation) {
        BackgroundRunner.shared.discard(message.id)
        guard !isBusy(conversation), conversation.orderedMessages.last?.id == message.id else {
            message.status = .failed
            message.errorText = "Halo lost this reply while it was closed. Try again."
            save()
            return
        }
        conversation.deleteBranch(from: message, in: context)
        save()
        startTurn(conversation)
    }

    /// Saves a reply whose background request ended while no one was watching it. Returns false to
    /// leave it for later: its own stream is still writing it on screen, or it was cut off while Halo
    /// is away (it starts over when Halo is opened).
    func applyBackgroundResult(_ job: BackgroundRunner.Job, ending: BackgroundRunner.Ending) -> Bool {
        guard let message = message(id: job.messageID), let conversation = message.conversation else {
            BackgroundRunner.shared.discard(job.messageID)
            return true
        }
        if message.status == .streaming, live[conversation.id]?.messageID == message.id { return false }
        guard message.status == .background else {
            // Already dealt with (stopped, retried or deleted).
            BackgroundRunner.shared.discard(job.messageID)
            return true
        }
        let events: [ChatStreamEvent]
        do {
            events = try BackgroundRunner.shared.storedEvents(for: job.messageID, ending: ending)
        } catch is BackgroundRunner.Interrupted {
            guard isInForeground else { return false }
            startOver(message, in: conversation)
            return true
        } catch {
            BackgroundRunner.shared.discard(job.messageID)
            message.status = .failed
            message.errorText = (error as? OpenRouterError)?.description(tier: ServiceTier(rawValue: job.serviceTier ?? "") ?? .standard)
                ?? error.localizedDescription
            save()
            return true
        }
        let needsTitle = job.titleEnabled ?? !conversation.titleIsSet
        var reply = ReplyAccumulator(titleEnabled: needsTitle)
        for event in events { _ = reply.ingest(event) }
        var outcome = reply.finish().outcome
        // Its timings started before Halo knew; they'd skew the speed stats.
        outcome.latency = nil
        outcome.firstDeltaLatency = nil
        outcome.duration = nil
        apply(outcome, to: message, in: conversation)
        if needsTitle {
            if let t = outcome.title, !t.isEmpty { conversation.title = t }
            conversation.titleIsSet = outcome.title?.isEmpty == false || !outcome.text.isEmpty
        }
        if outcome.toolCalls.isEmpty, outcome.finishReason == "length", outcome.text.isEmpty {
            message.status = .failed
            message.errorText = "The model used its whole budget thinking. Try a lower reasoning effort."
        }
        conversation.updatedAt = .now
        BackgroundRunner.shared.discard(job.messageID)
        save()
        if settings.notifyWhenDone && !isInForeground {
            if outcome.toolCalls.isEmpty {
                NotificationService.post(title: conversation.title, body: outcome.text.isEmpty ? "Reply ready" : outcome.text, conversationID: conversation.id)
            } else {
                NotificationService.post(title: conversation.title, body: "Halo is ready to continue — open the app to run \(outcome.toolCalls.map(\.name).joined(separator: ", ")).", conversationID: conversation.id)
            }
        }
        if isInForeground { resumePendingToolCalls() }
        return true
    }

    /// Runs tool calls left unexecuted (e.g. a reply that finished in the background).
    func resumePendingToolCalls() {
        let descriptor = FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        guard let conversations = try? context.fetch(descriptor) else { return }
        for conversation in conversations.prefix(20) where !isBusy(conversation) && !userStopped.contains(conversation.id) {
            let ordered = conversation.orderedMessages
            guard let last = ordered.last else { continue }
            if last.role == .assistant, last.status == .complete, !last.toolCalls.isEmpty {
                let calls = last.toolCalls
                launch(conversation) { [weak self] live in
                    guard let self else { return }
                    live.phase = .runningTools
                    let needsUser = await self.tools.execute(calls, after: last, in: conversation)
                    self.save()
                    if !needsUser { await self.runLoop(conversation, live: live) }
                }
            } else if last.role == .tool, allToolCallsResolved(conversation) {
                startTurn(conversation)
            }
        }
    }
}
