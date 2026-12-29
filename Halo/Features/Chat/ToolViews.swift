import SwiftUI
import AVKit
import EventKit

struct ToolMessageView: View {
    let message: Message
    let conversation: Conversation
    /// For the first of several pages read in a row, all of their cards (the others aren't drawn).
    var pages: [ToolCard] = []
    @Environment(ChatEngine.self) private var engine

    /// Part of the reply that's running now (nothing the user sent comes after it).
    private var isInLiveReply: Bool {
        guard engine.isBusy(conversation) else { return false }
        let lastUser = conversation.orderedMessages.last { $0.role == .user }?.sortIndex ?? -1
        return message.sortIndex > lastUser
    }

    var body: some View {
        if let state = message.toolState {
            switch ToolName(rawValue: state.name) {
            case .generateImage, .generateVideo:
                if state.status == .awaitingApproval, let params = state.approval {
                    ApprovalCard(message: message, conversation: conversation, kind: ToolName(rawValue: state.name)!, initial: params)
                } else {
                    MediaToolResult(message: message, state: state)
                }
            case .generateSpeech:
                VStack(alignment: .leading, spacing: 8) {
                    if let item = message.media.first {
                        AudioPlayerView(item: item)
                    } else {
                        ToolStatusChip(state: state, icon: "waveform", title: "Speech")
                    }
                }
            case .runCode:
                CodeRunCard(state: state, media: message.media)
            case .shell, .runCommand:
                // While it waits, the approval popup above the composer shows the command.
                if state.status != .awaitingApproval {
                    ShellCard(state: state, isLive: isInLiveReply)
                }
            case .createArtifact, .updateArtifact:
                if let id = state.artifactID {
                    ArtifactCard(artifactID: id, version: state.artifactVersion, isUpdate: state.name == ToolName.updateArtifact.rawValue)
                } else {
                    ToolStatusChip(state: state, icon: "doc.richtext", title: "Document")
                }
            case .createEvent, .createReminder:
                if state.status == .awaitingApproval, let params = state.approval {
                    EventApprovalCard(message: message, conversation: conversation,
                                      isReminder: state.name == ToolName.createReminder.rawValue, initial: params)
                } else if let card = state.card, state.status == .done {
                    InfoToolCard(card: card)
                } else {
                    ToolStatusChip(state: state, icon: "calendar", title: ToolName(rawValue: state.name)?.displayName ?? "Calendar")
                }
            case .createQuiz:
                if state.quiz != nil, state.status == .done {
                    QuizCard(message: message, conversation: conversation)
                } else {
                    ToolStatusChip(state: state, icon: Self.icon(for: state.name), title: "Quiz")
                }
            case .readWebPage:
                if !pages.isEmpty {
                    WebPagesResult(cards: pages, isLive: isInLiveReply)
                } else if let card = state.card, state.status == .done {
                    WebPagesResult(cards: [card], isLive: isInLiveReply)
                } else {
                    ToolStatusChip(state: state, icon: Self.icon(for: state.name), title: ToolName(rawValue: state.name)?.displayName ?? state.name)
                }
            case .deviceInfo, .openInApp, .getLocation, .getWeather, .searchPlaces, .getDirections, .listEvents, .listReminders:
                if let card = state.card, state.status == .done {
                    InfoToolCard(card: card)
                } else {
                    ToolStatusChip(state: state, icon: Self.icon(for: state.name), title: ToolName(rawValue: state.name)?.displayName ?? state.name)
                }
            case .browserOpen, .browserRead, .browserClick, .browserType, .browserPress, .browserScroll:
                // While it waits, the approval popup above the composer says what it'll do.
                if state.status != .awaitingApproval {
                    ToolStatusChip(state: state, icon: Self.icon(for: state.name), title: "Chrome")
                }
            case .none:
                ToolStatusChip(state: state, icon: "wrench.and.screwdriver", title: state.name)
            }
        }
    }
}

extension ToolMessageView {
    static func icon(for tool: String) -> String {
        switch ToolName(rawValue: tool) {
        case .readWebPage: return "doc.text"
        case .deviceInfo: return "iphone"
        case .openInApp: return "arrow.up.forward.app"
        case .getLocation: return "location"
        case .getWeather: return "cloud.sun"
        case .searchPlaces: return "map"
        case .getDirections: return "car"
        case .listEvents, .createEvent: return "calendar"
        case .listReminders, .createReminder: return "checklist"
        case .createQuiz: return "checklist.checked"
        case .browserOpen, .browserRead: return "macwindow"
        case .browserClick: return "cursorarrow.click"
        case .browserType, .browserPress: return "keyboard"
        case .browserScroll: return "arrow.up.and.down"
        default: return "wrench.and.screwdriver"
        }
    }
}

/// Pages the model read in a row: the full cards while the reply runs, then one pill with the
/// sites' icons ("Read ebus.ee", "Read 3 pages") that opens them again, so finished replies
/// aren't pushed down by them.
struct WebPagesResult: View {
    let cards: [ToolCard]
    let isLive: Bool
    @State private var expanded = false

    private var pages: [Citation] {
        cards.compactMap { card in card.buttonURL.map { Citation(url: $0, title: card.title) } }
    }

    /// Up to three different sites, for the overlapping icons.
    private var sites: [Citation] {
        var seen = Set<String>()
        return Array(pages.filter { seen.insert($0.host).inserted }.prefix(3))
    }

