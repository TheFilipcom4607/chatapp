import SwiftUI
import SwiftData

/// Glass capsule in the nav bar: current model + quick switch to favorites.
struct ModelPickerButton: View {
    let conversation: Conversation?
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @Environment(ModelCatalog.self) private var catalog

    /// The last few chats, for models you've used lately without starring them.
    @Query(Self.recentChatsQuery) private var recentChats: [Conversation]
    /// Measured from your own replies, by model ID.
    @State private var speeds: [String: ModelSpeed] = [:]

    private static var recentChatsQuery: FetchDescriptor<Conversation> {
        var d = FetchDescriptor<Conversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        d.fetchLimit = 25
        return d
    }

    private var currentID: String { conversation?.modelID ?? app.draft.modelID }
    private var everyday: [String] { settings.favoriteModelIDs.filter { !settings.isTrial($0) } }
    private var trying: [String] { settings.favoriteModelIDs.filter { settings.isTrial($0) } }
    /// Up to three models from recent chats that aren't favorites, the open chat's first.
    private var recent: [String] {
        var ids: [String] = []
        for id in [currentID] + recentChats.map(\.modelID)
        where !settings.favoriteModelIDs.contains(id) && !ids.contains(id) && ids.count < 3 {
            ids.append(id)
        }
        return ids
    }
    private var newCount: Int { ModelRanking.newModels(catalog.models, since: settings.modelsSeenAt).count }
    /// The tiers this model sells, when it sells more than Standard.
    private var tiers: [ServiceTier: TierPrice]? {
        guard let t = catalog.tiers(currentID), t.count > 1 else { return nil }
        return t
    }
    private var tier: ServiceTier { chosenTier.resolved(in: tiers) }

    /// The tier the chat asks for, whether or not the current model sells it.
    private var chosenTier: ServiceTier { settings.serviceTier(chatTier, model: currentID) }
    /// A tier picked in this menu; it stays with the current model only.
    private var chatTier: String? { conversation.map(\.serviceTier) ?? app.draft.serviceTier }

    @State private var showsPopover = false

    var body: some View {
        picker
            .accessibilityValue(tier == .standard ? "" : tier.title)
            .task(id: currentID) {
                speeds = ModelSpeed.cached(from: app.context)
                await catalog.loadTiers(currentID)
                // The rows show the chat's tier price too; each model is looked up at most twice a day.
                for id in everyday + trying + recent where catalog.model(id)?.isFree == false { await catalog.loadTiers(id) }
            }
    }

