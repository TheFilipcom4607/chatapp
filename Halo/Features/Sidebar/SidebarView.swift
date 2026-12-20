import SwiftUI
import SwiftData

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @Environment(AccountStore.self) private var account
    @Environment(ChatEngine.self) private var engine
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Query(sort: \Persona.sortIndex) private var personas: [Persona]
    @Query private var usage: [UsageRecord]
    @State private var renaming: Conversation?
    @State private var deleting: Conversation?
    @State private var renameText = ""
    /// The row under the Mac's pointer, which gets a faint highlight.
    @State private var hoveredID: UUID?
    @State private var query = ""
    @State private var searchedQuery = ""
    @State private var hits: [ChatSearch.Hit] = []
    @FocusState private var searchFocused: Bool
    #if os(macOS)
    @AppStorage("sidebar.personasExpanded") private var personasExpanded = true
    #endif

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var visible: [Conversation] { conversations.filter { !$0.isArchived } }
    private var archivedCount: Int { conversations.count - visible.count }

    private var todaySpend: Double {
        let start = Calendar.current.startOfDay(for: .now)
        return usage.filter { $0.date >= start }.reduce(0) { $0 + $1.cost }
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    private var iosBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            searchField
            if !isSearching && !searchFocused { personaList }
            let results = query == searchedQuery ? hits : []
            List {
                if isSearching {
                    let byID = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                    ForEach(results) { hit in
                        if let conversation = byID[hit.id] { row(conversation, hit: hit) }
                    }
                } else {
                    ForEach(groups, id: \.title) { group in
                        Section {
                            ForEach(group.items) { conversation in
                                row(conversation)
                            }
                        } header: {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .textCase(nil)
                        }
                    }
                    if archivedCount > 0 {
                        Button { app.sheet = .archived } label: {
                            Label("Archived (\(archivedCount))", systemImage: "archivebox")
                                .font(.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListRowHeight, 40)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if isSearching && searchedQuery == query && results.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.largeTitle)
                        Text("No chats match “\(query)”").font(.subheadline)
                    }
                    .foregroundStyle(Theme.textTertiary)
                } else if !isSearching && conversations.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.text.bubble.right").font(.largeTitle)
                        Text("Your chats will appear here").font(.subheadline)
                    }
                    .foregroundStyle(Theme.textTertiary)
                }
            }
            footer
        }
        .background(Theme.elevated.ignoresSafeArea())
        .animation(Motion.snappy, value: isSearching || searchFocused)
        .task(id: query) {
            searchedQuery = ""
            guard isSearching else { hits = []; return }
            try? await Task.sleep(nanoseconds: 180_000_000)   // let typing settle
            guard !Task.isCancelled else { return }
            hits = ChatSearch.run(query, conversations: conversations, context: app.context)
            searchedQuery = query
        }
        .onChange(of: conversations.count) { _, _ in
            if isSearching { hits = ChatSearch.run(query, conversations: conversations, context: app.context) }
        }
        .onChange(of: app.sidebarOpen) { _, open in
            if !open { searchFocused = false }
        }
        .onChange(of: app.searchFocusTick) { _, _ in searchFocused = true }
        .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Save") {
                if let renaming {
                    renaming.title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    renaming.titleIsSet = true
                    try? app.context.save()
                    if isSearching { hits = ChatSearch.run(query, conversations: conversations, context: app.context) }
                    Haptics.selection()
                }
                renaming = nil
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmDeletion(of: $deleting)
    }

    #if os(macOS)
    /// The Mac's sidebar: a system sidebar list, so selection, row height, section headers, the
    /// search field and the glass panel are the ones every Mac app has.
    private var macBody: some View {
        // Under the list, not a safe-area inset: a sidebar list scrolls its last rows under one.
        VStack(spacing: 0) {
            macList
            macFooter
        }
        .onDeleteCommand {
            if let id = app.currentConversationID, let c = conversations.first(where: { $0.id == id }) { deleting = c }
        }
        .task(id: query) {
            guard isSearching else { hits = []; return }
            try? await Task.sleep(nanoseconds: 180_000_000)   // let typing settle
            guard !Task.isCancelled else { return }
            hits = ChatSearch.run(query, conversations: conversations, context: app.context)
        }
        .onChange(of: app.searchFocusTick) { _, _ in searchFocused = true }
        .alert("Rename Chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let renaming { renaming.title = renameText; renaming.titleIsSet = true; try? app.context.save() }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmDeletion(of: $deleting)
    }

    private var macList: some View {
        List(selection: selection) {
            if isSearching {
                let byID = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                ForEach(hits) { hit in
                    if let conversation = byID[hit.id] { macRow(conversation, hit: hit) }
                }
            } else {
                Section("Personas", isExpanded: $personasExpanded) {
                    ForEach(personas) { p in
                        Button { app.newChat(persona: p) } label: {
                            // Not a Label: the sidebar draws a Label's icon in full white whatever its style.
                            HStack(spacing: 6) {
                                Image(systemName: p.icon)
                                    .foregroundStyle(Theme.textSecondary)
                                    .frame(width: 20)
                                Text(p.name)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New chat with \(p.name)")
                        .contextMenu {
                            Button { app.newChat(persona: p) } label: { Label("New Chat", systemImage: "square.and.pencil") }
                            Button { app.sheet = .personaEditor(p.id) } label: { Label("Edit Persona…", systemImage: "pencil") }
                        }
                    }
                    Button { app.sheet = .personaEditor(nil) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus").frame(width: 20)
                            Text("New Persona…")
                        }
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.items) { macRow($0) }
                    }
                }
                if archivedCount > 0 {
                    Button { app.sheet = .archived } label: {
                        Label("Archived (\(archivedCount))", systemImage: "archivebox")
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.sidebar)
        // The app's tint is white, which would draw white text on a white selection.
        .tint(Color(white: 0.42))
        .searchable(text: $query, placement: .sidebar, prompt: "Search chats")
        .searchFocused($searchFocused)
        .overlay {
            if isSearching && hits.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if !isSearching && visible.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.text.bubble.right").font(.title)
                    Text("Your chats will appear here").font(.subheadline)
                }
                .foregroundStyle(Theme.textTertiary)
                .padding(.top, 120)
            }
        }
    }

    /// The list's selection is the open chat; picking a search hit also scrolls to its message.
    private var selection: Binding<UUID?> {
        Binding(get: { app.currentConversationID }, set: { id in
            guard let id, id != app.currentConversationID,
                  let conversation = conversations.first(where: { $0.id == id }) else { return }
            app.open(conversation, revealing: hits.first { $0.id == id }?.messageID)
        })
    }

    private func macRow(_ conversation: Conversation, hit: ChatSearch.Hit? = nil) -> some View {
        HStack(spacing: 6) {
            if hit != nil && conversation.isArchived {
                Image(systemName: "archivebox").font(.caption).foregroundStyle(Theme.textTertiary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if hit != nil {
                        Text(ChatSearch.highlighted(conversation.title, query: query))
                    } else {
                        Text(conversation.title)
                    }
                }
                .lineLimit(1)
                if let snippet = hit?.snippet {
                    Text(ChatSearch.highlighted(snippet, query: query))
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, hit == nil ? 0 : 3)
            Spacer(minLength: 4)
            if engine.isBusy(conversation) { EclipseMark(size: 10, orbiting: true) }
        }
        .tag(conversation.id)
        .help(conversation.title)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { deleting = conversation } label: { Label("Delete", systemImage: "trash") }
            Button { withAnimation { app.setArchived(conversation, !conversation.isArchived) } } label: {
                Label(conversation.isArchived ? "Unarchive" : "Archive",
                      systemImage: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
            }
        }
        .swipeActions(edge: .leading) {
            Button { withAnimation { app.togglePin(conversation) } } label: {
                Label(conversation.isPinned ? "Unpin" : "Pin", systemImage: conversation.isPinned ? "pin.slash" : "pin")
            }
        }
        .contextMenu { rowMenu(conversation) }
    }

    /// Balance and settings, pinned under the list.
    private var macFooter: some View {
        HStack(spacing: 4) {
            Button { app.sheet = .spend } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.headline)
                        .font(.readout(.body, weight: .semibold))
                        .contentTransition(.numericText())
                        .foregroundStyle(Theme.textPrimary)
                    Text("\(account.balanceLabel) · Halo today \(Money.format(todaySpend))")
                        .font(.readout(.caption2))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .hoverHighlight(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .help("Spending")
            Button { app.sheet = .settings } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .hoverHighlight(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .animation(Motion.snappy, value: account.headline)
    }
    #endif

    @ViewBuilder private func rowMenu(_ conversation: Conversation) -> some View {
        Button { renameText = conversation.title; renaming = conversation } label: { Label("Rename…", systemImage: "pencil") }
        Button { withAnimation { app.togglePin(conversation) } } label: {
            Label(conversation.isPinned ? "Unpin" : "Pin", systemImage: "pin")
        }
        if conversation.isPinned && !isSearching {
            let pinned = AppModel.pinOrdered(visible.filter(\.isPinned))
            if pinned.first?.id != conversation.id {
                Button { withAnimation { app.movePinned(conversation, by: -1) } } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if pinned.last?.id != conversation.id {
                Button { withAnimation { app.movePinned(conversation, by: 1) } } label: { Label("Move Down", systemImage: "arrow.down") }
            }
        }
        Button { withAnimation { app.setArchived(conversation, !conversation.isArchived) } } label: {
            Label(conversation.isArchived ? "Unarchive" : "Archive", systemImage: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
        }
        ShareLink(item: ExportService.markdown(for: conversation)) { Label("Share as Markdown", systemImage: "square.and.arrow.up") }
        Divider()
        Button(role: .destructive) { deleting = conversation } label: { Label("Delete…", systemImage: "trash") }
    }

    private var header: some View {
        HStack {
            Text("Halo").font(.display(.title2, weight: .semibold))
            Spacer()
            Button { app.newChat() } label: {
                Image(systemName: "square.and.pencil")
                    .font(.body.weight(.semibold))
                    .frame(width: 42, height: 42)
            }
            .buttonStyle(.haloGlass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("New chat")
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(Theme.textTertiary)
            TextField("Search chats", text: $query)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !query.isEmpty || searchFocused {
                Button {
                    query = ""
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.fill, in: Capsule())
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    /// One row of chips however many personas there are, so they never push the chats down.
    /// A tap starts a chat with that persona; a long press edits it.
    private var personaList: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(personas) { p in
                        Button { app.newChat(persona: p) } label: {
                            Label(p.name, systemImage: p.icon)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 12)
                                .frame(height: 34)
                                .background(Theme.fill, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button { app.newChat(persona: p) } label: { Label("New chat", systemImage: "square.and.pencil") }
                            Button { app.sheet = .personaEditor(p.id) } label: { Label("Edit persona", systemImage: "pencil") }
                        }
                    }
                    Button { app.sheet = .personaEditor(nil) } label: {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(Theme.fill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New persona")
                }
                .padding(.horizontal, 14)
            }
            .horizontalScrollFade()
            Divider().overlay(Theme.hairline).padding(.top, 12)
        }
    }

    private func row(_ conversation: Conversation, hit: ChatSearch.Hit? = nil) -> some View {
        let selected = app.currentConversationID == conversation.id
        return Button {
            app.open(conversation, revealing: hit?.messageID)
            searchFocused = false
        } label: {
            HStack(spacing: 10) {
                if conversation.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Theme.textTertiary) }
                if hit != nil && conversation.isArchived { Image(systemName: "archivebox").font(.caption2).foregroundStyle(Theme.textTertiary) }
                VStack(alignment: .leading, spacing: 2) {
                    Group {
                        if hit != nil {
                            Text(ChatSearch.highlighted(conversation.title, query: query))
                        } else {
                            Text(conversation.title)
                        }
                    }
                    .font(.display(.callout))
                    .foregroundStyle(selected ? Color.white : Theme.textPrimary.opacity(0.88))
                    .lineLimit(1)
                    if let snippet = hit?.snippet {
                        Text(ChatSearch.highlighted(snippet, query: query))
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if engine.isBusy(conversation) { EclipseMark(size: 11, orbiting: true) }
            }
            .padding(.vertical, 1)
            #if os(macOS)
            // The Mac's rows start nearer the edge than iOS's, onto the selected row's marker.
            .padding(.leading, 10)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { inside in
            if inside { hoveredID = conversation.id } else if hoveredID == conversation.id { hoveredID = nil }
        }
        #endif
        .listRowBackground(
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? Color.white.opacity(0.08) : hoveredID == conversation.id ? Color.white.opacity(0.045) : .clear)
                    .animation(.easeOut(duration: 0.12), value: hoveredID == conversation.id)
                if selected {
                    Capsule().fill(Theme.corona).frame(width: 3, height: 16).padding(.leading, 6)
                }
            }
        )
        .listRowSeparator(.hidden)
        // Icons only: with titles the buttons are so wide the row has to slide most of the way over.
        .swipeActions(edge: .trailing) {
            if conversation.isArchived {
                Button { withAnimation { app.setArchived(conversation, false) } } label: { SwipeIcon("Unarchive", systemImage: "tray.and.arrow.up") }
                    .tint(Color(white: 0.35))
            } else {
                Button { withAnimation { app.setArchived(conversation, true) } } label: { SwipeIcon("Archive", systemImage: "archivebox") }
                    .tint(Color(white: 0.35))
            }
            Button { deleting = conversation } label: { SwipeIcon("Delete", systemImage: "trash") }
                .tint(Theme.negative)
        }
        .swipeActions(edge: .leading) {
            Button { withAnimation { app.togglePin(conversation) } } label: {
                SwipeIcon(conversation.isPinned ? "Unpin" : "Pin", systemImage: conversation.isPinned ? "pin.slash" : "pin")
            }
            .tint(Color(white: 0.35))
        }
        .contextMenu { rowMenu(conversation) }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { app.sheet = .spend } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.headline)
                            .font(.readout(.headline, weight: .semibold))
                            .contentTransition(.numericText())
                            .foregroundStyle(Theme.textPrimary)
                        Text("\(account.balanceLabel) · Halo today \(Money.format(todaySpend))")
                            .font(.readout())
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                }
                .padding(10)
                .glassCard(cornerRadius: 20, interactive: true)
            }
            .buttonStyle(.plain)
            Button { app.sheet = .settings } label: {
                Image(systemName: "gearshape")
                    .font(.body)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.haloGlass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .animation(Motion.snappy, value: account.headline)
    }

    private struct ChatGroup {
        let title: String
        let items: [Conversation]
    }

    private var groups: [ChatGroup] {
        let cal = Calendar.current
        let now = Date()
        var pinned: [Conversation] = []
        var buckets: [(String, [Conversation])] = [("Today", []), ("Yesterday", []), ("Previous 7 days", []), ("Previous 30 days", [])]
        var older: [String: [Conversation]] = [:]
        var olderOrder: [String] = []
        let monthFormatter = DateFormatter()
        monthFormatter.dateFormat = "MMMM yyyy"
        for c in visible {
            if c.isPinned { pinned.append(c); continue }
            let d = c.updatedAt
            if cal.isDateInToday(d) { buckets[0].1.append(c) }
            else if cal.isDateInYesterday(d) { buckets[1].1.append(c) }
            else if let days = cal.dateComponents([.day], from: d, to: now).day, days < 7 { buckets[2].1.append(c) }
            else if let days = cal.dateComponents([.day], from: d, to: now).day, days < 30 { buckets[3].1.append(c) }
            else {
                let key = monthFormatter.string(from: d)
                if older[key] == nil { olderOrder.append(key) }
                older[key, default: []].append(c)
            }
        }
        var result: [ChatGroup] = []
        if !pinned.isEmpty { result.append(ChatGroup(title: "Pinned", items: AppModel.pinOrdered(pinned))) }
        for (title, items) in buckets where !items.isEmpty { result.append(ChatGroup(title: title, items: items)) }
        for key in olderOrder { result.append(ChatGroup(title: key, items: older[key] ?? [])) }
        return result
    }
}

/// A swipe action's label: the icon alone, with the title for VoiceOver.
struct SwipeIcon: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Image(systemName: systemImage).accessibilityLabel(title)
    }
}

extension View {
    /// Asks before a chat is deleted: it can't be undone, and its images and files go with it.
    func confirmDeletion(of conversation: Binding<Conversation?>) -> some View {
        modifier(ConfirmChatDeletion(conversation: conversation))
    }
}

private struct ConfirmChatDeletion: ViewModifier {
    @Binding var conversation: Conversation?
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete “\(conversation?.title ?? "")”?",
            isPresented: Binding(get: { conversation != nil }, set: { if !$0 { conversation = nil } }),
            titleVisibility: .visible,
            presenting: conversation
        ) { c in
            Button("Delete chat", role: .destructive) { withAnimation { app.delete(c) } }
        } message: { _ in
            Text("This can't be undone. Its images and files are deleted too.")
        }
    }
}