    private var label: String {
        cards.count == 1 ? "Read \(pages.first?.host ?? cards[0].title)" : "Read \(cards.count) pages"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isLive {
                Button {
                    withAnimation(Motion.snappy) { expanded.toggle() }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 8) {
                        HStack(spacing: -6) {
                            ForEach(sites) { SiteMark(citation: $0, size: 20) }
                        }
                        Text(label)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.textTertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 12)
                    .frame(height: 32)
                    .glassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(label). \(expanded ? "Hide" : "Show") \(cards.count == 1 ? "page" : "pages")")
            }
            if isLive || expanded {
                ForEach(Array(cards.enumerated()), id: \.offset) { _, card in
                    InfoToolCard(card: card)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

struct ToolStatusChip: View {
    let state: ToolState
    let icon: String
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            if state.status == .running { Spinner(size: 13) } else {
                Image(systemName: state.status == .failed ? "exclamationmark.circle" : state.status == .declined ? "xmark.circle" : icon)
                    .foregroundStyle(state.status == .failed ? Theme.negative : Theme.textSecondary)
            }
            Text(state.summary ?? title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
            if let output = state.output, state.status == .failed {
                Text(output).font(.caption2).foregroundStyle(Theme.textTertiary).lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassCapsule(interactive: false)
    }
}

// MARK: - Approval

struct ApprovalCard: View {
    let message: Message
    let conversation: Conversation
    let kind: ToolName
    let initial: ApprovalParams

    @Environment(ChatEngine.self) private var engine
    @Environment(ModelCatalog.self) private var catalog
    @Environment(AppSettings.self) private var settings
    @State private var params: ApprovalParams
    @State private var estimate: Double?
    /// Extra high and max quality: the estimate is a floor.
    @State private var estimateIsFloor = false

    init(message: Message, conversation: Conversation, kind: ToolName, initial: ApprovalParams) {
        self.message = message
        self.conversation = conversation
        self.kind = kind
        self.initial = initial
        _params = State(initialValue: initial)
    }

    private var isVideo: Bool { kind == .generateVideo }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: isVideo ? "film" : "photo")
                    .font(.body)
                    .foregroundStyle(Theme.textSecondary)
                Text(isVideo ? "Generate video" : "Generate image").font(.headline)
                Spacer()
            }

            TextField("Prompt", text: $params.prompt, axis: .vertical)
                .lineLimit(2...8)
                .font(.callout)
                .padding(12)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if let refs = params.referenceIDs, !refs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text(isVideo ? "First frame" : "References").font(.caption).foregroundStyle(Theme.textSecondary)
                        ForEach(refs, id: \.self) { ref in
                            if let item = engine.tools.findImage(ref: ref, in: conversation) {
                                AttachmentThumb(item: item, size: 44)
                            }
                        }
                    }
                }
            }

            modelMenu

            if isVideo { videoOptions } else { imageOptions }

