import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct Composer: View {
    let conversation: Conversation?

    @Environment(AppModel.self) private var app
    @Environment(ChatEngine.self) private var engine
    @Environment(ModelCatalog.self) private var catalog
    @Environment(\.scenePhase) private var scenePhase
    @State private var text = ""
    @State private var attachments: [MediaItem] = []
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var dictation = DictationService()
    @State private var dictationBase = ""
    @State private var focused = false
    @Namespace private var glass

    private var isBusy: Bool { conversation.map { engine.isBusy($0) } ?? false }
    private var modelID: String { conversation?.modelID ?? app.draft.modelID }
    private var model: ORModel? { catalog.model(modelID) }
    private var searchMode: SearchMode { conversation?.searchMode ?? app.draft.searchMode }
    private var searchDepth: SearchDepth { conversation?.searchDepth ?? app.draft.searchDepth }
    // A chat's own nil means "Default"; don't fall through to the draft's choice.
    private var effort: String? { conversation.map(\.reasoningEffort) ?? app.draft.reasoningEffort }
    private var persona: Persona? { app.persona(id: conversation.map(\.personaID) ?? app.draft.personaID) }
    private var personaName: String { persona?.name ?? "Halo" }
    /// What "Default" sends: the persona's level, else whatever the model does on its own.
    private var defaultEffort: String? {
        model?.resolvedEffort(persona?.reasoningEffort) ?? model?.reasoning?.defaultEffort
    }
    /// Attachments the chosen model can't take in; they're sent as a note so it can say so.
    private var unreadableNote: String? {
        guard let model else { return nil }
        let name = catalog.displayName(model.id)
        if attachments.contains(where: { $0.kind == .image }) && !model.supportsVision {
            return "\(name) can't see images. Pick another model for it to read them."
        }
        if attachments.contains(where: { $0.kind == .audio }) && !model.supportsAudioInput {
            return "\(name) can't listen to audio. Pick another model for it to hear it."
        }
        return nil
    }

    private var canSend: Bool {
        !isBusy && photoItems.isEmpty && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    var body: some View {
        VStack(spacing: 8) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { item in
                            AttachmentThumb(item: item, size: 60)
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        withAnimation(Motion.snappy) { attachments.removeAll { $0.id == item.id } }
                                        MediaStore.delete(item)
                                        Haptics.tap()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.body)
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.6))
                                    }
                                    .accessibilityLabel("Remove \(item.originalName ?? item.kind.rawValue)")
                                    .offset(x: 6, y: -6)
                                }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let error = dictation.errorMessage {
                Text(error).font(.caption).foregroundStyle(Theme.negative).padding(.horizontal, 20)
            }
            if let note = unreadableNote {
                Label(note, systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 20)
                    .transition(.opacity)
            }

            GlassEffectContainer(spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    ComposerTextView(text: $text, isFocused: $focused,
                                     onSubmit: { if canSend { send() } },
                                     onDropFiles: { importFiles($0) }) { pasteImages($0) }
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty {
                                Text(dictation.isRecording ? "Listening…" : "Message \(personaName)")
                                    .font(.body)
                                    .foregroundStyle(Color.placeholderText)
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.top, 4)

                    HStack(spacing: 8) {
                        attachMenu
                            .disabled(!photoItems.isEmpty)
                        if ToolCapability.effective(persona?.capabilities, disabled: app.settings.disabledTools).contains(.search) {
                            SearchMenu(selection: searchMode, depth: searchDepth,
                                       price: { app.settings.searchConfig(depth: $0, personaEngine: persona?.searchEngine)
                                           .estimatedCostPerSearch(model: model) },
                                       onSelect: { setSearch($0) }, onDepth: { setSearchDepth($0) })
                        }
                        if let model, model.supportsReasoning, !model.reasoningEfforts.isEmpty {
                            EffortMenu(efforts: model.reasoningEfforts, defaultEffort: defaultEffort,
                                       selection: model.resolvedEffort(effort), scores: catalog.effortScores(for: model)) { setEffort($0) }
                        }
                        #if os(macOS)
                        CompareMenu(modelID: modelID)
                        #endif
                        Spacer(minLength: 0)
                        micButton
                        sendButton
                    }
                }
                .padding(12)
                // Not interactive: an interactive container competes with the menus inside it for taps.
                .glassEffect(.regular, in: .rect(cornerRadius: ComposerMetrics.radius, style: .continuous))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        .animation(Motion.snappy, value: attachments.count)
        .animation(Motion.snappy, value: isBusy)
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 6, matching: .images)
        .task(id: photoItems) { await loadPhotos(photoItems) }
        .onDisappear { dictation.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { dictation.stop() }
        }
        .onChange(of: app.sidebarOpen) { _, open in
            if open { dictation.stop() }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.pdf, .plainText, .sourceCode, .json, .commaSeparatedText, .image, .audio, .data],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { importFiles(urls) }
        }
        #if os(macOS)
        // Files dropped anywhere on the composer, not just its text box.
        .dropDestination(for: URL.self) { urls, _ in
            importFiles(urls)
            return !urls.isEmpty
        }
        #endif
        #if os(iOS)
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let image, let data = ImageDownscaler.jpegData(from: image),
                   let item = try? MediaStore.save(data, kind: .image, mimeType: "image/jpeg", ext: "jpg", originalName: "Photo") {
                    withAnimation(Motion.snappy) { attachments.append(item) }
                    Haptics.tap()
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .onChange(of: dictation.transcript) { _, t in
            guard dictation.isRecording || !t.isEmpty else { return }
            text = dictationBase.isEmpty ? t : dictationBase + " " + t
        }
        .onAppear {
            if let draft = app.composerDraft(for: conversation?.id) {
                text = draft.text
                attachments = draft.attachments
            }
        }
        .onChange(of: app.composerDraftTick) { _, _ in
            if let draft = app.composerDraft(for: conversation?.id) {
                text = draft.text
                attachments = draft.attachments
            }
        }
        .onChange(of: text) { _, _ in saveDraft() }
        .onChange(of: attachments.map(\.id)) { _, _ in saveDraft() }
        .onChange(of: app.composerFocusTick) { _, _ in
            if let prefill = app.composerPrefill {
                dictation.stop()
                text = text.isEmpty ? prefill : text + "\n" + prefill
                app.composerPrefill = nil
            }
            focused = true
        }
    }

    // MARK: Pieces

    private var attachMenu: some View {
        Menu {
            Button { showPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
            #if os(iOS)
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
            }
            #endif
            Button { showFiles = true } label: { Label("Files & PDFs", systemImage: "doc") }
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .contentShape(.circle)
                .glassEffect(.regular, in: .circle)
        }
        .foregroundStyle(Theme.textPrimary)
        .accessibilityLabel("Attach photos or files")
    }

    private var micButton: some View {
        Button {
            if !dictation.isRecording { dictationBase = text.trimmingCharacters(in: .whitespaces) }
            Task { await dictation.toggle() }
        } label: {
            Image(systemName: dictation.isRecording ? "waveform" : "mic")
                .font(.body.weight(.semibold))
                .symbolEffect(.variableColor.iterative, isActive: dictation.isRecording)
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .foregroundStyle(dictation.isRecording ? Theme.onAccent : Theme.textPrimary)
                .background { if dictation.isRecording { Circle().fill(Theme.accent) } }
                .scaleEffect(1 + CGFloat(dictation.level) * 0.2)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.1), value: dictation.level)
        .accessibilityLabel(dictation.isRecording ? "Stop dictation" : "Dictate message")
    }

    private var sendButton: some View {
        Group {
            if isBusy {
                Button {
                    if let conversation { engine.stop(conversation) }
                } label: {
                    // While a reply runs, the button becomes the eclipse with its flare circling.
                    Image(systemName: "stop.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.corona)
                        .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                        .background(EclipseMark(size: ComposerMetrics.control - 6, orbiting: true))
                }
                .accessibilityLabel("Stop")
                .glassEffectID("send", in: glass)
                // The Mac's own "stop": ⌘. ends the reply, the thinking or the running tool at once.
                .keyboardShortcut(".", modifiers: .command)
            } else if !photoItems.isEmpty {
                ProgressView()
                    .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                    .accessibilityLabel("Loading photos")
            } else {
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                        .foregroundStyle(canSend ? Theme.onAccent : Theme.textTertiary)
                        .background(Circle().fill(canSend ? Theme.corona : Theme.fillStrong))
                        .shadow(color: Theme.corona.opacity(canSend ? 0.35 : 0), radius: 8)
                }
                .accessibilityLabel("Send message")
                .disabled(!canSend)
                .glassEffectID("send", in: glass)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .buttonStyle(.plain)
        .transition(.scale.combined(with: .opacity))
    }

    // MARK: Actions

    private func send() {
        guard canSend else { return }
        dictation.stop()
        let message = text
        let media = attachments
        text = ""
        attachments = []
        dictationBase = ""
        // Cleared here too: sending from the home screen swaps this composer out before onChange would run.
        app.saveComposerDraft(nil, for: conversation?.id)
        if let conversation {
            app.send(text: message, media: media, in: conversation)
        } else {
            app.sendFromDraft(text: message, media: media)
        }
    }

    private func saveDraft() {
        app.saveComposerDraft(ComposerDraft(text: text, attachments: attachments), for: conversation?.id)
    }

    private func setSearch(_ mode: SearchMode) {
        Haptics.selection()
        if let conversation { conversation.searchMode = mode } else { app.draft.searchMode = mode }
    }

    private func setSearchDepth(_ depth: SearchDepth) {
        Haptics.selection()
        if let conversation { conversation.searchDepth = depth } else { app.draft.searchDepth = depth }
    }

    private func setEffort(_ value: String?) {
        Haptics.selection()
        if let conversation { conversation.reasoningEffort = value } else { app.draft.reasoningEffort = value }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        var failed = 0
        for item in items {
            let data = try? await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled else { return }
            if let data, let image = PlatformImage(data: data), let jpeg = ImageDownscaler.jpegData(from: image),
               let saved = try? MediaStore.save(jpeg, kind: .image, mimeType: "image/jpeg", ext: "jpg", originalName: "Photo") {
                withAnimation(Motion.snappy) { attachments.append(saved) }
                Haptics.tap()
            } else {
                failed += 1
            }
        }
        photoItems = []
        if failed > 0 {
            Haptics.warning()
            app.showToast(failed == 1 ? "Couldn't load a photo" : "Couldn't load \(failed) photos")
        }
    }

    /// Images pasted into the text box become attachments, like ones picked from Photos.
    private func pasteImages(_ images: [PlatformImage]) {
        var added = 0
        for image in images.prefix(6) {
            if let jpeg = ImageDownscaler.jpegData(from: image),
               let saved = try? MediaStore.save(jpeg, kind: .image, mimeType: "image/jpeg", ext: "jpg", originalName: "Pasted image") {
                withAnimation(Motion.snappy) { attachments.append(saved) }
                added += 1
            }
        }
        if added > 0 { Haptics.tap() }
    }

    private func importFiles(_ urls: [URL]) {
        var skipped: [String] = []
        defer { reportSkipped(skipped) }
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { skipped.append(url.lastPathComponent); continue }
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            let name = url.lastPathComponent
            var item: MediaItem?
            if type.conforms(to: .pdf) {
                item = try? MediaStore.save(data, kind: .pdf, mimeType: "application/pdf", ext: "pdf", originalName: name)
            } else if type.conforms(to: .image), let image = PlatformImage(data: data), let jpeg = ImageDownscaler.jpegData(from: image) {
                item = try? MediaStore.save(jpeg, kind: .image, mimeType: "image/jpeg", ext: "jpg", originalName: name)
            } else if type.conforms(to: .audio) {
                let ext = url.pathExtension.lowercased()
                item = try? MediaStore.save(data, kind: .audio, mimeType: ext == "mp3" ? "audio/mpeg" : "audio/\(ext)", ext: ext, originalName: name)
            } else if String(data: data, encoding: .utf8) != nil {
                item = try? MediaStore.save(data, kind: .text, mimeType: "text/plain", ext: url.pathExtension.isEmpty ? "txt" : url.pathExtension, originalName: name)
            }
            if let item {
                withAnimation(Motion.snappy) { attachments.append(item) }
                Haptics.tap()
            } else {
                skipped.append(name)
            }
        }
    }

    /// Says which files didn't make it, rather than leaving them out without a word.
    private func reportSkipped(_ names: [String]) {
        guard let first = names.first else { return }
        Haptics.warning()
        app.showToast(names.count == 1 ? "Couldn't attach \(first)" : "Couldn't attach \(names.count) files")
    }
}