    #if os(macOS)
    /// The Mac's picker: a popover with search and aligned price, IQ and speed columns, since a
    /// system menu only draws two lines of menu-sized text per model. ⌘K opens it.
    private var picker: some View {
        Button { showsPopover.toggle() } label: {
            HStack(spacing: 5) {
                if tiers != nil && tier != .standard {
                    Image(systemName: tier.icon).foregroundStyle(.secondary)
                }
                Text(catalog.displayName(currentID)).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }
        .keyboardShortcut("k", modifiers: .command)
        .fixedSize()
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            ModelPopover(
                currentID: currentID,
                chosenTier: chosenTier,
                tiers: tiers,
                tier: tier,
                sections: [("Favorites", everyday), ("Trying out", trying), ("Recent", recent)].filter { !$0.1.isEmpty },
                speeds: speeds,
                newCount: newCount,
                select: { select($0); showsPopover = false },
                setTier: setTier,
                open: { sheet in showsPopover = false; app.sheet = sheet }
            )
        }
    }
    #else
    private var picker: some View {
        Button { showsPopover = true } label: {
            HStack(spacing: 6) {
                if tiers != nil {
                    Image(systemName: tier.icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tier == .standard ? Theme.textTertiary : Theme.textSecondary)
                        .frame(width: 18)
                        .contentTransition(.symbolEffect(.replace))
                }
                Text(catalog.displayName(currentID))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(catalog.displayName(currentID))
        .popover(isPresented: $showsPopover, arrowEdge: .top) {
            ViewThatFits(in: .vertical) {
                menuContent.fixedSize(horizontal: false, vertical: true)
                ScrollView { menuContent }
            }
            .frame(width: 250)
            .frame(maxHeight: 518)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let tiers {
                // A native Menu's ControlGroup puts the fourth tier in a separate full-width row.
                let price = catalog.expectedPrice(currentID, chosen: chosenTier, rules: settings.routingRules,
                                                  routing: settings.modelRouting[currentID])?.price
                Text(tier.menuTitle(price ?? tiers[tier]))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 10)
                HStack(spacing: 0) {
                    ForEach(ServiceTier.allCases.filter { tiers[$0] != nil }) { t in
                        Button { setTier(t) } label: {
                            VStack(spacing: 5) {
                                Image(systemName: t.icon).font(.body).frame(height: 22).accessibilityHidden(true)
                                Text(t.title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .foregroundStyle(t == tier ? Theme.textPrimary : Theme.textSecondary)
                            .background(t == tier ? Theme.fillStrong : .clear, in: RoundedRectangle(cornerRadius: 13))
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(t.title)
                        .accessibilityValue(tiers[t]?.label ?? "")
                        .accessibilityAddTraits(t == tier ? .isSelected : [])
                    }
                }
                .padding(.horizontal, -9)
                Divider().padding(.vertical, 8)
            }
            Button { open(.modelPicker) } label: {
                HStack {
                    Image(systemName: "square.grid.2x2").frame(width: 20)
                    VStack(alignment: .leading) {
                        Text("All models…")
                        if newCount > 0 { Text("\(newCount) new").font(.caption).foregroundStyle(Theme.textSecondary) }
                    }
                    Spacer()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            Button { open(.favorites) } label: {
                HStack {
                    Image(systemName: "star").frame(width: 20)
                    Text("Edit favorites…")
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            modelSection("Favorites", ids: everyday)
            modelSection("Trying out", ids: trying)
            modelSection("Recent", ids: recent)
        }
        .buttonStyle(.plain)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func open(_ route: SheetRoute) {
        Haptics.selection()
        showsPopover = false
        app.sheet = route
    }

    @ViewBuilder private func modelSection(_ title: String, ids: [String]) -> some View {
        if !ids.isEmpty {
            Divider().padding(.vertical, 8)
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                .padding(.leading, 28).padding(.bottom, 4)
            ForEach(ids, id: \.self) { modelItem($0) }
        }
    }

    /// A model as a menu row: its name, with price, intelligence and your measured speed underneath.
    /// A release stamp ("1017") moves into that line, so names like "DeepSeek V4.1 Flash 1017" fit on one.
    private func modelItem(_ id: String) -> some View {
        let full = catalog.displayName(id)
        let split = ModelRanking.splitReleaseStamp(full)
        let model = catalog.model(id)
        var details: [String] = []
        if let stamp = split?.stamp { details.append(stamp) }
        if let model {
            let chosen = settings.serviceTier(id == currentID ? chatTier : nil, model: id)
            if let price = Self.price(id, model: model, chosen: chosen, catalog: catalog, settings: settings) {
                details.append((price.tier == .standard ? "" : "\(price.tier.title) ") + price.text)
            }
            if let slug = settings.modelRouting[id]?.pinned.first,
               let provider = catalog.endpoints[id]?.first(where: { $0.slug == slug })?.name {
                details.append("via \(provider)")
            }
            if let score = model.intelligence { details.append("IQ\u{00A0}\(Int(score.rounded()))") }
        }
        if let speed = speeds[id] { details.append("\(Int(speed.tokensPerSecond.rounded()))\u{00A0}tok/s") }
        // Non-breaking spaces inside each detail, so a long line wraps between them, never inside "81 tok/s".
        let subtitle = details.joined(separator: " · ")
        return Button {
            select(id)
            showsPopover = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.subheadline.bold()).frame(width: 20)
                    .opacity(id == currentID ? 1 : 0)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(split?.name ?? full).font(.callout.weight(.medium))
                    if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(Theme.textSecondary) }
                }
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(id == currentID ? .isSelected : [])
    }
    #endif

    /// A model's price per million tokens, in/out, at the tier it will actually be served at for the
    /// chat's chosen tier ("Free" for free models; nil when the price varies and isn't known).
    static func price(_ id: String, model: ORModel, chosen: ServiceTier, catalog: ModelCatalog,
                      settings: AppSettings) -> (tier: ServiceTier, text: String)? {
        if model.isFree { return (.standard, "Free") }
        if let expected = catalog.expectedPrice(id, chosen: chosen, rules: settings.routingRules,
                                                routing: settings.modelRouting[id]) {
            return (expected.tier, "\(Money.perMillion(expected.price.prompt))/\(Money.perMillion(expected.price.completion))")
        }
        guard !model.hasVariablePrice else { return nil }
        return (.standard, "\(Money.perMillion(model.promptPricePerMillion))/\(Money.perMillion(model.completionPricePerMillion))")
    }

    private func setTier(_ value: ServiceTier) {
        Haptics.selection()
        if let conversation { conversation.serviceTier = value.rawValue } else { app.draft.serviceTier = value.rawValue }
    }

    private func select(_ id: String) {
        Haptics.selection()
        if let conversation { conversation.switchModel(to: id) } else { app.draft.switchModel(to: id) }
    }
}

/// Full searchable OpenRouter catalog.
struct ModelBrowserView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case vision = "Vision", tools = "Tools", reasoning = "Reasoning", files = "PDFs", free = "Free"
        var id: String { rawValue }
    }
    enum Sort: String, CaseIterable, Identifiable {
        case popular = "Popular", smartest = "Smartest", value = "Value", coding = "Coding", lab = "Lab", newest = "Newest", cheapest = "Cheapest", context = "Context"
        var id: String { rawValue }
    }
    /// Pages besides a model's details.
    enum Route: Hashable { case rankings }
    /// A run of rows under one header; `title` is nil when the list isn't grouped.
    struct Group: Identifiable {
        let title: String?
        let models: [ORModel]
        var id: String { title ?? "" }
    }
    /// The big labs first when grouping by lab (OpenRouter id prefixes); the rest alphabetically.
    private static let labOrder = ["anthropic", "openai", "google", "x-ai", "deepseek", "meta-llama", "mistralai",
                                   "qwen", "moonshotai", "z-ai", "minimax", "nvidia", "microsoft", "amazon", "cohere"]

    var onPick: ((String) -> Void)? = nil
    /// The checkmarked model; defaults to the open chat's (or the draft's) model.
    var selectedID: String? = nil
    /// What picking does, as the buttons say it: "Use", or "Add" when picking adds a favorite.
    var pickTitle = "Use"
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @Environment(ModelCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var filters: Set<Filter> = []
    @State private var sort: Sort = .popular
    /// Filtered and sorted off the typing path, so the search field stays responsive.
    @State private var results: [ORModel] = []
    /// Measured from your own replies, by model ID.
    @State private var speeds: [String: ModelSpeed] = [:]
    @State private var picks: [ModelRanking.Pick] = []
    /// When you last opened the browser, read once as it opens; later releases are marked New.
    @State private var seenBefore: Date?
    @State private var didOpen = false
    /// Model detail pages pushed on the browser, by model ID.
    /// Model IDs, and the rankings page, pushed on the browser.
    @State private var path = NavigationPath()

    private var newIDs: Set<String> { ModelRanking.newModels(catalog.models, since: seenBefore) }
    /// Top picks lead the default view; a search, or a sort of your own, replaces them.
    private var showsPicks: Bool { query.isEmpty && sort == .popular && !picks.isEmpty }

    private var groups: [Group] {
        guard sort == .lab, !results.isEmpty else { return [Group(title: showsPicks ? "All models" : nil, models: results)] }
        let byLab = Dictionary(grouping: results) { $0.id.split(separator: "/").first.map(String.init) ?? "" }
        let rank = { (lab: String) in Self.labOrder.firstIndex(of: lab) ?? Self.labOrder.count }
        return byLab.keys
            .sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0 < $1 }
            .map { lab in
                let models = byLab[lab] ?? []
                return Group(title: models.first?.providerName ?? lab, models: models)
            }
    }

    private var currentID: String { selectedID ?? app.currentConversation?.modelID ?? app.draft.modelID }
    /// A tier picked in the model menu, which stays with the chat's current model only. Nil when
    /// picking the default model or a favorite.
    private var chatTier: String? {
        guard onPick == nil else { return nil }
        return app.currentConversation.map(\.serviceTier) ?? app.draft.serviceTier
    }
    /// Prices are shown at the tier the chat would get with each model.
    private func tier(for id: String) -> ServiceTier {
        settings.serviceTier(id == currentID ? chatTier : nil, model: id)
    }

    private func filtered(_ models: [ORModel]) -> [ORModel] {
        var list = models
        for f in filters {
            switch f {
            case .vision: list = list.filter(\.supportsVision)
            case .tools: list = list.filter(\.supportsTools)
            case .reasoning: list = list.filter(\.supportsReasoning)
            case .files: list = list.filter(\.supportsFiles)
            case .free: list = list.filter(\.isFree)
            }
        }
        return list
    }

    private func computeResults() -> [ORModel] {
        var list = filtered(catalog.models)
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = list.filter { $0.matches(search: q) }
        }
        switch sort {
        case .popular: break
        case .smartest:
            // Unscored models go last, in API order.
            list = list.filter { $0.intelligence != nil }.sorted { $0.intelligence! > $1.intelligence! }
                + list.filter { $0.intelligence == nil }
        case .value:
            // Models nearly as smart as the best, by smarts per dollar; then the rest, smartest first.
            let values = ModelRanking.valueScores(list, catalog: catalog.models)
            let rest = list.filter { values[$0.id] == nil }
            list = list.filter { values[$0.id] != nil }.sorted { values[$0.id]! > values[$1.id]! }
                + rest.filter { $0.intelligence != nil }.sorted { $0.intelligence! > $1.intelligence! }
                + rest.filter { $0.intelligence == nil }
        case .coding:
            list = list.filter { $0.coding != nil }.sorted { $0.coding! > $1.coding! }
                + list.filter { $0.coding == nil }
        case .newest, .lab: list.sort { ($0.created ?? 0) > ($1.created ?? 0) }
        // Unknown prices, routers' included, count as 999 and land last.
        case .cheapest: list.sort { ($0.promptPricePerMillion ?? 999) + ($0.completionPricePerMillion ?? 999) < ($1.promptPricePerMillion ?? 999) + ($1.completionPricePerMillion ?? 999) }
        case .context: list.sort { ($0.contextLength ?? 0) > ($1.contextLength ?? 0) }
        }
        return list
    }

    /// Recomputes the list and the picks, which follow the filter chips but not the search.
    private func refresh() {
        results = computeResults()
        picks = ModelRanking.topPicks(filtered(catalog.models), catalog: catalog.models, speeds: speeds)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if showsPicks {
                    Section {
                        ForEach(picks) { pick in row(pick.model, reasons: pick.reasons) }
                    } header: {
                        VStack(alignment: .leading, spacing: 12) {
                            filterBar
                            sectionTitle("Top picks")
                        }
                        .textCase(nil)
                    }
                }
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    Section {
                        if index == 0 && catalog.models.isEmpty, let error = catalog.lastError, !catalog.isLoading {
                            VStack(spacing: 10) {
                                Text("Couldn’t load models").font(.headline)
                                Text(error).font(.footnote).foregroundStyle(Theme.textSecondary)
                                Button("Try again") { Task { await catalog.refresh() } }.buttonStyle(.haloGlass)
                            }
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                        } else if index == 0 && catalog.models.isEmpty {
                            HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
                        } else if index == 0 && results.isEmpty {
                            Text(query.isEmpty ? "No models match these filters" : "No models match “\(query)”")
                                .font(.subheadline)
                                .foregroundStyle(Theme.textTertiary)
                                .frame(maxWidth: .infinity)
                                .listRowBackground(Color.clear)
                        }
                        ForEach(group.models) { model in row(model) }
                    } header: {
                        // The chips ride in the first header: an inset above the list, or a bar
                        // above it, glitches when the search bar takes over the navigation bar.
                        VStack(alignment: .leading, spacing: 12) {
                            if index == 0 && !showsPicks { filterBar }
                            if let title = group.title { sectionTitle(title) }
                        }
                        .textCase(nil)
                    }
                }
            }
            .listSectionSpacing(.compact)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await catalog.refresh(); refresh() }
            .background(Theme.background)
            .pinnedSearchable(text: $query, prompt: "Search \(catalog.models.count) models")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Models")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        // The current order in words: the bare arrows didn't say what they did.
                        // An HStack, not a Label: a toolbar shows a Label's icon alone.
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.arrow.down")
                            Text(sort.rawValue)
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 6)
                    }
                    .accessibilityLabel("Sort: \(sort.rawValue)")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { path.append(Route.rankings) } label: { Image(systemName: "chart.bar.xaxis") }
                        .accessibilityLabel("Rankings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
            .macSheetBar("Models") {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text(sort.rawValue)
                    }
                }
                .accessibilityLabel("Sort: \(sort.rawValue)")
            } trailing: {
                Button { path.append(Route.rankings) } label: { Image(systemName: "chart.bar.xaxis") }
                    .accessibilityLabel("Rankings")
                Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
            }
            .task(id: query) {
                // Let typing settle before re-filtering a few hundred rows.
                if !query.isEmpty { try? await Task.sleep(nanoseconds: 120_000_000) }
                guard !Task.isCancelled else { return }
                results = computeResults()
            }
            .task {
                speeds = ModelSpeed.load(from: app.context)
                picks = ModelRanking.topPicks(filtered(catalog.models), catalog: catalog.models, speeds: speeds)
            }
            .onAppear {
                // Anything released after your last visit is New for this one; the next visit starts from now.
                guard !didOpen else { return }
                didOpen = true
                seenBefore = settings.modelsSeenAt
                settings.modelsSeenAt = Date()
            }
            .onChange(of: filters) { _, _ in refresh() }
            .onChange(of: sort) { _, _ in results = computeResults() }
            .onChange(of: catalog.models.count) { _, _ in refresh() }
            .navigationDestination(for: Route.self) { _ in RankingsView { path.append($0) } }
            .navigationDestination(for: String.self) { id in
                ModelDetailView(modelID: id, isCurrent: id == currentID, isChatModel: onPick == nil && id == currentID, yourSpeed: speeds[id], pickTitle: pickTitle) { pick($0) }
            }
            .onAppear {
                if DemoSeeder.isDemo, ["modeldetail", "modelcompare"].contains(DemoSeeder.screen), path.isEmpty { path.append(currentID) }
                if DemoSeeder.isDemo, DemoSeeder.screen == "rankings", path.isEmpty { path.append(Route.rankings) }
            }
        }
        .presentationDetents([.large])
        .presentationBackground(.ultraThinMaterial)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.textTertiary)
    }

    private func row(_ model: ORModel, reasons: [ModelRanking.Reason] = []) -> some View {
        let expected = catalog.expectedPrice(model.id, chosen: tier(for: model.id), rules: settings.routingRules,
                                             routing: settings.modelRouting[model.id])
        return ModelRow(model: model, isSelected: model.id == currentID,
                 isFavorite: settings.favoriteModelIDs.contains(model.id),
                 isDefault: model.id == settings.defaultModelID, isNew: newIDs.contains(model.id),
                 reasons: reasons, speed: speeds[model.id],
                 tier: expected?.tier ?? .standard, tierPrice: expected?.price, showsCoding: sort == .coding) {
            settings.toggleFavorite(model.id)
            Haptics.selection()
        }
        .task { if !model.isFree { await catalog.loadTiers(model.id) } }
        .contentShape(Rectangle())
        // A tap opens the details, which have a Use button; a swipe or the menu uses it straight away.
        .onTapGesture { path.append(model.id) }
        .contextMenu { modelActions(model) }
        .swipeActions(edge: .trailing) {
            Button { pick(model.id) } label: { Label(pickTitle, systemImage: "checkmark") }
                .tint(Theme.fillStrong)
        }
        .swipeActions(edge: .leading) {
            if model.id != settings.defaultModelID {
                Button { makeDefault(model.id) } label: { Label("Default", systemImage: "checkmark.seal") }
                    .tint(.gray)
            }
        }
        .listRowBackground(Color.white.opacity(0.03))
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Filter.allCases) { f in
                    let on = filters.contains(f)
                    Button {
                        if on { filters.remove(f) } else { filters.insert(f) }
                        Haptics.selection()
                    } label: {
                        Text(f.rawValue)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .foregroundStyle(on ? Theme.onAccent : Theme.textSecondary)
                            .background(Capsule().fill(on ? Theme.accent : Theme.fill))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
        }
        // Scroll edge to edge, past the header's inset.
        .padding(.horizontal, -20)
    }

    @ViewBuilder
    private func modelActions(_ model: ORModel) -> some View {
        Button { pick(model.id) } label: { Label(pickTitle, systemImage: "checkmark") }
        Button { path.append(model.id) } label: { Label("Details", systemImage: "info.circle") }
        if model.id != settings.defaultModelID {
            Button { makeDefault(model.id) } label: { Label("Set as default model", systemImage: "checkmark.seal") }
        }
        Button { settings.toggleFavorite(model.id); Haptics.selection() } label: {
            settings.favoriteModelIDs.contains(model.id)
                ? Label("Remove from favorites", systemImage: "star.slash")
                : Label("Add to favorites", systemImage: "star")
        }
        if !settings.favoriteModelIDs.contains(model.id) {
            Button {
                settings.toggleFavorite(model.id)
                settings.setTrial(model.id, true)
                Haptics.selection()
            } label: { Label("Try out", systemImage: "flask") }
        } else {
            let trying = settings.isTrial(model.id)
            Button { settings.setTrial(model.id, !trying); Haptics.selection() } label: {
                trying ? Label("Move to everyday favorites", systemImage: "star")
                       : Label("Move to Trying out", systemImage: "flask")
            }
        }
        if model.intelligence != nil || model.coding != nil || model.agentic != nil || model.design != nil {
            Section("Scores") {
                if let v = model.intelligence { Text("Intelligence (IQ) \(Int(v.rounded()))") }
                if let v = model.coding { Text("Coding \(Int(v.rounded()))") }
                if let v = model.agentic { Text("Agentic \(Int(v.rounded()))") }
                if let v = model.design { Text("Design \(Int(v.rounded()))") }
            }
        }
        if let speed = speeds[model.id] {
            Section("Your replies") {
                Text("\(Int(speed.tokensPerSecond.rounded())) tokens per second")
                Text("\(ModelSpeed.seconds(speed.timeToFirstToken)) to first token")
                Text("Median of \(speed.replies) \(speed.replies == 1 ? "reply" : "replies")")
            }
        }
    }

    private func pick(_ id: String) {
        Haptics.selection()
        if let onPick { onPick(id) }
        else if let c = app.currentConversation { c.switchModel(to: id) }
        else { app.draft.switchModel(to: id) }
        dismiss()
    }

    private func makeDefault(_ id: String) {
        settings.defaultModelID = id
        Haptics.selection()
    }
}