            HStack(spacing: 12) {
                if let estimate {
                    Label("\(estimateIsFloor ? "≥" : "≈") \(Money.format(estimate))", systemImage: "creditcard")
                        .font(.readout(.footnote, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .contentTransition(.numericText())
                }
                Spacer()
                Button("Skip") {
                    engine.resolveApproval(message, approve: false, params: params, in: conversation)
                }
                .buttonStyle(.haloGlass)
                Button {
                    var p = params
                    p.estimatedCost = estimate
                    engine.resolveApproval(message, approve: true, params: p, in: conversation)
                } label: {
                    Text("Generate")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 18)
                        .frame(height: 38)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(params.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .glassCard(cornerRadius: 24)
        .task(id: "\(params.model)|\(params.duration ?? 0)|\(params.resolution ?? "")|\(params.count ?? 1)|\(params.generateAudio ?? false)|\(params.quality ?? "")") {
            await updateEstimate()
        }
    }

    private var modelMenu: some View {
        MediaModelMenu(kind: isVideo ? .video : .image, selectedID: params.model,
                       hasReferences: !(params.referenceIDs ?? []).isEmpty) { id in
            params.model = id
            if isVideo { normalizeVideo() } else { normalizeImage() }
        } label: {
            HStack {
                Image(systemName: "cpu")
                Text(catalog.mediaName(isVideo ? .video : .image, params.model)).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var imageOptions: some View {
        let info = catalog.imageModel(params.model)
        let offered = (info?.aspectRatios.isEmpty == false ? info!.aspectRatios : ["1:1", "16:9", "9:16", "4:3", "3:4"]).filter { $0 != "auto" }
        // Common shapes first, so 16:9 isn't pushed off the row by 1:8 and 4:1.
        let common = ["1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "4:5", "5:4", "21:9"]
        let ratios = common.filter(offered.contains) + offered.filter { !common.contains($0) }
        return VStack(alignment: .leading, spacing: 10) {
            ChipPicker(title: "Shape", options: ratios, selection: Binding(get: { params.aspectRatio ?? "1:1" }, set: { params.aspectRatio = $0 }))
            if let info, info.aspectRatios.isEmpty {
                Text("This model doesn't publish its settings, so these sizes are common ones and may not all work.")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if let res = info?.resolutions, !res.isEmpty {
                ChipPicker(title: "Size", options: res, selection: Binding(get: { params.resolution ?? (res.contains("1K") ? "1K" : res.first!) }, set: { params.resolution = $0 }))
            }
            if let info, !info.qualities.isEmpty {
                let fallback = ImageQuality.defaultValue(for: info) ?? info.qualities[0]
                ChipPicker(title: "Quality", options: info.qualities, selection: Binding(get: { params.quality ?? fallback }, set: { params.quality = $0 }),
                           label: ImageQuality.label)
            }
            #if os(macOS)
            if let most = info.map({ min($0.maxCount, 4) }), most > 1 {
                // Chips like Shape and Quality above: the Mac's stepper is a tiny control that
                // squeezed against its label.
                ChipPicker(title: "Images", options: (1...most).map(String.init),
                           selection: Binding(get: { String(params.count ?? 1) }, set: { params.count = Int($0) ?? 1 }))
            }
            #else
            // The executor repeats single-image calls, so the total must always be visible before approval.
            Stepper(value: Binding(get: { params.count ?? 1 }, set: { params.count = $0 }), in: 1...4) {
                Text("\(params.count ?? 1) image\((params.count ?? 1) == 1 ? "" : "s")").font(.subheadline)
            }
            #endif
            if info?.supportsTransparency == true {
                Toggle(isOn: Binding(get: { params.background == "transparent" }, set: { params.background = $0 ? "transparent" : nil })) {
                    Text("Transparent background").font(.subheadline)
                }
            }
            // Not for an edit: image-to-image requests can't stream, so they always arrive whole.
            if info?.streams == true, (params.referenceIDs ?? []).isEmpty {
                Toggle(isOn: Binding(get: { params.stream ?? true }, set: { params.stream = $0 })) {
                    Text("Show it as it draws").font(.subheadline)
                }
            }
        }
    }

    /// Keeps the ratio, size and count to what the newly picked image model accepts.
    private func normalizeImage() {
        guard let info = catalog.imageModel(params.model) else { return }
        let ratios = info.aspectRatios.filter { $0 != "auto" }
        if !ratios.isEmpty, let cur = params.aspectRatio, !ratios.contains(cur) {
            params.aspectRatio = ratios.contains("1:1") ? "1:1" : ratios.first
        }
        if let cur = params.resolution, !info.resolutions.contains(cur) {
            params.resolution = info.resolutions.isEmpty ? nil : (info.resolutions.contains("1K") ? "1K" : info.resolutions.first)
        }
        #if os(macOS)
        if let n = params.count, n > info.maxCount { params.count = info.maxCount }
        #endif
        if !info.qualities.contains(params.quality ?? "") { params.quality = ImageQuality.defaultValue(for: info) }
        if !info.supportsTransparency { params.background = nil }
        params.stream = info.streams ? (params.stream ?? true) : nil
    }

    private var videoOptions: some View {
        let info = catalog.videoModel(params.model)
        // The catalog can report empty lists; fall back so the pickers always have options.
        let durations = info?.supportedDurations.flatMap { $0.isEmpty ? nil : $0 } ?? [4, 6, 8]
        let resolutions = info?.supportedResolutions.flatMap { $0.isEmpty ? nil : $0 } ?? ["720p", "1080p"]
        let ratios = info?.supportedAspectRatios.flatMap { $0.isEmpty ? nil : $0 } ?? ["16:9", "9:16", "1:1"]
        return VStack(alignment: .leading, spacing: 10) {
            ChipPicker(title: "Length", options: durations.map { "\($0)s" },
                       selection: Binding(get: { "\(params.duration ?? durations.first ?? 6)s" },
                                          set: { params.duration = Int($0.dropLast()) }))
            ChipPicker(title: "Size", options: resolutions, selection: Binding(get: { params.resolution ?? resolutions.first! }, set: { params.resolution = $0 }))
            ChipPicker(title: "Shape", options: ratios, selection: Binding(get: { params.aspectRatio ?? ratios.first! }, set: { params.aspectRatio = $0 }))
            if info?.generateAudio == true {
                Toggle(isOn: Binding(get: { params.generateAudio ?? true }, set: { params.generateAudio = $0 })) {
                    Text("With audio").font(.subheadline)
                }
            }
        }
    }

    private func normalizeVideo() {
        guard let info = catalog.videoModel(params.model) else { return }
        if let d = info.supportedDurations, !d.isEmpty, let cur = params.duration, !d.contains(cur) {
            params.duration = d.min(by: { abs($0 - cur) < abs($1 - cur) })
        }
        if let r = info.supportedResolutions, !r.isEmpty, !(r.contains(params.resolution ?? "")) {
            params.resolution = r.contains("720p") ? "720p" : r.first
        }
        if let a = info.supportedAspectRatios, !a.isEmpty, !(a.contains(params.aspectRatio ?? "")) {
            params.aspectRatio = a.first
        }
        params.generateAudio = info.generateAudio == true ? (params.generateAudio ?? true) : nil
    }

    private func updateEstimate() async {
        if isVideo {
            estimate = catalog.videoModel(params.model)?.estimatedCost(seconds: params.duration ?? 6, resolution: params.resolution,
                                                                       audio: params.generateAudio ?? false)
        } else {
            estimate = nil
            let price = await catalog.imagePrice(params.model)
            guard !Task.isCancelled else { return }
            if let per = price {
                // Only a token-billed price moves with quality; a per-image price is what it is.
                let q = catalog.imagePriceQuality(params.model).map { ImageQuality.costFactor(params.quality, base: $0) } ?? (factor: 1, atLeast: false)
                estimate = per * q.factor * Double(params.count ?? 1)
                estimateIsFloor = q.atLeast
            }
        }
    }
}

/// One choice from a row of chips, with what it sets on the left. A row too long for the card
/// scrolls, fades at the edge that has more, and starts scrolled to the chosen chip.
struct ChipPicker: View {
    var title: String? = nil
    let options: [String]
    @Binding var selection: String
    var label: (String) -> String = { $0 }

    var body: some View {
        HStack(spacing: 8) {
            if let title {
                // Same type as the card's "1 image" and toggle rows below.
                Text(title)
                    .font(.subheadline)
                    .frame(width: 60, alignment: .leading)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(options, id: \.self) { option in
                            Button {
                                withAnimation(Motion.snappy) { selection = option }
                                Haptics.selection()
                            } label: {
                                Text(label(option))
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(selection == option ? Theme.onAccent : Theme.textSecondary)
                                    .background {
                                        Capsule().fill(selection == option ? Theme.accent : Theme.fill)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection == option ? .isSelected : [])
                            .id(option)
                        }
                    }
                }
                .horizontalScrollFade()
                .task(id: options) {
                    // A beat after it shows: the chat lays the card out more than once as it scrolls
                    // to the bottom, and a scroll made during that is lost.
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(selection, anchor: .center)
                }
                .onChange(of: selection) { _, new in withAnimation(Motion.snappy) { proxy.scrollTo(new, anchor: .center) } }
            }
        }
    }
}

// MARK: - Device and web tools

/// A device or web tool's result: a heading with an optional big figure, up to six rows, and a
/// button that opens Maps, Safari or another app when tapped.
struct InfoToolCard: View {
    let card: ToolCard
    @Environment(\.openURL) private var openURL
    @State private var showAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: card.symbol)
                    .font(.body)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 38, height: 38)
                    .background(Theme.fill, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    if let subtitle = card.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if let value = card.value {
                    Text(value)
                        .font(.system(.title, design: .rounded).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
            if !card.rows.isEmpty {
                let rows = showAll ? card.rows : Array(card.rows.prefix(6))
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        if i > 0 { Divider().overlay(Theme.hairline) }
                        rowView(row)
                    }
                }
                if card.rows.count > 6 {
                    Button(showAll ? "Show less" : "Show all \(card.rows.count)") {
                        withAnimation(Motion.snappy) { showAll.toggle() }
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .buttonStyle(.plain)
                }
            }
            if let title = card.buttonTitle, let link = card.buttonURL, let url = URL(string: link) {
                Button {
                    openURL(url)
                    Haptics.tap()
                } label: {
                    Label(title, systemImage: "arrow.up.forward")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                }
                .buttonStyle(.haloGlass)
            }
        }
        .padding(14)
        .frame(maxWidth: 420, alignment: .leading)
        .glassCard(cornerRadius: 22)
    }

    @ViewBuilder
    private func rowView(_ row: ToolCard.Row) -> some View {
        let content = HStack(spacing: 10) {
            if let symbol = row.symbol {
                Image(systemName: symbol)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let detail = row.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let trailing = row.trailing {
                Text(trailing)
                    .font(.readout(.caption))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        if let link = row.url, let url = URL(string: link) {
            Button { openURL(url) } label: { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }
}

/// Adding an event or reminder: the details the model filled in, editable, and Add or Skip.
struct EventApprovalCard: View {
    let message: Message
    let conversation: Conversation
    let isReminder: Bool
    @Environment(ChatEngine.self) private var engine
    @State private var params: ApprovalParams
    @State private var lists: [String] = []

    init(message: Message, conversation: Conversation, isReminder: Bool, initial: ApprovalParams) {
        self.message = message
        self.conversation = conversation
        self.isReminder = isReminder
        _params = State(initialValue: initial)
    }

    private var title: Binding<String> {
        Binding(get: { params.title ?? params.prompt }, set: { params.title = $0; params.prompt = $0 })
    }
    private var start: Binding<Date> {
        Binding(get: { params.start ?? .now }, set: { new in
            // Moving the start keeps the event's length.
            if let old = params.start, let end = params.end { params.end = end.addingTimeInterval(new.timeIntervalSince(old)) }
            params.start = new
        })
    }
    private var end: Binding<Date> {
        Binding(get: { params.end ?? (params.start ?? .now).addingTimeInterval(3600) }, set: { params.end = $0 })
    }
    private var notes: Binding<String> { Binding(get: { params.notes ?? "" }, set: { params.notes = $0.isEmpty ? nil : $0 }) }
    private var place: Binding<String> { Binding(get: { params.location ?? "" }, set: { params.location = $0.isEmpty ? nil : $0 }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: isReminder ? "checklist" : "calendar.badge.plus")
                    .foregroundStyle(Theme.textSecondary)
                Text(isReminder ? "Add reminder" : "Add to Calendar").font(.headline)
                Spacer()
            }
            TextField("Title", text: title)
                .font(.body.weight(.medium))
                .padding(12)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(spacing: 0) {
                if isReminder {
                    Toggle("Due", isOn: Binding(get: { params.start != nil }, set: { params.start = $0 ? (params.start ?? Self.nextHour) : nil }))
                        .padding(.vertical, 6)
                    if params.start != nil {
                        DateRow(title: "Time", selection: start).padding(.vertical, 4)
                    }
                } else {
                    Toggle("All day", isOn: Binding(get: { params.allDay == true }, set: { params.allDay = $0 }))
                        .padding(.vertical, 6)
                    DateRow(title: "Starts", selection: start, components: params.allDay == true ? [.date] : [.date, .hourAndMinute])
                        .padding(.vertical, 4)
                    DateRow(title: "Ends", selection: end, from: params.start ?? .now, components: params.allDay == true ? [.date] : [.date, .hourAndMinute])
                        .padding(.vertical, 4)
                }
                if !lists.isEmpty {
                    Picker(isReminder ? "List" : "Calendar", selection: Binding(get: { params.listName ?? "" }, set: { params.listName = $0.isEmpty ? nil : $0 })) {
                        Text("Default").tag("")
                        ForEach(lists, id: \.self) { Text($0).tag($0) }
                    }
                    .padding(.vertical, 2)
                } else if let name = params.listName {
                    LabeledContent(isReminder ? "List" : "Calendar", value: name).padding(.vertical, 6)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if !isReminder {
                TextField("Location", text: place)
                    .font(.subheadline)
                    .padding(12)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            TextField("Notes", text: notes, axis: .vertical)
                .lineLimit(1...4)
                .font(.subheadline)
                .padding(12)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(spacing: 12) {
                Spacer()
                Button("Skip") {
                    engine.resolveApproval(message, approve: false, params: params, in: conversation)
                }
                .buttonStyle(.haloGlass)
                Button {
                    engine.resolveApproval(message, approve: true, params: params, in: conversation)
                } label: {
                    Text("Add")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 22)
                        .frame(height: 38)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled((params.title ?? params.prompt).trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .glassCard(cornerRadius: 24)
        .onAppear { lists = DeviceTools.writableLists(isReminder ? .reminder : .event) }
    }

    private static var nextHour: Date { Calendar.current.dateInterval(of: .hour, for: .now)?.end ?? .now }
}

// MARK: - Results

struct MediaToolResult: View {
    let message: Message
    let state: ToolState
    @Environment(ChatEngine.self) private var engine

    var body: some View {
        let media = message.media
        VStack(alignment: .leading, spacing: 10) {
            if state.status == .running {
                GeneratingCard(isVideo: state.name == ToolName.generateVideo.rawValue,
                               note: state.progressNote, prompt: state.approval?.prompt, aspect: state.approval?.aspectRatio,
                               preview: engine.imagePreviews[message.id])
                    .transition(.blurReplace)
            } else if media.isEmpty {
                ToolStatusChip(state: state, icon: "photo", title: state.status == .declined ? "Skipped" : "Image")
            } else if media.first?.kind == .video, let item = media.first {
                VideoCard(item: item)
            } else {
                // The finished image comes into focus out of the developing one.
                ImageGrid(items: media)
                    .transition(.blurReplace)
            }
            if !media.isEmpty, let summary = state.summary {
                let kind: MediaKind = state.name == ToolName.generateVideo.rawValue ? .video : .image
                Text("\(AppModel.shared.catalog.mediaName(kind, state.approval?.model ?? "")) · \(summary)")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
            }
        }
        .animation(.smooth(duration: 0.9), value: state.status == .running)
    }
}

struct GeneratingCard: View {
    let isVideo: Bool
    let note: String?
    let prompt: String?
    let aspect: String?
    /// A streamed image's latest partial render.
    var preview: PlatformImage?

    var body: some View {
        let ratio: CGFloat = {
            guard let aspect, let parts = Optional(aspect.split(separator: ":")), parts.count == 2,
                  let w = Double(parts[0]), let h = Double(parts[1]), h > 0 else { return 1 }
            return CGFloat(w / h)
        }()
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.fill)
            if let preview {
                DevelopingImage(image: preview)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(alignment: .bottomLeading) {
                        HStack(spacing: 8) {
                            Spinner(size: 13)
                            Text("Drawing").font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassCapsule(interactive: false)
                        .padding(10)
                    }
                    .transition(.opacity)
            } else {
                placeholder
            }
        }
        .animation(Motion.gentle, value: preview)
        .aspectRatio(max(0.6, min(ratio, 2)), contentMode: .fit)
        .frame(maxWidth: 360)
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Theme.hairline))
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Spinner(size: 20)
            ShimmerText(text: isVideo ? (note ?? "Generating video") : "Generating image", font: .subheadline.weight(.medium))
            if let prompt {
                Text(prompt)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
        }
    }
}

/// A streamed image's partial renders, shown as a picture still developing: heavily blurred at first,
/// sharpening a little with each render, with light sweeping across, so it never passes for the
/// finished image. The finished one replaces it with a blur-out reveal.
struct DevelopingImage: View {
    let image: PlatformImage
    /// Partial renders seen so far, past the first.
    @State private var step = 0
    @State private var sweep: CGFloat = -1
    @State private var breathe = false

    private var blur: CGFloat { [28, 18, 11, 7][min(step, 3)] }

    var body: some View {
        // Sized by the card, not the image: a filled image is larger than its frame, which would push
        // the blur and the "Drawing" pill past the card's edges.
        Color.clear
            .overlay {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            }
            .clipped()
            .blur(radius: blur, opaque: true)
        .saturation(1.3)
        .brightness(breathe ? 0.05 : -0.03)
        .overlay {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, .white.opacity(0.28), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.55, height: geo.size.height * 1.6)
                    .rotationEffect(.degrees(18))
                    .offset(x: sweep * geo.size.width * 1.4, y: -geo.size.height * 0.3)
                    .blendMode(.plusLighter)
            }
            .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 1.4), value: step)
        .animation(.easeInOut(duration: 0.9), value: ObjectIdentifier(image))
        .onChange(of: ObjectIdentifier(image)) { _, _ in step += 1 }
        .onAppear {
            withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) { sweep = 1 }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { breathe = true }
        }
    }
}

struct ImageGrid: View {
    let items: [MediaItem]
    @Environment(AppModel.self) private var app

    var body: some View {
        let columns = items.count == 1 ? [GridItem(.flexible())] : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(items) { item in
                if let img = MediaStore.image(for: item) {
                    Image(platformImage: img)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline))
                        .onTapGesture { app.viewingImage = item }
                        .accessibilityLabel(item.prompt ?? "Generated image")
                        .accessibilityAddTraits(.isButton)
                        .contextMenu {
                            Button { Task { app.showToast(await ImageSaver.save(img, item: item)) } } label: {
                                Label(ImageSaver.actionTitle, systemImage: "square.and.arrow.down")
                            }
                            Button { Clipboard.copy(img); Haptics.success() } label: { Label("Copy", systemImage: "doc.on.doc") }
                            Button { app.requestComposer(prefill: "Edit \(item.refID): ") } label: { Label("Edit this image", systemImage: "wand.and.stars") }
                            ShareLink(item: Image(platformImage: img), preview: SharePreview(item.prompt ?? "Image", image: Image(platformImage: img)))
                        } preview: {
                            Image(platformImage: img).resizable().scaledToFit()
                        }
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
        }
        .frame(maxWidth: items.count == 1 ? 380 : .infinity, alignment: .leading)
    }
}

struct VideoCard: View {
    let item: MediaItem
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline))
            .onAppear { if player == nil { player = AVPlayer(url: MediaStore.url(for: item)) } }
            .onDisappear { player?.pause() }
            .contextMenu {
                ShareLink(item: MediaStore.url(for: item)) { Label("Share video", systemImage: "square.and.arrow.up") }
            }
    }
}

/// Inline audio player with a glass capsule: the clip's real waveform, which you tap or drag to seek.
struct AudioPlayerView: View {
    let item: MediaItem
    @State private var controller = AudioController()
    @State private var levels: [Float]?
    /// Where the finger is while scrubbing (0…1); nil otherwise.
    @State private var scrub: Double?

    private var url: URL { MediaStore.url(for: item) }

    var body: some View {
        HStack(spacing: 14) {
            Button {
                controller.toggle(url: url)
                Haptics.tap()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 46, height: 46)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.onAccent)
            .background(Circle().fill(Theme.accent))

            VStack(alignment: .leading, spacing: 6) {
                WaveformScrubber(levels: levels, progress: scrub ?? controller.progress) { fraction, done in
                    if scrub == nil { Haptics.selection() }
                    scrub = done ? nil : fraction
                    controller.seek(to: fraction, url: url)
                }
                .frame(height: 28)
                HStack {
                    Text(item.prompt.map { String($0.prefix(60)) } ?? "Audio")
                        .lineLimit(1)
                    Spacer()
                    Text(controller.timeLabel(at: scrub)).monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            }
            ShareLink(item: url) {
                Image(systemName: "square.and.arrow.up").foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(12)
        .glassCard(cornerRadius: 26)
        .frame(maxWidth: 420)
        .onAppear { controller.prepare(url: url) }
        .onDisappear { controller.stop() }
        .task(id: item.id) { levels = await Waveform.levels(for: url) }
    }
}

/// Bars drawn from the clip's loudness, filled up to `progress`. A tap jumps there; a sideways drag
/// scrubs (`done` is true when the finger lifts). Vertical drags are left to the chat's scrolling.
struct WaveformScrubber: View {
    let levels: [Float]?
    let progress: Double
    let seek: (_ fraction: Double, _ done: Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            Canvas { ctx, size in
                let bars = levels ?? Array(repeating: 0, count: Waveform.barCount)
                guard !bars.isEmpty else { return }
                let slot = size.width / CGFloat(bars.count)
                let barWidth = max(1.5, slot * 0.6)
                for (i, level) in bars.enumerated() {
                    // Silence still shows as a dot, so the track reads as one line.
                    let height = max(barWidth, CGFloat(level) * size.height)
                    let rect = CGRect(x: CGFloat(i) * slot + (slot - barWidth) / 2, y: (size.height - height) / 2,
                                      width: barWidth, height: height)
                    let played = (Double(i) + 0.5) / Double(bars.count) <= progress
                    ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2),
                             with: .color(played ? Theme.textPrimary : Color.white.opacity(0.22)))
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { seek(Self.fraction($0.location.x, width), true) })
            .gesture(HorizontalPan { x, done in seek(Self.fraction(x, width), done) })
            .onDisappear { SidebarSwipe.isHeld = false }
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int((progress * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            seek(min(1, max(0, progress + (direction == .increment ? 0.1 : -0.1))), true)
        }
    }

    private static func fraction(_ x: CGFloat, _ width: CGFloat) -> Double {
        width > 0 ? Double(min(max(x / width, 0), 1)) : 0
    }
}

/// A pan that only begins when the finger moves more sideways than up or down, and holds the sidebar
/// swipe off while it's down.
#if os(iOS)
struct HorizontalPan: UIGestureRecognizerRepresentable {
    let onChange: (_ x: CGFloat, _ done: Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let x = context.converter.localLocation.x
        switch recognizer.state {
        case .began, .changed:
            onChange(x, false)
        case .ended, .cancelled, .failed:
            SidebarSwipe.isHeld = false
            onChange(x, true)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            guard abs(v.x) > abs(v.y) else { return false }
            // Hold the sidebar off from here: SwiftUI hands over `.began` a frame or two later,
            // after the sidebar's drag has already looked.
            SidebarSwipe.isHeld = true
            return true
        }
    }
}
#else
/// A mouse drag is never a scroll, so a plain drag gesture does.
struct HorizontalPan: Gesture {
    let onChange: (_ x: CGFloat, _ done: Bool) -> Void

    var body: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                SidebarSwipe.isHeld = true
                onChange(value.location.x, false)
            }
            .onEnded { value in
                SidebarSwipe.isHeld = false
                onChange(value.location.x, true)
            }
    }
}
#endif

/// Loudness of an audio file in `barCount` buckets (0…1), read once per file and kept in memory.
enum Waveform {
    static let barCount = 48
    nonisolated(unsafe) private static let cache = NSCache<NSURL, NSArray>()

    static func levels(for url: URL) async -> [Float] {
        if let hit = cache.object(forKey: url as NSURL) as? [Float] { return hit }
        let levels = await Task.detached(priority: .utility) { compute(url, count: barCount) }.value
        cache.setObject(levels as NSArray, forKey: url as NSURL)
        return levels
    }

    nonisolated static func compute(_ url: URL, count: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let samples = buffer.floatChannelData?[0] else { return [] }
        return levels(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)), count: count)
    }

    /// RMS per bucket, scaled to the loudest and lifted (power 0.6) so quiet syllables still show.
    nonisolated static func levels(_ samples: UnsafeBufferPointer<Float>, count: Int) -> [Float] {
        guard !samples.isEmpty, count > 0 else { return [] }
        let per = max(1, samples.count / count)
        let rms: [Float] = (0..<count).map { i in
            let start = min(i * per, samples.count), end = min(start + per, samples.count)
            guard start < end else { return 0 }
            var sum: Float = 0
            for j in start..<end { sum += samples[j] * samples[j] }
            return (sum / Float(end - start)).squareRoot()
        }
        guard let peak = rms.max(), peak > 0 else { return rms }
        return rms.map { pow($0 / peak, 0.6) }
    }
}

@Observable
final class AudioController: NSObject, AVAudioPlayerDelegate {
    var isPlaying = false
    var progress: Double = 0
    var duration: TimeInterval = 0
    var current: TimeInterval = 0
    /// Called when a clip plays to its end.
    var onFinish: (() -> Void)?
    private var player: AVAudioPlayer?
    private var timer: Timer?