/// Web search: Auto (the model searches when it needs to), Always or Off, and how deep each search
/// digs. A popover with a segmented control for each, so both can be set in one visit.
#if os(macOS)
/// Picks models to answer beside the chat's own; their replies come back side by side.
struct CompareMenu: View {
    let modelID: String
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @Environment(ModelCatalog.self) private var catalog
    @State private var showBrowser = false

    /// The chat's model plus three others is as many columns as fit beside each other.
    private static let maxOthers = 3

    private var others: [String] { app.compareModelIDs.filter { $0 != modelID } }

    var body: some View {
        let isOn = !others.isEmpty
        Menu {
            Section("Also ask") {
                ForEach(settings.favoriteModelIDs.filter { $0 != modelID }, id: \.self) { id in
                    Button { toggle(id) } label: {
                        if others.contains(id) { Label(catalog.displayName(id), systemImage: "checkmark") } else { Text(catalog.displayName(id)) }
                    }
                    .disabled(!others.contains(id) && others.count >= Self.maxOthers)
                }
                ForEach(others.filter { !settings.favoriteModelIDs.contains($0) }, id: \.self) { id in
                    Button { toggle(id) } label: { Label(catalog.displayName(id), systemImage: "checkmark") }
                }
            }
            Button { showBrowser = true } label: { Label("Browse all models…", systemImage: "square.grid.2x2") }
                .disabled(others.count >= Self.maxOthers)
            if isOn {
                Divider()
                Button("Stop comparing") { app.compareModelIDs = [] }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.split.3x1")
                Text(isOn ? "Compare \(others.count + 1)" : "Compare")
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isOn ? Theme.onAccent : Theme.textTertiary)
            .padding(.horizontal, 12)
            .frame(height: ComposerMetrics.control)
            .background { if isOn { Capsule().fill(Theme.accent) } }
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .animation(Motion.snappy, value: others)
        .accessibilityLabel("Compare models")
        .sheet(isPresented: $showBrowser) {
            ModelBrowserView(onPick: { id in
                if id != modelID, !others.contains(id) { app.compareModelIDs.append(id) }
            }, selectedID: "", pickTitle: "Add")
            .sheetFrame()
        }
    }

    private func toggle(_ id: String) {
        if let i = app.compareModelIDs.firstIndex(of: id) {
            app.compareModelIDs.remove(at: i)
        } else if others.count < Self.maxOthers {
            app.compareModelIDs.append(id)
        }
    }
}
#endif

struct SearchMenu: View {
    let selection: SearchMode
    let depth: SearchDepth
    /// Roughly what one search costs at a depth, with the chat's engine and model.
    let price: (SearchDepth) -> Double?
    let onSelect: (SearchMode) -> Void
    let onDepth: (SearchDepth) -> Void
    @State private var open = false

