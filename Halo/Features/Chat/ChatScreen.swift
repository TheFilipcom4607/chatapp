import SwiftUI

struct ChatScreen: View {
    let conversation: Conversation?
    @Environment(AppModel.self) private var app
    @Environment(ChatEngine.self) private var engine
    @Environment(ModelCatalog.self) private var catalog

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if let conversation, !conversation.messages.isEmpty {
                MessageList(conversation: conversation)
            } else {
                HomeView()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let conversation, !conversation.messages.isEmpty {
                    ShellApprovalPopup(conversation: conversation)
                    #if os(macOS)
                    BrowserApprovalPopup(conversation: conversation)
                    #endif
                    ContextBanner(conversation: conversation)
                }
                Composer(conversation: conversation)
            }
            .readingColumn(804)   // the composer's 12pt margins leave the messages' 780
        }
        // A bar of our own: the system one centers the title between its side items, so a wide
        // trailing group pushed the model name off center.
        // Run / Preview on code blocks (lost once when the top bar was rebuilt).
        .environment(\.codeActions, codeActions)
        #if os(macOS)
        // The window's own toolbar: level with the traffic lights, glass where the system puts it.
        .toolbar { macToolbar }
        // No gray band over the empty new-chat screen; over a chat it keeps scrolled text legible.
        .toolbarBackgroundVisibility(conversation?.messages.isEmpty ?? true ? .hidden : .automatic, for: .windowToolbar)
        .navigationTitle(conversation?.title ?? "New Chat")
        #else
        .safeAreaBar(edge: .top) { topBar }
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    #if os(macOS)
    @ToolbarContentBuilder private var macToolbar: some ToolbarContent {
        // Here rather than on the sidebar: a sidebar's toolbar items stay in the bar when it's
        // hidden, which showed two of these.
        ToolbarItem(placement: .navigation) {
            Button { app.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                .buttonStyle(.automatic)
                .help("New Chat (⌘N)")
        }
        ToolbarItem(placement: .principal) {
            ModelPickerButton(conversation: conversation)
                // The toolbar's capsule hugs the menu's title; give the name room inside it.
                .padding(.horizontal, 8)
                .help("Model")
        }
        if let conversation, conversation.totalCost > 0 {
            ToolbarItem(placement: .primaryAction) {
                CostPill(conversation: conversation)
                    .padding(.horizontal, 6)
                    .help("This chat's cost so far. Click for spending.")
            }
        }
    }
    #endif

    private var codeActions: CodeActions {
        CodeActions(
            run: { language, code in app.sheet = .run(language, code) },
            preview: { language, code in app.sheet = .preview(language, code) }
        )
    }

    #if os(iOS)
    // The Mac uses the window's toolbar instead (see macToolbar).
    private static let sidebarSymbol = "line.3.horizontal"
    private let showsNewChat = true

    private var topBar: some View {
        GlassEffectContainer {
            CenteredBarLayout {
                Button {
                    // First: once the sidebar is open the chat ignores touches and its field keeps focus.
                    Keyboard.dismiss()
                    withAnimation(Motion.smooth) { app.sidebarOpen.toggle() }
                    Haptics.selection()
                } label: {
                    Image(systemName: Self.sidebarSymbol)
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Chats")

                ModelPickerButton(conversation: conversation)
                    .frame(height: 44)

                HStack(spacing: 0) {
                    if let conversation, conversation.totalCost > 0 {
                        CostPill(conversation: conversation)
                            .padding(.leading, 14)
                            .padding(.trailing, showsNewChat ? 2 : 14)
                            .frame(height: 44)
                    }
                    if showsNewChat {
                        Button { app.newChat() } label: {
                            Image(systemName: "square.and.pencil")
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New chat")
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }
    #endif
}

/// Shown above the composer when a chat nears the model's context limit (in "Warn me" mode).
struct ContextBanner: View {
    let conversation: Conversation
    @Environment(ChatEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(ModelCatalog.self) private var catalog
    /// Percent full when the banner was closed; it comes back 10 points later.
    @State private var dismissedAt: Int?

    var body: some View {
        Group {
            if settings.longChatMode == LongChatMode.ask.rawValue, !engine.isBusy(conversation),
               let usage = engine.contextUsage(for: conversation), usage.fraction >= ContextBudget.warnAt,
               dismissedAt.map({ usage.percent >= $0 + 10 }) ?? true,
               engine.canSummarize(conversation) {
                banner(usage)
            }
        }
        .animation(Motion.snappy, value: dismissedAt)
    }

    private func banner(_ usage: ContextUsage) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().stroke(Theme.fillStrong, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: min(usage.fraction, 1))
                    .stroke(usage.fraction >= 0.95 ? Theme.negative : Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(usage.fraction >= 1 ? "Too long for \(catalog.displayName(conversation.modelID))" : "This chat is \(usage.percent)% full")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Summarize older messages to keep going.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            Button { engine.summarize(conversation) } label: {
                Text("Summarize")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            Button { dismissedAt = usage.percent } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .glassCard(cornerRadius: 20)
        .padding(.horizontal, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Three controls in a row: the first and last at the edges, the middle one centered on the bar.
/// When a wide side leaves it too little room there, it slides toward the other side before it
/// truncates, so a long model name stays readable beside the cost pill.
struct CenteredBarLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width }, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(leading))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(trailing))
        let left = bounds.minX + leading.width + spacing
        let right = bounds.maxX - trailing.width - spacing
        let room = max(right - left, 0)
        let width = min(subviews[1].sizeThatFits(ProposedViewSize(width: room, height: bounds.height)).width, room)
        let x = min(max(bounds.midX, left + width / 2), right - width / 2)
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

struct CostPill: View {
    let conversation: Conversation
    @Environment(AppModel.self) private var app

    var body: some View {
        Button {
            app.sheet = .spend
        } label: {
            Text(Money.format(conversation.totalCost))
                .font(.readout(.caption, weight: .medium))
                .contentTransition(.numericText(value: conversation.totalCost))
                .animation(Motion.snappy, value: conversation.totalCost)
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityLabel("Chat cost \(Money.format(conversation.totalCost))")
    }
}

/// Scrollable list of messages that follows the stream while you're at the bottom.
struct MessageList: View {
    let conversation: Conversation
    @Environment(ChatEngine.self) private var engine
    @Environment(AppModel.self) private var app
    @State private var position = ScrollPosition(idType: UUID.self)
    @State private var nearBottom = true

    var body: some View {
        let messages = conversation.orderedMessages
        let live = engine.liveTurn(for: conversation)
        let turns = TurnSummary.byLastMessage(messages)
        let sources = TurnSummary.sourcesByMessage(turns.values, liveID: live?.messageID)
        let pageReads = PageReads(messages)
        let branches = BranchIndex(conversation)
        let compare = conversation.trailingCompare
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(messages, id: \.id) { message in
                    let turn = turns[message.id]
                    // The running reply's turn has no footer yet; earlier turns keep theirs.
                    let footer = turn.flatMap { $0.hasFooter && (live == nil || message.id != messages.last?.id) ? $0 : nil }
                    let turnBranch = turn.flatMap { branches.position(of: $0.head) }
                    let isLive = live?.messageID == message.id
                    if let compare, message.id == messages.last?.id {
                        CompareColumns(replies: compare, conversation: conversation)
                            .readingColumn(1400)
                            .id(message.id)
                    } else if (isLive || !message.isBlankReply) && !pageReads.folded.contains(message.id) {
                        MessageRow(message: message,
                                   conversation: conversation,
                                   live: isLive ? live : nil,
                                   sources: sources[message.id] ?? [],
                                   pages: pageReads.cards[message.id] ?? [],
                                   branch: message.role == .user ? branches.position(of: message)
                                       : footer == nil && turn?.assistants.last?.id == message.id ? turnBranch : nil)
                            .readingColumn()
                            .id(message.id)
                    }
                    if let footer, compare == nil || message.id != messages.last?.id {
                        MessageFooter(turn: footer, conversation: conversation, branch: turnBranch)
                            .readingColumn()
                            .padding(.top, -8)
                    }
                }
                Color.clear.frame(height: 12).id("bottom")
            }
            .scrollTargetLayout()
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .scrollPosition($position)
        // A hard edge: with the soft one, text scrolling under the bar shows through as a smear.
        .scrollEdgeEffectStyle(.hard, for: .top)
        // Any scroll by hand puts the keyboard away (interactive only did when dragging into it).
        .scrollDismissesKeyboard(.immediately)
        .defaultScrollAnchor(.bottom)
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.visibleRect.maxY >= geo.contentSize.height - 120
        } action: { _, isNear in
            nearBottom = isNear
        }
        .background { StreamFollower(live: live, nearBottom: nearBottom, position: $position) }
        .onChange(of: messages.last?.id) { _, _ in
            // Tool results can arrive while the user is reading an earlier message.
            guard app.scrollTarget == nil, nearBottom || messages.last?.role == .user else { return }
            withAnimation(Motion.smooth) { position.scrollTo(edge: .bottom) }
        }
        .task(id: app.scrollTarget) {
            // A search hit: wait for the list to lay out, then bring the message into view.
            guard let target = app.scrollTarget else { return }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            if conversation.orderedMessages.contains(where: { $0.id == target }) {
                withAnimation(Motion.smooth) { position.scrollTo(id: target, anchor: .top) }
            }
            app.scrollTarget = nil
        }
        .overlay(alignment: .bottom) {
            if !nearBottom {
                Button {
                    withAnimation(Motion.smooth) { position.scrollTo(edge: .bottom) }
                    Haptics.tap()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.haloGlass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Jump to latest message")
                .padding(.bottom, 10)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(Motion.snappy, value: nearBottom)
    }
}

/// Keeps the list on the newest words while a reply streams. A view of its own, so each word
/// revealed redraws only this, not the whole list above it (which re-walks every message).
private struct StreamFollower: View {
    let live: LiveTurn?
    let nearBottom: Bool
    @Binding var position: ScrollPosition

    var body: some View {
        Color.clear
            .onChange(of: (live?.displayed.count ?? 0) + (live?.reasoning.count ?? 0)) { _, _ in
                if nearBottom { position.scrollTo(edge: .bottom) }
            }
    }
}

extension Message {
    /// A finished reply with nothing to show (it only called tools, or ended a turn without
    /// words). Left out of the list, so it doesn't add an empty gap.
    var isBlankReply: Bool {
        role == .assistant && status == .complete && text.isEmpty && reasoning.isEmpty && annotations.isEmpty
    }

    /// The page a finished read_web_page call opened.
    var readPageCard: ToolCard? {
        guard role == .tool, let state = toolState, state.name == ToolName.readWebPage.rawValue, state.status == .done,
              let card = state.card, card.buttonURL != nil else { return nil }
        return card
    }

    /// What this message adds to its turn's sources: a reply's search citations, or the page a
    /// read_web_page call opened.
    var sources: [Citation] {
        switch role {
        case .assistant:
            return citations
        case .tool:
            guard let card = readPageCard, let url = card.buttonURL else { return [] }
            return [Citation(url: url, title: card.title)]
        default:
            return []
        }
    }
}

/// Pages read one after another (with nothing shown between them) are drawn as one group, on
/// the first of them.
struct PageReads {
    /// Each group's cards, keyed by its first message.
    var cards: [UUID: [ToolCard]] = [:]
    /// The group's other messages, which the first one draws.
    var folded = Set<UUID>()

    init(_ messages: [Message]) {
        var lead: UUID?
        for m in messages {
            if let card = m.readPageCard {
                if let lead {
                    cards[lead, default: []].append(card)
                    folded.insert(m.id)
                } else {
                    lead = m.id
                    cards[m.id] = [card]
                }
            } else if !m.isBlankReply {
                // A reply that only called the next tool isn't drawn, so it doesn't split the group.
                lead = nil
            }
        }
    }
}

/// One reply to a user message: everything from just after it to the next user message.
struct TurnSummary {
    /// The turn's first message, whose siblings are the turn's other replies.
    let head: Message
    let assistants: [Message]
    /// What the whole turn cost: replies, images, speech and other tool work.
    let cost: Double
    /// A tool still waits for approval or is running, so the turn isn't over.
    let isPending: Bool

    var last: Message? { assistants.last }

    /// The footer sits under a finished turn, even one that ended on tools with no closing text.
    var hasFooter: Bool {
        guard let last, !isPending else { return false }
        return last.status == .complete || last.status == .cancelled
    }

    /// Everything the turn looked at, in order (a search, a page it read, another search), as one list.
    let citations: [Citation]

    /// Each turn's sources go under its last reply that's shown, so a turn has one sources pill.
    static func sourcesByMessage(_ turns: some Sequence<TurnSummary>, liveID: UUID?) -> [UUID: [Citation]] {
        var result: [UUID: [Citation]] = [:]
        for turn in turns {
            let citations = turn.citations
            guard !citations.isEmpty,
                  let owner = turn.assistants.last(where: { $0.id == liveID || !$0.isBlankReply }) else { continue }
            result[owner.id] = citations
        }
        return result
    }

    /// Every reply's text in the turn, for copying and sharing.
    var text: String {
        assistants.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Turns that have a reply, keyed by their last message of any role (where the footer goes).
    /// A summary card ends a turn too, so the footer stays with the replies above it.
    static func byLastMessage(_ messages: [Message]) -> [UUID: TurnSummary] {
        var result: [UUID: TurnSummary] = [:]
        var current: [Message] = []
        func close() {
            let assistants = current.filter { $0.role == .assistant }
            if let head = current.first, let end = current.last, !assistants.isEmpty {
                let pending = current.contains { $0.role == .tool && ($0.toolState?.status == .awaitingApproval || $0.toolState?.status == .running) }
                var seen = Set<String>()
                let citations = current.flatMap(\.sources).filter { seen.insert($0.url).inserted }
                result[end.id] = TurnSummary(head: head, assistants: assistants, cost: current.reduce(0) { $0 + $1.cost },
                                             isPending: pending, citations: citations)
            }
            current = []
        }
        for m in messages {
            if m.role == .user || m.role == .system { close() } else { current.append(m) }
        }
        close()
        return result
    }
}