    deinit {
        timer?.invalidate()
    }

    /// The total length until playback starts, then where it is; `scrub` (0…1) shows the finger's spot.
    func timeLabel(at scrub: Double? = nil) -> String {
        let t = scrub.map { $0 * duration } ?? (isPlaying || current > 0 ? current : duration)
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    func seek(to fraction: Double, url: URL) {
        prepare(url: url)
        guard let player, player.duration > 0 else { return }
        player.currentTime = fraction * player.duration
        current = player.currentTime
        progress = fraction
    }

    func prepare(url: URL) {
        guard player == nil, let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.delegate = self
        p.prepareToPlay()
        player = p
        duration = p.duration
    }

    @discardableResult
    func toggle(url: URL) -> Bool {
        prepare(url: url)
        guard let player else { return false }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            timer?.invalidate()
            timer = nil
            return false
        } else {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            guard player.play() else {
                isPlaying = false
                return false
            }
            isPlaying = true
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self, let p = self.player else { return }
                self.current = p.currentTime
                self.progress = p.duration > 0 ? p.currentTime / p.duration : 0
            }
            return true
        }
    }

    /// Plays `url` from the start, replacing whatever was loaded.
    @discardableResult
    func play(url: URL) -> Bool {
        stop()
        player = nil
        return toggle(url: url)
    }