    /// Short enough to sit beside the thinking chip on the narrowest phone.
    private var title: String {
        let shown = depth == .standard ? nil : depth.title
        switch selection {
        case .auto: return shown.map { "\($0) search" } ?? "Search"
        case .always: return shown.map { "Always · \($0.lowercased())" } ?? "Search: always"
        case .off: return "Search off"
        }
    }

    /// When the full title doesn't fit beside the other chips: just the choice that differs.
    private var shortTitle: String {
        switch selection {
        case .auto: return depth == .standard ? "Search" : depth.title
        case .always: return "Always"
        case .off: return "Off"
        }
    }

    var body: some View {
        let isOn = selection != .off
        Button { open = true } label: {
            // The row can't grow wider than the screen: a chip that no longer fits shortens its
            // title, then drops it, instead of pushing the whole chat wider.
            ViewThatFits(in: .horizontal) {
                chipLabel(title)
                chipLabel(shortTitle)
                chipLabel(nil)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isOn ? Theme.onAccent : Theme.textTertiary)
            .padding(.horizontal, 12)
            .frame(height: ComposerMetrics.control)
            .background { if isOn { Capsule().fill(Theme.accent) } }
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        // Ahead of the row's spacer, so the chips get the room before it does.
        .layoutPriority(1)
        .animation(Motion.snappy, value: selection)
        .animation(Motion.snappy, value: depth)
        .accessibilityLabel("Web search")
        .accessibilityValue(selection == .off ? selection.title : "\(selection.title), \(depth.title) depth")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                section(title: "Web search", trailing: nil,
                        selection: Binding(get: { selection }, set: { onSelect($0) }),
                        options: [SearchMode.auto, .always, .off], label: \.title, detail: selection.detail)
                    .padding(.top, 14)
                if selection != .off {
                    Divider().padding(.vertical, 10)
                    section(title: "Depth", trailing: price(depth).map { "\(SearchPrices.format($0)) a search" },
                            selection: Binding(get: { depth }, set: { onDepth($0) }),
                            options: SearchDepth.allCases, label: \.title, detail: depth.detail)
                }
            }
            .padding(.bottom, 14)
            .frame(width: 260)
            .animation(Motion.snappy, value: depth)
            .animation(Motion.snappy, value: selection)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func chipLabel(_ text: String?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: selection != .off ? "globe.americas.fill" : "globe")
            if let text {
                Text(text)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    /// A caption header, a segmented control and a line saying what the choice does.
    private func section<Value: Hashable & Identifiable>(title: String, trailing: String?, selection: Binding<Value>,
                                                        options: [Value], label: KeyPath<Value, String>,
                                                        detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                if let trailing {
                    Text(trailing)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.textTertiary)
            .padding(.horizontal, 2)
            Picker(title, selection: selection) {
                ForEach(options) { Text($0[keyPath: label]).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(detail)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .contentTransition(.opacity)
                .padding(.horizontal, 2)
        }
        .padding(.horizontal, 14)
    }
}

/// Thinking level. `selection == nil` is "Default": nothing is sent, so the persona's level or the
/// model's own default applies, and the chip shows which one that is. A popover of plain buttons
/// rather than a menu, so a single tap always picks.
struct EffortMenu: View {
    let efforts: [String]
    let defaultEffort: String?
    let selection: String?
    /// Artificial Analysis intelligence per level. A level without its own score shows none,
    /// rather than borrowing the model's best-effort number.
    var scores: [String: Double] = [:]
    let onSelect: (String?) -> Void
    @State private var open = false

    private var shown: String? { selection ?? defaultEffort }

    /// Least to most thinking, whatever order the API lists them in.
    private var ordered: [String] {
        let rank = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        return efforts.sorted { (rank.firstIndex(of: $0) ?? rank.count) < (rank.firstIndex(of: $1) ?? rank.count) }
    }

    var body: some View {
        Button { open = true } label: {
            // Like the search chip: the level's name goes before the row overflows the screen.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Image(systemName: shown == "none" ? "brain.slash" : "brain")
                    Text(shown.map(Self.label) ?? "Default")
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: shown == "none" ? "brain.slash" : "brain")
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(shown == "none" ? Theme.textTertiary : Theme.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: ComposerMetrics.control)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel("Thinking level")
        .accessibilityValue(shown.map(Self.label) ?? "Default")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Thinking")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
                row(nil, title: "Default", detail: defaultDetail)
                ForEach(ordered, id: \.self) { e in
                    row(e, title: Self.label(e), detail: scores[e].map { "IQ \(Self.score($0))" })
                }
            }
            .padding(.bottom, 8)
            .frame(width: 240)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func row(_ value: String?, title: String, detail: String?) -> some View {
        Button {
            onSelect(value)
            open = false
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.bold))
                    .opacity(selection == value ? 1 : 0)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.body)
                    if let detail { Text(detail).font(.caption).foregroundStyle(Theme.textSecondary) }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var defaultDetail: String {
        guard let defaultEffort else { return "The model decides" }
        let uses = "Uses \(Self.label(defaultEffort).lowercased())"
        return scores[defaultEffort].map { "\(uses) · IQ \(Self.score($0))" } ?? uses
    }

    /// One decimal, dropped when whole: 46.8, 56.
    static func score(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    static func label(_ effort: String) -> String {
        switch effort {
        case "none": return "Off"
        case "minimal": return "Minimal"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "Extra high"
        case "max": return "Max"
        default: return effort.capitalized
        }
    }
}

#if os(iOS)
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (PlatformImage?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.onImage(info[.originalImage] as? PlatformImage)
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onImage(nil)
            parent.dismiss()
        }
    }
}
#endif

/// The composer's buttons: finger-sized on iOS, pointer-sized on the Mac, where 36pt circles
/// beside 13pt text read as an iPad app.
enum ComposerMetrics {
    #if os(macOS)
    static let control: CGFloat = 30
    static let radius: CGFloat = 24
    #else
    static let control: CGFloat = 36
    static let radius: CGFloat = 30
    #endif
}
