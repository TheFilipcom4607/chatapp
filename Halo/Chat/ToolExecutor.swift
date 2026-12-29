import Foundation
import SwiftData
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Executes model tool calls and stores their results as `tool` messages.
@MainActor
final class ToolExecutor {
    unowned let engine: ChatEngine
    private var resumingJobs = Set<String>()
    /// Tool calls the user stopped mid-run; whatever they finish with later is dropped.
    private var stoppedTools = Set<UUID>()

    init(engine: ChatEngine) { self.engine = engine }

    private var client: OpenRouterClient { engine.client }
    private var settings: AppSettings { engine.settings }
    private var catalog: ModelCatalog { engine.catalog }

    /// Runs auto tools and creates approval cards for gated ones. Returns true if user input is needed.
    func execute(_ calls: [ToolCall], after assistant: Message, in conversation: Conversation) async -> Bool {
        var needsUser = false
        // Only this reply's results count: other branches may reuse the same call ids.
        let existing = Set(conversation.orderedMessages.filter { $0.sortIndex > assistant.sortIndex }.compactMap(\.toolCallID))
        for call in calls where !existing.contains(call.id) {
            let msg = Message(role: .tool)
            msg.toolCallID = call.id
            conversation.append(msg)
            msg.toolState = ToolState(name: call.name, arguments: call.function.arguments, status: .running)
            engine.context.insert(msg)
            engine.save()
            if Task.isCancelled {
                // The turn was stopped: don't start more tools, but record why they have no result.
                finish(msg, status: .failed, text: "This tool call was cancelled before it ran.", summary: "Cancelled")
                engine.save()
                continue
            }

            let args = call.argumentsJSON
            switch ToolName(rawValue: call.name) {
            case .generateImage:
                prepareApproval(msg, kind: .generateImage, args: args, conversation: conversation)
                needsUser = true
            case .generateVideo:
                prepareApproval(msg, kind: .generateVideo, args: args, conversation: conversation)
                needsUser = true
            case .generateSpeech:
                await stoppable(msg) { await self.runSpeech(msg, args: args, conversation: conversation) }
            case .runCode:
                await stoppable(msg) { await self.runCode(msg, args: args, conversation: conversation) }
            case .shell:
                let command = args["command"]?.stringValue ?? ""
                // Only network requests need a look first; everything else just reshapes text.
                if settings.askBeforeShell && conversation.allowsShellNetwork != true && MiniShell.reachesNetwork(command) {
                    prepareShellApproval(msg, command: command)
                    needsUser = true
                } else {
                    await stoppable(msg) { await self.runShell(msg, command: command) }
                }
            case .runCommand:
                #if os(macOS)
                // A real shell with the user's permissions: every command waits for approval.
                prepareShellApproval(msg, command: args["command"]?.stringValue ?? "")
                needsUser = true
                #else
                finish(msg, status: .failed, text: "Real shell commands are only available in Halo for Mac.", summary: "Mac only")
                #endif
            case .createArtifact:
                createArtifact(msg, args: args, conversation: conversation)
            case .updateArtifact:
                updateArtifact(msg, args: args, conversation: conversation)
            case .createQuiz:
                apply(QuizTool.make(args), to: msg)
            case .readWebPage:
                await stoppable(msg) { self.apply(await DeviceTools.readWebPage(args), to: msg) }
            case .deviceInfo:
                apply(DeviceTools.deviceInfo(), to: msg)
            case .openInApp:
                apply(DeviceTools.openInApp(args), to: msg)
            case .getLocation:
                await stoppable(msg) { self.apply(await DeviceTools.getLocation(args), to: msg) }
            case .getWeather:
                await stoppable(msg) { self.apply(await DeviceTools.getWeather(args), to: msg) }
            case .searchPlaces:
                await stoppable(msg) { self.apply(await DeviceTools.searchPlaces(args), to: msg) }
            case .getDirections:
                await stoppable(msg) { self.apply(await DeviceTools.getDirections(args), to: msg) }
            case .listEvents:
                await stoppable(msg) { self.apply(await DeviceTools.listEvents(args), to: msg) }
            case .listReminders:
                await stoppable(msg) { self.apply(await DeviceTools.listReminders(), to: msg) }
            case .createEvent, .createReminder:
                prepareApproval(msg, kind: ToolName(rawValue: call.name)!, args: args, conversation: conversation)
                needsUser = true
            case .browserOpen, .browserRead, .browserScroll:
                #if os(macOS)
                let name = ToolName(rawValue: call.name)!
                await stoppable(msg) { self.apply(await BrowserTools.run(name, args: args), to: msg) }
                #else
                finish(msg, status: .failed, text: "Chrome is only available in Halo for Mac.", summary: "Mac only")
                #endif
            case .browserClick, .browserType, .browserPress:
                #if os(macOS)
                prepareBrowserApproval(msg, kind: ToolName(rawValue: call.name)!, args: args)
                needsUser = true
                #else
                finish(msg, status: .failed, text: "Chrome is only available in Halo for Mac.", summary: "Mac only")
                #endif
            case .none:
                if let tool = settings.customTools.first(where: { $0.functionName == call.name }) {
                    await stoppable(msg) { self.apply(await CustomToolRunner.run(tool, args: args), to: msg) }
                } else {
                    finish(msg, status: .failed, text: "Unknown tool \(call.name).", summary: "Unknown tool")
                }
            }
            engine.save()
        }
        return needsUser
    }