    func stop() {
        player?.stop()
        timer?.invalidate()
        timer = nil
        isPlaying = false
        progress = 0
        current = 0
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        isPlaying = false
        progress = 0
        current = 0
        timer?.invalidate()
        onFinish?()
    }
}

// MARK: - Code

struct CodeRunCard: View {
    let state: ToolState
    let media: [MediaItem]
    @State private var showCode = false

    var body: some View {
        let args = JSONValue.parse(state.arguments) ?? .object([:])
        let language = args["language"]?.stringValue ?? "python"
        let code = args["code"]?.stringValue ?? ""
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Motion.smooth) { showCode.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if state.status == .running { Spinner(size: 13) } else {
                        Image(systemName: state.status == .failed ? "exclamationmark.circle" : "terminal")
                            .foregroundStyle(state.status == .failed ? Theme.negative : Theme.textSecondary)
                    }
                    Text(CodeRunner.displayName(language)).font(.footnote.weight(.semibold))
                    Text(state.summary ?? "Running…").font(.footnote).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(showCode ? 90 : 0))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .buttonStyle(.plain)
            if showCode {
                CodeBlockView(language: language, code: code)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let output = state.output, !output.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(output)
                        .font(.caption.monospaced())
                        .foregroundStyle(state.status == .failed ? Theme.negative : Theme.textSecondary)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .frame(maxHeight: 220)
                .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            if !media.isEmpty { ImageGrid(items: media) }
        }
        .padding(14)
        .glassCard(cornerRadius: 22)
    }
}