struct ModelRow: View {
    let model: ORModel
    let isSelected: Bool
    let isFavorite: Bool
    var isDefault = false
    /// Released since you last opened the browser.
    var isNew = false
    /// Why it's a top pick, when it is one.
    var reasons: [ModelRanking.Reason] = []
    var speed: ModelSpeed? = nil
    /// The first available tier for this model.
    var tier: ServiceTier = .standard
    var tierPrice: TierPrice? = nil
    /// Show the coding score instead of intelligence, when the list is ranked by it.
    var showsCoding = false
    let toggleFavorite: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                if !reasons.isEmpty { PickReasons(reasons: reasons) }
                HStack(spacing: 6) {
                    Text(model.shortName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if isSelected { Image(systemName: "checkmark").foregroundStyle(Theme.textPrimary).font(.caption.weight(.bold)) }
                    if isDefault {
                        Text("DEFAULT")
                            .font(.readout(.caption2, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accent, in: Capsule())
                    }
                    if isNew {
                        Text("NEW")
                            .font(.readout(.caption2, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.fill, in: Capsule())
                    }
                }
                Text(speed.map { "\(model.providerName) · \($0.summary)" } ?? model.providerName)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                // Badges never shrink, so a row too wide for them (a tier mark plus a score) pushed
                // the whole cell past the list's insets. Drop capability icons from the end until it fits.
                ViewThatFits(in: .horizontal) {
                    ForEach((0...capabilityIcons.count).reversed(), id: \.self) { badges(icons: $0) }
                }
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button(action: toggleFavorite) {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(isFavorite ? Theme.textPrimary : Theme.textTertiary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
        }
        .padding(.vertical, 4)
    }

    private var capabilityIcons: [String] {
        [(model.supportsVision, "eye"), (model.supportsTools, "wrench.and.screwdriver"),
         (model.supportsReasoning, "brain"), (model.supportsFiles, "doc.richtext")]
            .filter(\.0).map(\.1)
    }

    private func badges(icons: Int) -> some View {
        HStack(spacing: 5) {
            if model.isFree { Badge(text: "Free", color: .white) }
            else if let tierPrice {
                Badge(text: tierPrice.label, color: .white, systemImage: tier.symbol)
                    .accessibilityLabel("\(tier.title) price \(tierPrice.label)")
            } else if model.hasVariablePrice {
                Badge(text: "Varies", color: .white)
            } else {
                Badge(text: "\(Money.perMillion(model.promptPricePerMillion)) / \(Money.perMillion(model.completionPricePerMillion))", color: .white)
            }
            if showsCoding, let score = model.coding {
                Badge(text: "Code\u{00A0}\(Int(score.rounded()))", color: .white)
                    .accessibilityLabel("Coding \(Int(score.rounded()))")
            } else if !showsCoding, let score = model.intelligence {
                // "IQ", as in the model menu and the thinking menu.
                Badge(text: "IQ\u{00A0}\(Int(score.rounded()))", color: .white)
                    .accessibilityLabel("Intelligence \(Int(score.rounded()))")
            }
            if let ctx = model.contextLength { Badge(text: TokenFormat.short(ctx), color: .white) }
            ForEach(capabilityIcons.prefix(icons), id: \.self) { Image(systemName: $0).font(.caption2) }
        }
    }
}

/// "Smartest · Best for coding" over a top pick, with the first reason's icon.
struct PickReasons: View {
    let reasons: [ModelRanking.Reason]
    var body: some View {
        HStack(spacing: 5) {
            if let first = reasons.first { Image(systemName: first.icon) }
            Text(reasons.map(\.rawValue).joined(separator: " · "))
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Theme.textSecondary)
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var systemImage: String? = nil
    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .lineLimit(1)
        .fixedSize()
        .font(.readout(.caption2, weight: .medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.1), in: Capsule())
    }
}