    /// Marks a tool the user approved but then stopped before it could start.
    func markStopped(_ msg: Message) {
        guard msg.toolState?.status == .running else { return }
        finish(msg, status: .failed, text: "The user stopped the chat before this ran.", summary: "Stopped")
    }

    /// True once the message (or its chat) has been deleted.
    private func isGone(_ msg: Message) -> Bool {
        msg.isDeleted || msg.modelContext == nil
    }

    /// Runs one tool so that stopping the chat ends it on the spot: the work is cancelled (a
    /// command or download stops with it), and work that doesn't notice in time finishes unseen,
    /// its result dropped, instead of holding the stop up.
    private func stoppable(_ msg: Message, _ work: @escaping @MainActor () async -> Void) async {
        let job = Task { @MainActor in await work() }
        let gate = StopGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.install(continuation)
                Task { @MainActor in
                    await job.value
                    gate.resume()
                }
            }
        } onCancel: {
            gate.resume()
            job.cancel()
        }
        guard Task.isCancelled, !isGone(msg), msg.toolState?.status == .running else { return }
        if msg.conversation.map(engine.wasStoppedByUser) ?? true {
            finish(msg, status: .failed, text: "The user stopped this tool before it finished.", summary: "Stopped")
        } else {
            // Halo was in the background too long and iOS ended the turn; nobody asked for this.
            finish(msg, status: .failed, text: "This tool was cut off when Halo went to the background, so it has no result. The user didn't stop it: run it again if it's still needed.", summary: "Interrupted")
        }
        stoppedTools.insert(msg.id)
    }

    /// Stores a device or web tool's result and card.
    private func apply(_ outcome: ToolOutcome, to msg: Message) {
        guard !isGone(msg), !stoppedTools.contains(msg.id) else { return }
        if var state = msg.toolState {
            state.card = outcome.card
            state.quiz = outcome.quiz
            msg.toolState = state
        }
        finish(msg, status: outcome.ok ? .done : .failed, text: outcome.text, summary: outcome.summary,
               output: outcome.ok ? nil : outcome.text)
        if outcome.ok { Haptics.selection() }
    }

    private func finish(_ msg: Message, status: ToolStatus, text: String, summary: String?, output: String? = nil) {
        // A tool the user stopped keeps saying so, whatever it finishes with afterwards.
        guard !stoppedTools.contains(msg.id), var state = msg.toolState else { return }
        state.status = status
        state.summary = summary
        if let output { state.output = output }
        msg.toolState = state
        msg.text = text
    }

    // MARK: - Approval-gated tools

    private func prepareApproval(_ msg: Message, kind: ToolName, args: JSONValue, conversation: Conversation) {
        guard var state = msg.toolState else { return }
        if kind == .createEvent || kind == .createReminder {
            state.approval = DeviceTools.eventParams(args, reminder: kind == .createReminder)
        } else if kind == .generateImage {
            let model = settings.imageModelID
            var refs = args["reference_image_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            refs = refs.filter { findImage(ref: $0, in: conversation) != nil }
            let info = catalog.imageModel(model)
            state.approval = ApprovalParams(prompt: args["prompt"]?.stringValue ?? "",
                                            model: model,
                                            aspectRatio: args["aspect_ratio"]?.stringValue ?? "1:1",
                                            resolution: nil,
                                            count: min(4, max(1, args["count"]?.intValue ?? 1)),
                                            quality: info.flatMap { ImageQuality.defaultValue(for: $0) },
                                            background: args["transparent_background"]?.boolValue == true && info?.supportsTransparency == true ? "transparent" : nil,
                                            stream: info?.streams == true ? true : nil,
                                            referenceIDs: refs.isEmpty ? nil : refs)
        } else {
            let model = settings.videoModelID
            let info = catalog.videoModel(model)
            var duration = args["duration_seconds"]?.intValue ?? 6
            if let durations = info?.supportedDurations, !durations.isEmpty, !durations.contains(duration) {
                duration = durations.min(by: { abs($0 - duration) < abs($1 - duration) }) ?? durations[0]
            }
            let frame = args["first_frame_image_id"]?.stringValue
            state.approval = ApprovalParams(prompt: args["prompt"]?.stringValue ?? "",
                                            model: model,
                                            aspectRatio: args["aspect_ratio"]?.stringValue ?? "16:9",
                                            resolution: info?.supportedResolutions?.contains("720p") == true ? "720p" : info?.supportedResolutions?.first,
                                            duration: duration,
                                            generateAudio: info?.generateAudio == true ? true : nil,
                                            referenceIDs: frame.map { [$0] })
        }
        state.status = .awaitingApproval
        msg.toolState = state
        msg.text = "Waiting for the user's approval."
    }

    /// Called after the user approves (possibly with edited parameters).
    func runApproved(_ msg: Message, params: ApprovalParams, in conversation: Conversation) async {
        guard let name = msg.toolState.flatMap({ ToolName(rawValue: $0.name) }) else { return }
        // A video is paid for once submitted: a stop ends the turn, and the render resumes later.
        if name == .generateVideo {
            await runVideo(msg, params: params, conversation: conversation)
            engine.save()
            return
        }
        await stoppable(msg) {
            switch name {
            case .generateImage: await self.runImage(msg, params: params, conversation: conversation)
            case .shell: await self.runShell(msg, command: params.prompt)
            #if os(macOS)
            case .runCommand: await self.runCommand(msg, command: params.prompt, conversation: conversation)
            #endif
            case .createEvent: self.apply(await DeviceTools.saveEvent(params), to: msg)
            case .createReminder: self.apply(await DeviceTools.saveReminder(params), to: msg)
            #if os(macOS)
            case .browserClick, .browserType, .browserPress:
                let args = msg.toolState.flatMap { JSONValue.parse($0.arguments) } ?? .object([:])
                self.apply(await BrowserTools.run(name, args: args), to: msg)
            #endif
            default: break
            }
        }
        engine.save()
    }

    #if os(macOS)
    /// The action waits in the popup above the composer, its target outlined in the browser panel.
    private func prepareBrowserApproval(_ msg: Message, kind: ToolName, args: JSONValue) {
        guard var state = msg.toolState else { return }
        state.approval = ApprovalParams(prompt: BrowserTools.describe(kind, args: args), model: "")
        state.status = .awaitingApproval
        msg.toolState = state
        msg.text = "Waiting for the user's approval."
        AppModel.shared.browserVisible = true
        BrowserTools.highlightTarget(args: args)
    }
    #endif

    func findImage(ref: String, in conversation: Conversation) -> MediaItem? {
        let needle = ref.lowercased().replacingOccurrences(of: "img_", with: "")
        for m in conversation.orderedMessages.reversed() {
            if let item = m.media.first(where: { $0.kind == .image && ($0.refID == ref.lowercased() || $0.id.lowercased().hasPrefix(needle)) }) {
                return item
            }
        }
        return nil
    }

    private func runImage(_ msg: Message, params: ApprovalParams, conversation: Conversation) async {
        let refs: [JSONValue] = (params.referenceIDs ?? []).compactMap { findImage(ref: $0, in: conversation) }
            .compactMap { MediaStore.dataURL(for: $0) }
            .map { ["type": "image_url", "image_url": ["url": .string($0)]] }
        let info = catalog.imageModel(params.model)
        var aspect = params.aspectRatio
        if let ratios = info?.aspectRatios, !ratios.isEmpty, let a = aspect, !ratios.contains(a) { aspect = ratios.contains("1:1") ? "1:1" : ratios.first }
        let maxN = Int(info?.supportedParameters?["n"]?.max ?? 1)
        // A stream carries one image, so streamed requests ask for one each and repeat below. Edits
        // (reference images) never stream: providers reject streamed image-to-image requests.
        let streaming = refs.isEmpty && params.stream != false && info?.streams == true
        let wanted = params.count ?? 1
        // One image per call when streamed or when that's all the model makes; else as many as it allows.
        let perCall = maxN > 1 && !streaming ? maxN : 1
        var request = ImageGenerationRequest(model: params.model, prompt: params.prompt, aspectRatio: aspect,
                                             resolution: params.resolution, n: nil,
                                             inputReferences: refs.isEmpty ? nil : refs,
                                             quality: info?.qualities.contains(params.quality ?? "") == true ? params.quality : nil,
                                             background: info?.supportsTransparency == true ? params.background : nil)
        let messageID = msg.id
        defer { engine.imagePreviews[messageID] = nil }
        func generate(have: Int) async throws -> ImageGenerationResponse {
            let n = Self.imagesToAsk(wanted: wanted, have: have, perCall: perCall)
            request.n = perCall > 1 ? n : nil
            let request = request
            guard streaming else { return try await client.generateImage(request) }
            return try await client.streamImage(request) { [engine] data in
                if let image = PlatformImage(data: data) {
                    engine.imagePreviews[messageID] = image
                    Haptics.pulse()
                }
            }
        }
        var items: [MediaItem] = []
        var totalCost = 0.0
        do {
            // Repeat until the requested count is reached, asking each time only for what's missing.
            while items.count < wanted, !Task.isCancelled {
                engine.imagePreviews[messageID] = nil
                let response = try await generate(have: items.count)
                totalCost += response.usage?.cost ?? 0
                let made = try saveImages(response, params: params)
                items += made
                // A call that came back with nothing would only be paid for again.
                if made.isEmpty { break }
            }
            if isGone(msg) || stoppedTools.contains(msg.id) {
                items.forEach(MediaStore.delete)
                if totalCost > 0 {
                    engine.record(cost: totalCost, kind: .image, model: params.model,
                                  conversation: isGone(msg) ? nil : conversation, message: isGone(msg) ? nil : msg)
                }
                return
            }
            guard !items.isEmpty else {
                if totalCost > 0 {
                    engine.record(cost: totalCost, kind: .image, model: params.model, conversation: conversation, message: msg)
                }
                throw OpenRouterError.stream("The image model returned no images.")
            }
            msg.media = items
            catalog.recordImageCost(params.model, total: totalCost, count: items.count)
            engine.record(cost: totalCost, kind: .image, model: params.model, conversation: conversation, message: msg)
            let ids = items.map(\.refID).joined(separator: ", ")
            finish(msg, status: .done,
                   text: "Generated \(items.count) image(s) with \(params.model) (ids: \(ids)). They are displayed to the user. Prompt used: \(params.prompt)",
                   summary: "\(items.count) image\(items.count == 1 ? "" : "s") · \(Money.format(totalCost))")
            Haptics.success()
        } catch {
            if isGone(msg) || stoppedTools.contains(msg.id) {
                items.forEach(MediaStore.delete)
                if totalCost > 0 {
                    engine.record(cost: totalCost, kind: .image, model: params.model,
                                  conversation: isGone(msg) ? nil : conversation, message: isGone(msg) ? nil : msg)
                }
                return
            }
            if !items.isEmpty {
                // Keep any images already generated and paid for in an earlier batch call.
                msg.media = items
                catalog.recordImageCost(params.model, total: totalCost, count: items.count)
                engine.record(cost: totalCost, kind: .image, model: params.model, conversation: conversation, message: msg)
            } else if totalCost > 0 {
                engine.record(cost: totalCost, kind: .image, model: params.model, conversation: conversation, message: msg)
            }
            var sent = ["model \(params.model)", refs.isEmpty ? "no reference images" : "\(refs.count) reference image(s), so an edit",
                        streaming ? "streamed" : "not streamed"]
            if let aspect { sent.append("aspect \(aspect)") }
            if let r = params.resolution { sent.append("size \(r)") }
            if let q = request.quality { sent.append("quality \(q)") }
            let partialNote = items.isEmpty ? "" : " (\(items.count) of \(wanted) generated before the error, ids: \(items.map(\.refID).joined(separator: ", ")))"
            let text = Task.isCancelled ? "Image generation was interrupted."
                : "Image generation failed\(partialNote): \(error.modelDescription)\n\n" + Self.mediaFailureNote(sent: sent, edit: !refs.isEmpty)
            if !Task.isCancelled { Haptics.error() }
            finish(msg, status: .failed, text: text, summary: items.isEmpty ? "Failed" : "\(items.count)/\(wanted) · Failed", output: error.modelDescription)
        }
    }

    /// How many images the next request asks for: what's still missing, up to the model's limit per call.
    nonisolated static func imagesToAsk(wanted: Int, have: Int, perCall: Int) -> Int {
        max(1, min(wanted - have, max(1, perCall)))
    }

    /// What a failed image or video request is told besides the provider's error: the request as
    /// Halo sent it, and that its model and settings were the app's and the user's, not the model's.
    /// Without it, a model read "streaming isn't supported for edits" as "edits aren't supported"
    /// and redrew the user's photo from scratch.
    static func mediaFailureNote(sent: [String], edit: Bool) -> String {
        var lines = ["Sent: " + sent.joined(separator: ", ") + ".",
                     "The model and settings (streaming, size, quality) were chosen in Halo's approval card by the app and the user, not by you, and the error may be about one of them rather than about the request itself. You can't change them except by asking."]
        if edit {
            lines.append("This used the user's own image (an edit, or a video's first frame). Don't fall back to making it without that image: tell the user what failed and that they can try again or pick another model in the card, and ask before you do anything else.")
        } else {
            lines.append("Tell the user plainly what failed and what they could change, and ask before trying again.")
        }
        return lines.joined(separator: "\n")
    }

    private func saveImages(_ response: ImageGenerationResponse, params: ApprovalParams) throws -> [MediaItem] {
        var items: [MediaItem] = []
        for d in response.data {
            if let b64 = d.b64JSON, let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                let mime = d.mediaType ?? "image/png"
                items.append(try MediaStore.save(data, kind: .image, mimeType: mime, ext: MediaStore.ext(forMime: mime), prompt: params.prompt, model: params.model))
            }
        }
        return items
    }

    private func runVideo(_ msg: Message, params: ApprovalParams, conversation: Conversation) async {
        var frames: [JSONValue]? = nil
        if let ref = params.referenceIDs?.first, let img = findImage(ref: ref, in: conversation), let url = MediaStore.dataURL(for: img) {
            frames = [["type": "image_url", "image_url": ["url": .string(url)], "frame_type": "first_frame"]]
        }
        let request = VideoGenerationRequest(model: params.model, prompt: params.prompt, duration: params.duration,
                                             resolution: params.resolution, aspectRatio: params.aspectRatio,
                                             generateAudio: params.generateAudio, frameImages: frames)
        do {
            let job = try await client.submitVideo(request)
            if var state = msg.toolState {
                state.videoJobID = job.id
                state.progressNote = "Queued"
                msg.toolState = state
            }
            engine.save()
            Haptics.pulse()
            await pollVideo(msg, jobID: job.id, model: params.model, conversation: conversation)
        } catch {
            Haptics.error()
            var sent = ["model \(params.model)", frames == nil ? "no starting frame" : "the user's image as the first frame"]
            if let d = params.duration { sent.append("\(d)s") }
            if let r = params.resolution { sent.append(r) }
            if let a = params.aspectRatio { sent.append("aspect \(a)") }
            if let audio = params.generateAudio { sent.append(audio ? "with audio" : "no audio") }
            finish(msg, status: .failed,
                   text: "Video generation failed: \(error.modelDescription)\n\n" + Self.mediaFailureNote(sent: sent, edit: frames != nil),
                   summary: "Failed", output: error.modelDescription)
        }
    }

    private func pollVideo(_ msg: Message, jobID: String, model: String, conversation: Conversation) async {
        let started = Date()
        var delay: UInt64 = 5_000_000_000
        while !Task.isCancelled, !isGone(msg) {
            do {
                let job = try await client.pollVideo(jobID: jobID)
                if isGone(msg) { return }
                if var state = msg.toolState {
                    let elapsed = Int(Date().timeIntervalSince(started))
                    // Queued → rendering is the one change worth feeling; the seconds ticking aren't.
                    if job.status == "in_progress", state.progressNote?.hasPrefix("Rendering") != true { Haptics.pulse() }
                    state.progressNote = job.status == "in_progress" ? "Rendering… \(elapsed)s" : job.status.capitalized
                    msg.toolState = state
                }
                if job.isTerminal {
                    if job.status == "completed" {
                        let data: Data
                        if let signed = job.urls?.first, let url = URL(string: signed) {
                            data = try await client.download(url: url)
                        } else {
                            data = try await client.downloadVideo(jobID: jobID)
                        }
                        if isGone(msg) { return }
                        let item = try MediaStore.save(data, kind: .video, mimeType: "video/mp4", ext: "mp4", prompt: msg.toolState?.approval?.prompt, model: model)
                        msg.media = [item]
                        let cost = job.usage?.cost ?? 0
                        engine.record(cost: cost, kind: .video, model: model, conversation: conversation, message: msg)
                        finish(msg, status: .done, text: "The video was generated with \(model) and is displayed to the user.",
                               summary: "Video · \(Money.format(cost))")
                        Haptics.success()
                    } else {
                        Haptics.error()
                        finish(msg, status: .failed, text: "Video generation \(job.status): \(job.error ?? "unknown error")",
                               summary: job.status.capitalized, output: job.error)
                    }
                    engine.save()
                    return
                }
            } catch {
                if Task.isCancelled || isGone(msg) { return }
                // Transient poll errors: keep trying a few times.
                if Date().timeIntervalSince(started) > 60 * 20 {
                    finish(msg, status: .failed, text: "Video polling failed: \(error.modelDescription)", summary: "Failed")
                    return
                }
            }
            try? await Task.sleep(nanoseconds: delay)
            if Date().timeIntervalSince(started) > 30 { delay = 10_000_000_000 }
        }
    }

    /// Resumes polling for videos that were rendering when the app was suspended.
    func resumeVideoJobs() {
        let descriptor = FetchDescriptor<Message>(predicate: #Predicate { $0.roleRaw == "tool" && $0.toolStateData != nil },
                                                  sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        guard let messages = try? engine.context.fetch(descriptor) else { return }
        for msg in messages.prefix(50) {
            guard let state = msg.toolState, state.status == .running, let jobID = state.videoJobID,
                  let conversation = msg.conversation, !resumingJobs.contains(jobID), !engine.isBusy(conversation) else { continue }
            resumingJobs.insert(jobID)
            let model = state.approval?.model ?? settings.videoModelID
            Task {
                await pollVideo(msg, jobID: jobID, model: model, conversation: conversation)
                resumingJobs.remove(jobID)
                guard !isGone(msg), !conversation.isDeleted, conversation.modelContext != nil else { return }
                engine.save()
                if engine.allToolCallsResolved(conversation) { engine.resumePendingToolCalls() }
            }
        }
        // Tools interrupted mid-run (not video) can't resume: mark them failed so the chat can continue.
        for msg in messages.prefix(50) {
            guard let state = msg.toolState, state.status == .running, state.videoJobID == nil,
                  let conversation = msg.conversation, !engine.isBusy(conversation) else { continue }
            finish(msg, status: .failed, text: "The tool was interrupted before finishing.", summary: "Interrupted")
        }
    }

    // MARK: - Auto tools

    private func runSpeech(_ msg: Message, args: JSONValue, conversation: Conversation) async {
        let text = args["text"]?.stringValue ?? ""
        guard !text.isEmpty else {
            finish(msg, status: .failed, text: "No text was provided.", summary: "Failed")
            return
        }
        let model = settings.speechModelID
        let voice = speechVoice(args["voice"]?.stringValue, model: model)
        do {
            let result = try await synthesize(text, voice: voice, instructions: args["style_instructions"]?.stringValue, model: model)
            if let generationID = result.generationID { recordSpeechCost(generationID: generationID, model: model, messageID: msg.id) }
            guard !isGone(msg), !stoppedTools.contains(msg.id) else {
                MediaStore.delete(result.item)
                return
            }
            msg.media = [result.item]
            let voiceLabel = voice.isEmpty ? "the model's own" : voice
            finish(msg, status: .done, text: "Speech generated (voice: \(voiceLabel)) and shown to the user as an audio player.",
                   summary: voice.isEmpty ? "Voice" : "Voice · \(voice)")
        } catch {
            guard !isGone(msg), !stoppedTools.contains(msg.id) else { return }
            finish(msg, status: .failed, text: "Speech generation failed: \(error.modelDescription)", summary: "Failed", output: error.modelDescription)
        }
    }

    /// The voice to send: the one asked for when the model has it (in its own spelling), else the
    /// default from Settings. A model with no named voices (Fish Audio, Seed Audio) gets none:
    /// another model's voice name, like Gemini's "Kore", means nothing to it.
    func speechVoice(_ requested: String?, model: String) -> String {
        let info = catalog.speechModel(model)
        let voices = info?.supportedVoices ?? []
        if info != nil && voices.isEmpty { return "" }
        let voice = requested ?? ""
        if let exact = voices.first(where: { $0.caseInsensitiveCompare(voice) == .orderedSame }) { return exact }
        if voice.isEmpty || !voices.isEmpty { return settings.speechVoice }
        return voice
    }

    /// Speaks `text` with the voice model and saves the audio. A provider that takes only one
    /// format (Gemini: raw PCM) says so in its error; the format is remembered and asked for again.
    func synthesize(_ text: String, voice: String, instructions: String?, model: String) async throws -> (item: MediaItem, generationID: String?) {
        var request = SpeechRequest(model: model, input: text, voice: voice.isEmpty ? nil : voice,
                                    instructions: instructions, responseFormat: Self.speechFormat(for: model))
        let result: (data: Data, generationID: String?, contentType: String?)
        do {
            result = try await client.speech(request)
        } catch {
            guard let format = SpeechRequest.requiredFormat(in: error.localizedDescription),
                  format != request.responseFormat else { throw error }
            Self.rememberSpeechFormat(format, for: model)
            request.responseFormat = format
            result = try await client.speech(request)
        }
        let item: MediaItem
        switch request.responseFormat {
        case "pcm":
            let wav = WAV.wrap(pcm: result.data, sampleRate: WAV.sampleRate(contentType: result.contentType))
            item = try MediaStore.save(wav, kind: .audio, mimeType: "audio/wav", ext: "wav", prompt: text, model: model)
        case "wav":
            item = try MediaStore.save(result.data, kind: .audio, mimeType: "audio/wav", ext: "wav", prompt: text, model: model)
        default:
            item = try MediaStore.save(result.data, kind: .audio, mimeType: "audio/mpeg", ext: "mp3", prompt: text, model: model)
        }
        return (item, result.generationID)
    }

    /// Speech is billed after the fact: look the cost up once OpenRouter has it and add it to the message.
    func recordSpeechCost(generationID: String, model: String, messageID: UUID) {
        Task { [weak self] in
            guard let self, let stats = try? await self.client.generation(id: generationID), let cost = stats.totalCost else { return }
            guard let m = self.engine.message(id: messageID) else { return }
            self.engine.record(cost: cost, kind: .speech, model: model, conversation: m.conversation, message: m)
            self.engine.save()
        }
    }

    /// The format to ask a voice model for: one it has refused others for before, else mp3. Gemini's
    /// voices only send raw PCM, so they start there and skip a failed first request.
    static func speechFormat(for model: String) -> String {
        if let known = UserDefaults.standard.dictionary(forKey: "speechFormats")?[model] as? String { return known }
        return model.hasPrefix("google/gemini") ? "pcm" : "mp3"
    }

    static func rememberSpeechFormat(_ format: String, for model: String) {
        var known = UserDefaults.standard.dictionary(forKey: "speechFormats") ?? [:]
        known[model] = format
        UserDefaults.standard.set(known, forKey: "speechFormats")
    }

    private func runCode(_ msg: Message, args: JSONValue, conversation: Conversation) async {
        let language = args["language"]?.stringValue ?? "python"
        let code = args["code"]?.stringValue ?? ""
        let files = AttachmentBridge.files(in: conversation)
        var result = await CodeRunner.run(language: language, code: code, files: files)
        // An attachment that couldn't mount is a dead end for the model otherwise: it would keep
        // retrying paths that don't exist. Say what's there and why.
        let skipped = AttachmentBridge.skipped(files, in: conversation)
        if !skipped.isEmpty {
            let note = "Not mounted: " + skipped.joined(separator: "; ") + "."
            result.stderr = result.stderr.isEmpty ? note : result.stderr + "\n" + note
        }
        guard !isGone(msg), !stoppedTools.contains(msg.id) else { return }
        var items: [MediaItem] = []
        for img in result.images {
            if let item = try? MediaStore.save(img, kind: .image, mimeType: "image/png", ext: "png", prompt: "Figure", model: "python") {
                items.append(item)
            }
        }
        msg.media = items
        let ok = result.error == nil
        finish(msg, status: ok ? .done : .failed, text: result.modelSummary,
               summary: String(format: "%@ · %.1fs", ok ? "Ran" : "Error", result.duration), output: result.consoleText)
    }

    /// The command waits in the approval popup above the composer.
    private func prepareShellApproval(_ msg: Message, command: String) {
        guard var state = msg.toolState else { return }
        state.approval = ApprovalParams(prompt: command, model: "")
        state.status = .awaitingApproval
        msg.toolState = state
        msg.text = "Waiting for the user's approval."
    }

    private func runShell(_ msg: Message, command: String) async {
        let result = await MiniShell.run(command)
        let ok = result.exitCode == 0
        let label = result.httpStatus.map { "HTTP \($0)" } ?? (ok ? "Ran" : "Exit \(result.exitCode)")
        finish(msg, status: ok ? .done : .failed, text: result.modelSummary,
               summary: String(format: "%@ · %.1fs", label, result.duration), output: result.consoleText)
    }

    /// The user approved a real shell command: it runs in the chat's workspace, with the chat's
    /// attachments linked in under their names.
    #if os(macOS)
    private func runCommand(_ msg: Message, command: String, conversation: Conversation) async {
        let directory = AttachmentBridge.workspace(for: conversation)
        let result = await RealShell.run(command: command, directory: directory)
        let ok = result.exitCode == 0
        finish(msg, status: ok ? .done : .failed, text: result.modelSummary,
               summary: String(format: "%@ · %.1fs", ok ? "Ran" : "Exit \(result.exitCode)", result.duration), output: result.consoleText)
    }
    #endif

    func createArtifact(_ msg: Message, args: JSONValue, conversation: Conversation) {
        let kind = ArtifactKind(rawValue: args["type"]?.stringValue ?? "markdown") ?? .markdown
        let title = args["title"]?.stringValue ?? "Untitled"
        let content = args["content"]?.stringValue ?? ""
        let artifact = Artifact(title: title, kind: kind, language: args["language"]?.stringValue, content: content, conversationID: conversation.id)
        engine.context.insert(artifact)
        if var state = msg.toolState {
            state.artifactID = artifact.id
            state.artifactVersion = 1
            msg.toolState = state
        }
        finish(msg, status: .done, text: "Created artifact \(artifact.id.uuidString) (\(kind.rawValue), version 1). It is displayed to the user in a canvas.",
               summary: title)
        Haptics.success()
    }

    func updateArtifact(_ msg: Message, args: JSONValue, conversation: Conversation) {
        let idString = args["artifact_id"]?.stringValue ?? ""
        let all = engine.artifacts(in: conversation)
        // A wrong id falls back to the only artifact, never a guess among several.
        let artifact = UUID(uuidString: idString).flatMap { uuid in all.first { $0.id == uuid } }
            ?? all.first(where: { $0.title.caseInsensitiveCompare(idString) == .orderedSame })
            ?? (all.count == 1 ? all.first : nil)
        guard let artifact else {
            let known = all.map { "\($0.id.uuidString) (\"\($0.title)\")" }.joined(separator: ", ")
            finish(msg, status: .failed, text: all.isEmpty
                   ? "No artifact found with id \(idString). Use create_artifact instead."
                   : "No artifact found with id \(idString). Artifacts in this chat: \(known).", summary: "Not found")
            return
        }
        var content = artifact.latestContent
        if let full = args["content"]?.stringValue, !full.isEmpty {
            content = full
        } else if let edits = args["edits"]?.arrayValue, !edits.isEmpty {
            var failures: [String] = []
            for edit in edits {
                guard let find = edit["find"]?.stringValue, let replace = edit["replace"]?.stringValue else { continue }
                let matches = find.isEmpty ? 0 : content.components(separatedBy: find).count - 1
                if matches == 1, let range = content.range(of: find) {
                    content.replaceSubrange(range, with: replace)
                } else {
                    // Several matches would mean guessing which one was meant.
                    failures.append("\(String(find.prefix(80))) (\(matches == 0 ? "no match" : "\(matches) matches; add surrounding text"))")
                }
            }
            if !failures.isEmpty && content == artifact.latestContent {
                // There's no tool to read an artifact, so hand back its text to retry against.
                finish(msg, status: .failed, text: "None of the edits applied: \(failures.joined(separator: " | ")). Current text of version \(artifact.latest?.number ?? 1):\n\(artifact.latestContent.prefix(30_000))\nRetry with finds that match exactly once, or send the full content.", summary: "Edit failed")
                return
            }
            if !failures.isEmpty {
                msg.text = "Some edits didn't match: \(failures.joined(separator: " | "))"
            }
        } else {
            finish(msg, status: .failed, text: "Provide either content or edits.", summary: "No changes")
            return
        }
        let version = artifact.addVersion(content: content, summary: args["summary"]?.stringValue)
        if var state = msg.toolState {
            state.artifactID = artifact.id
            state.artifactVersion = version
            msg.toolState = state
        }
        let note = msg.text.hasPrefix("Some edits") ? " " + msg.text : ""
        finish(msg, status: .done, text: "Updated artifact \(artifact.id.uuidString) to version \(version).\(note)",
               summary: "\(artifact.title) · v\(version)")
        Haptics.success()
    }
}

/// Resumes a stoppable tool's wait exactly once: when the tool finishes or the chat is stopped,
/// whichever comes first (a stop can even arrive before the wait begins).
private final class StopGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if done {
            lock.unlock()
            continuation.resume()
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        let waiting = continuation
        continuation = nil
        done = true
        lock.unlock()
        waiting?.resume()
    }
}