/// A `shell` call: the command line and what it printed, like a terminal. Open while its reply is
/// still going, then folded to one row so a chat with many requests stays short.
struct ShellCard: View {
    let state: ToolState
    /// The reply this call belongs to is still running.
    let isLive: Bool
    /// The user's own choice, which wins over following the reply.
    @State private var userOpen: Bool?
    @State private var showAll = false

    private var open: Bool { userOpen ?? isLive }

    var body: some View {
        let command = JSONValue.parse(state.arguments)?["command"]?.stringValue ?? ""
        let output = (state.output ?? "").trimmingCharacters(in: .newlines)
        let long = output.count > 600 || output.filter { $0 == "\n" }.count > 10
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Motion.smooth) { userOpen = !open }
            } label: {
                HStack(spacing: 8) {
                    if state.status == .running { Spinner(size: 13) } else {
                        Image(systemName: state.status == .failed ? "exclamationmark.circle" : state.status == .declined ? "xmark.circle" : "terminal")
                            .foregroundStyle(state.status == .failed ? Theme.negative : Theme.textSecondary)
                    }
                    Text(state.name == ToolName.runCommand.rawValue ? "Command" : "Shell").font(.footnote.weight(.semibold))
                    if !open {
                        Text(Self.preview(command))
                            .font(.caption.monospaced())
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            // The end of the path is the part that tells calls apart.
                            .truncationMode(.head)
                    }
                    Spacer(minLength: 4)
                    Text(state.status == .awaitingApproval ? "Waiting for approval" : state.summary ?? "Running…")
                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(Theme.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // While it waits, the command is in the approval popup; no need to show it twice.
            if open && state.status != .awaitingApproval {
                VStack(alignment: .leading, spacing: 8) {
                    Text("$ " + command)
                        .foregroundStyle(Theme.textPrimary)
                    if !output.isEmpty {
                        Text(output)
                            .foregroundStyle(state.status == .failed ? Theme.negative : Theme.textSecondary)
                            .lineLimit(showAll ? nil : 10)
                    }
                    if long {
                        Button(showAll ? "Show less" : "Show all") {
                            withAnimation(Motion.smooth) { showAll.toggle() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .buttonStyle(.plain)
                    }
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, open ? 14 : 11)
        .glassCard(cornerRadius: 22)
        .animation(Motion.smooth, value: isLive)
    }

    /// What the row shows folded: the URL called (host and path), else the command itself.
    static func preview(_ command: String) -> String {
        let words = command.split(whereSeparator: { $0.isWhitespace }).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
        if let raw = words.first(where: { $0.contains("://") || ($0.contains(".") && $0.contains("/") && !$0.hasPrefix("-") && !$0.hasPrefix(".")) }),
           let url = URL(string: raw.contains("://") ? raw : "https://" + raw), let host = url.host() {
            return host + url.path()
        }
        return command
    }
}

/// Asks before a shell command runs, Claude Code style: the command, then Deny / Allow in chat / Allow.
/// Sits above the composer while any command in the chat is waiting.
struct ShellApprovalPopup: View {
    let conversation: Conversation
    @Environment(ChatEngine.self) private var engine
    @Environment(AppModel.self) private var app

    private var pending: [Message] {
        conversation.orderedMessages.filter {
            ($0.toolState?.name == ToolName.shell.rawValue || $0.toolState?.name == ToolName.runCommand.rawValue)
                && $0.toolState?.status == .awaitingApproval
        }
    }

    var body: some View {
        let waiting = pending
        Group {
            if let message = waiting.first, let params = message.toolState?.approval {
                card(message, command: params.prompt, params: params, more: waiting.count - 1)
                    .id(message.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.snappy, value: waiting.map(\.id))
    }

    private func card(_ message: Message, command: String, params: ApprovalParams, more: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .foregroundStyle(Theme.textSecondary)
                Text("Run this command?").font(.subheadline.weight(.semibold))
                Spacer()
                if more > 0 {
                    Text("+\(more) more").font(.caption).foregroundStyle(Theme.textTertiary)
                }
            }
            ScrollView {
                Text("$ " + command)
                    .font(.caption.monospaced())
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 150)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(spacing: 8) {
                Button("Deny") {
                    engine.resolveApproval(message, approve: false, params: params, in: conversation)
                }
                .buttonStyle(.haloGlass)
                Spacer(minLength: 0)
                // "Allow in chat" only fits the pretend shell: a real command with the user's
                // permissions needs its own OK every time.
                if message.toolState?.name != ToolName.runCommand.rawValue {
                    Button("Allow in chat") {
                        conversation.allowsShellNetwork = true
                        engine.resolveApproval(message, approve: true, params: params, in: conversation)
                        // The rest of this turn's commands too: the chat no longer asks.
                        // Real shell commands keep waiting; only pretend-shell ones are trusted.
                        for other in pending where other.toolState?.name == ToolName.shell.rawValue {
                            engine.resolveApproval(other, approve: true, params: other.toolState?.approval ?? params, in: conversation)
                        }
                        app.showToast("Commands in this chat will run without asking.")
                    }
                    .buttonStyle(.haloGlass)
                }
                Button {
                    engine.resolveApproval(message, approve: true, params: params, in: conversation)
                } label: {
                    Text("Allow")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 20)
                        .frame(height: 38)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .glassCard(cornerRadius: 24)
        .padding(.horizontal, 12)
    }
}

// MARK: - Artifacts

struct ArtifactCard: View {
    let artifactID: UUID
    let version: Int?
    let isUpdate: Bool
    @Environment(ChatEngine.self) private var engine
    @Environment(AppModel.self) private var app

    var body: some View {
        if let artifact = engine.artifact(id: artifactID) {
            Button {
                Haptics.tap()
                app.fullScreenArtifact = .artifact(artifactID, version)
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.fillStrong)
                        Image(systemName: artifact.kind.icon).font(.body).foregroundStyle(Theme.textPrimary)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(artifact.title).font(.display(.headline, weight: .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        Text("\(artifact.kind.label) · \(isUpdate ? "Updated to " : "")v\(version ?? artifact.latest?.number ?? 1)")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .padding(12)
                .glassCard(cornerRadius: 22, interactive: true)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Live preview of a tool call while its arguments stream in (e.g. a document being written).
struct ToolDraftCard: View {
    let name: String
    let arguments: String

    var body: some View {
        let fields = PartialJSON.stringFields(arguments)
        switch ToolName(rawValue: name) {
        case .createArtifact, .updateArtifact:
            let content = fields["content"] ?? ""
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Spinner(size: 14)
                    Text(fields["title"] ?? (name == ToolName.updateArtifact.rawValue ? "Editing document" : "Writing document"))
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text("\(content.count) chars").font(.caption2.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                }
                if !content.isEmpty {
                    Text(String(content.suffix(600)))
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(8)
                        .frame(maxWidth: .infinity, alignment: .bottomLeading)
                        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: .bottom))
                }
            }
            .padding(14)
            .glassCard(cornerRadius: 22)
        case .runCode:
            let code = fields["code"] ?? ""
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Spinner(size: 13)
                    Text("Writing \(fields["language"].map(CodeRunner.displayName) ?? "code")").font(.footnote.weight(.medium)).foregroundStyle(Theme.textSecondary)
                }
                if !code.isEmpty {
                    CodeBlockView(language: fields["language"] ?? "python", code: code, isStreaming: true)
                }
            }
        case .shell:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Spinner(size: 13)
                Text("$ " + (fields["command"] ?? ""))
                    .font(.caption.monospaced())
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(3)
            }
        default:
            ShimmerText(text: LivePhaseIndicator.label(for: name), font: .footnote.weight(.medium))
        }
    }
}

/// A titled date picker spread across its row: what iOS does on its own, while a Mac picker keeps
/// its title beside the field.
private struct DateRow: View {
    let title: String
    @Binding var selection: Date
    var from: Date?
    var components: DatePickerComponents = [.date, .hourAndMinute]

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            if let from {
                DatePicker(title, selection: $selection, in: from..., displayedComponents: components).labelsHidden()
            } else {
                DatePicker(title, selection: $selection, displayedComponents: components).labelsHidden()
            }
        }
    }
}
