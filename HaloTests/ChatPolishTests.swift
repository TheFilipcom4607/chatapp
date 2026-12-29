import XCTest
import SwiftData
@testable import Halo

@MainActor
final class ChatPolishTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        container = try ModelContainer(for: Conversation.self, Message.self, Persona.self, Artifact.self, UsageRecord.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
    }

    @discardableResult
    private func append(_ role: MessageRole, _ text: String, to c: Conversation, cost: Double = 0,
                        status: MessageStatus = .complete, tool: ToolStatus? = nil) -> Message {
        let m = Message(role: role, text: text, status: status)
        m.cost = cost
        if let tool { m.toolState = ToolState(name: "generate_image", arguments: "{}", status: tool) }
        c.append(m)
        context.insert(m)
        return m
    }

    func testRetryCannotDiscardANewerReply() throws {
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "First", to: c)
        let failure = append(.assistant, "", to: c, status: .failed)
        append(.user, "Second", to: c)
        let answer = append(.assistant, "Keep this", to: c)
        try context.save()
        let client = OpenRouterClient(keyProvider: { nil })
        let engine = ChatEngine(client: client, catalog: ModelCatalog(client: client), settings: AppSettings(),
                                account: AccountStore(client: client), context: context)
        engine.retry(failure, in: c)
        XCTAssertEqual(c.orderedMessages.last?.id, answer.id)
        XCTAssertFalse(engine.isBusy(c))
        XCTAssertFalse(engine.summarizeAndRetry(failure, in: c))
        XCTAssertEqual(c.messages.count, 4)
    }

    func testSummaryStopsBeforeRetriedQuestionAndItsToolResults() throws {
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "earlier question", to: c)
        append(.assistant, "earlier answer", to: c)
        let question = append(.user, "draw a fox", to: c)
        append(.assistant, "drawing now", to: c)
        append(.tool, "generated", to: c, tool: .done)
        let builder = RequestBuilder(conversation: c, persona: nil, settings: AppSettings(),
                                     catalog: ModelCatalog(client: OpenRouterClient(keyProvider: { nil })),
                                     artifacts: [], includeTitleInstruction: false)
        let request = builder.buildSummaryRequest(excluding: question.id)
        let body = String(decoding: try JSONEncoder().encode(request.messages), as: UTF8.self)
        XCTAssertTrue(body.contains("earlier answer"))
        XCTAssertFalse(body.contains("draw a fox"))
        XCTAssertFalse(body.contains("drawing now"))
    }

    // MARK: Search mode

    func testOlderChatsAndPersonasReadTheirSearchMode() {
        let on = Conversation(modelID: "m")
        on.webSearch = true
        XCTAssertEqual(on.searchMode, .auto)
        XCTAssertEqual(Conversation(modelID: "m").searchMode, .off)

        let researcher = Persona(name: "R", icon: "", colorHex: "", systemPrompt: "", modelID: nil, reasoningEffort: nil,
                                 capabilities: [.search], alwaysSearch: true, isBuiltin: true, sortIndex: 0)
        XCTAssertEqual(researcher.searchMode, .always)
        let halo = Persona(name: "H", icon: "", colorHex: "", systemPrompt: "", modelID: nil, reasoningEffort: nil,
                           capabilities: [.search], alwaysSearch: false, isBuiltin: true, sortIndex: 0)
        XCTAssertEqual(halo.searchMode, .auto)
    }

    func testSettingTheModeKeepsTheOldFlagInStep() {
        let c = Conversation(modelID: "m", searchMode: .always)
        XCTAssertTrue(c.webSearch)
        c.searchMode = .off
        XCTAssertFalse(c.webSearch)
        XCTAssertEqual(c.searchModeRaw, "off")
    }

    private func requestBody(_ mode: SearchMode) throws -> (body: String, system: String) {
        let c = Conversation(modelID: "test/unknown-model", searchMode: mode)
        context.insert(c)
        append(.user, "Hi", to: c)
        let builder = RequestBuilder(conversation: c, persona: nil, settings: AppSettings(),
                                     catalog: ModelCatalog(client: OpenRouterClient(keyProvider: { nil })),
                                     artifacts: [], includeTitleInstruction: false)
        let request = builder.build()
        let body = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        return (body, builder.systemPrompt(toolsSupported: true))
    }

    func testSearchModesShapeTheRequest() throws {
        let off = try requestBody(.off)
        XCTAssertFalse(off.body.contains("openrouter:web_search"))
        XCTAssertTrue(off.system.contains("Web search is off"))

        let auto = try requestBody(.auto)
        XCTAssertTrue(auto.body.contains("openrouter:web_search"))
        XCTAssertFalse(auto.system.contains("before answering each message"))
        XCTAssertTrue(auto.system.contains("Don't end with a \"Sources\""))

        let always = try requestBody(.always)
        XCTAssertTrue(always.body.contains("openrouter:web_search"))
        XCTAssertTrue(always.system.contains("Search the web before answering each message."))
    }

    // MARK: Turn footer

    func testTurnFooterSitsAfterTheLastMessageWithTheTurnTotal() {
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "Draw a fox", to: c)
        let reply = append(.assistant, "Here it is", to: c, cost: 0.01)
        let image = append(.tool, "Generated", to: c, cost: 0.04, tool: .done)
        let summaries = TurnSummary.byLastMessage(c.orderedMessages)
        XCTAssertNil(summaries[reply.id])
        let turn = try! XCTUnwrap(summaries[image.id])
        XCTAssertEqual(turn.cost, 0.05, accuracy: 1e-9)
        XCTAssertEqual(turn.head.id, reply.id)
        XCTAssertTrue(turn.hasFooter)
    }

    func testTurnEndingOnToolsStillGetsAFooterButNotWhilePending() {
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "q", to: c)
        append(.assistant, "First", to: c)
        append(.tool, "ran", to: c, tool: .done)
        let closing = append(.assistant, "", to: c)
        var turn = try! XCTUnwrap(TurnSummary.byLastMessage(c.orderedMessages)[closing.id])
        XCTAssertTrue(turn.hasFooter)
        XCTAssertEqual(turn.text, "First")

        append(.user, "again", to: c)
        append(.assistant, "Making it", to: c)
        let pending = append(.tool, "", to: c, tool: .awaitingApproval)
        turn = try! XCTUnwrap(TurnSummary.byLastMessage(c.orderedMessages)[pending.id])
        XCTAssertFalse(turn.hasFooter)
    }

    func testATurnsSourcesShowOnceUnderItsLastReply() {
        func cite(_ urls: String...) -> [JSONValue] {
            urls.map { url -> JSONValue in ["type": "url_citation", "url_citation": ["url": .string(url), "title": "t"]] }
        }
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "What bus is this?", to: c)
        let searching = append(.assistant, "", to: c)
        searching.annotations = cite("https://a.ee", "https://b.ee")
        let read = append(.tool, "page", to: c)
        read.toolState = ToolState(name: ToolName.readWebPage.rawValue, arguments: "{}", status: .done,
                                   card: ToolCard(symbol: "doc.text", title: "Nº 2472", buttonURL: "https://ebus.ee/2472"))
        append(.tool, "image", to: c, tool: .done)
        let answer = append(.assistant, "A Solaris Urbino", to: c)
        answer.annotations = cite("https://b.ee", "https://c.ee")
        let closing = append(.assistant, "", to: c)

        let sources = TurnSummary.sourcesByMessage(TurnSummary.byLastMessage(c.orderedMessages).values, liveID: nil)
        XCTAssertEqual(Array(sources.keys), [answer.id])
        XCTAssertEqual(sources[answer.id]?.map(\.url), ["https://a.ee", "https://b.ee", "https://ebus.ee/2472", "https://c.ee"])

        // While the closing reply is streaming, the list waits under it.
        closing.status = .streaming
        XCTAssertEqual(Array(TurnSummary.sourcesByMessage(TurnSummary.byLastMessage(c.orderedMessages).values, liveID: closing.id).keys),
                       [closing.id])
    }

    func testPagesReadInARowShowAsOneGroup() {
        let c = Conversation(modelID: "m")
        context.insert(c)
        func page(_ url: String) -> Message {
            let m = append(.tool, "page", to: c)
            m.toolState = ToolState(name: ToolName.readWebPage.rawValue, arguments: "{}", status: .done,
                                    card: ToolCard(symbol: "doc.text", title: url, buttonURL: url))
            return m
        }
        append(.user, "q", to: c)
        append(.assistant, "", to: c)                 // only called the tools: not drawn
        let first = page("https://a.ee")
        let second = page("https://b.ee")
        append(.assistant, "", to: c)                 // called one more: still the same group
        let third = page("https://c.ee")
        append(.assistant, "Having read those…", to: c)
        let alone = page("https://d.ee")

        let reads = PageReads(c.orderedMessages)
        XCTAssertEqual(reads.cards[first.id]?.map(\.title), ["https://a.ee", "https://b.ee", "https://c.ee"])
        XCTAssertEqual(reads.folded, [second.id, third.id])
        XCTAssertEqual(reads.cards[alone.id]?.count, 1)
    }

    // MARK: Read aloud text

    func testSpeechTextDropsMarkdown() {
        let md = """
        # Heading
        Some **bold** and *italic* text with `code` and a [link](https://example.com/page).

        ```python
        print("hi")
        ```

        - first item
        - [x] done item

        | A | B |
        |---|---|
        | 1 | 2 |

        $$
        E = mc^2
        $$
        See https://apple.com/iphone for more. snake_case stays.
        """
        let plain = SpeechText.plain(md)
        XCTAssertTrue(plain.hasPrefix("Heading\nSome bold and italic text with code and a link."))
        XCTAssertTrue(plain.contains("Code omitted."))
        XCTAssertFalse(plain.contains("print"))
        XCTAssertTrue(plain.contains("\nfirst item\ndone item"))
        XCTAssertTrue(plain.contains("A, B.\n1, 2."))
        XCTAssertTrue(plain.contains("Formula omitted."))
        XCTAssertFalse(plain.contains("mc^2"))
        XCTAssertTrue(plain.contains("See apple.com for more. snake_case stays."))
    }

    func testSpeechChunksSplitAtParagraphsThenSentences() {
        let para = String(repeating: "word ", count: 30).trimmingCharacters(in: .whitespaces) + "."
        let text = Array(repeating: para, count: 10).joined(separator: "\n\n")
        let chunks = SpeechText.chunks(text, limit: 400)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 400 })
        XCTAssertEqual(chunks.joined(separator: "\n\n"), text)

        let long = Array(repeating: "This is one sentence.", count: 50).joined(separator: " ")
        let split = SpeechText.chunks(long, limit: 100)
        XCTAssertTrue(split.allSatisfy { $0.count <= 100 && $0.hasSuffix(".") })
        XCTAssertEqual(split.joined(separator: " "), long)

        let unbroken = String(repeating: "a", count: 250)
        XCTAssertEqual(SpeechText.chunks(unbroken, limit: 100).map(\.count), [100, 100, 50])
    }

    /// The list mustn't change the system prompt with each new artifact or version, or the cached history
    /// is lost: only artifacts the summary replaced the messages of are listed, without versions.
    func testArtifactsListedOnlyWhenSummarized() {
        let c = Conversation(modelID: "test/unknown-model")
        context.insert(c)
        append(.user, "Make a doc", to: c)
        let old = Artifact(title: "Old doc", kind: .markdown, language: nil, content: "a", conversationID: c.id)
        old.createdAt = .now.addingTimeInterval(-60)
        let catalog = ModelCatalog(client: OpenRouterClient(keyProvider: { nil }))
        func prompt(_ summary: Message?, _ artifacts: [Artifact]) -> String {
            RequestBuilder(conversation: c, persona: nil, settings: AppSettings(), catalog: catalog,
                           artifacts: artifacts, includeTitleInstruction: false)
                .systemPrompt(toolsSupported: true, summary: summary)
        }
        XCTAssertFalse(prompt(nil, [old]).contains(old.id.uuidString))

        let summary = Message(role: .system, text: "Made a doc.", status: .complete)
        let new = Artifact(title: "New doc", kind: .markdown, language: nil, content: "b", conversationID: c.id)
        new.createdAt = summary.createdAt.addingTimeInterval(1)
        let text = prompt(summary, [old, new])
        XCTAssertTrue(text.contains("\(old.id.uuidString): \"Old doc\" (markdown)"))
        XCTAssertFalse(text.contains(new.id.uuidString))
        XCTAssertFalse(text.contains(" v1)"))
    }

    /// The model is told its own name and maker; a copied prompt keeps {{name}} so it follows the chat's model.
    func testPromptNamesTheModel() throws {
        let system = try requestBody(.off).system
        XCTAssertTrue(system.hasPrefix("You are Unknown Model, made by Test, running inside Halo"), system)
        XCTAssertFalse(system.contains("You are Halo"))

        let template = RequestBuilder.defaultPromptTemplate(settings: AppSettings(), catalog: ModelCatalog(client: OpenRouterClient(keyProvider: { nil })), persona: nil)
        XCTAssertTrue(template.hasPrefix("You are {{name}}, running inside Halo"), template)

        let coder = DefaultPersonas.seeds[1].prompt
        let oldCoder = coder.replacingOccurrences(of: "In this chat you're", with: "You are Halo in Code mode:")
        XCTAssertEqual(DefaultPersonas.replacedPrompts[oldCoder], coder)
    }

    /// A replacing prompt gets the chat's own search and tool notes, not the ones from when it was copied.
    func testCustomPromptFillsSearchAndToolsPerChat() {
        let settings = AppSettings()
        let catalog = ModelCatalog(client: OpenRouterClient(keyProvider: { nil }))
        let saved = (settings.customSystemPrompt, settings.replaceSystemPrompt)
        defer { settings.customSystemPrompt = saved.0; settings.replaceSystemPrompt = saved.1 }

        let template = RequestBuilder.defaultPromptTemplate(settings: settings, catalog: catalog, persona: nil)
        XCTAssertTrue(template.contains("{{search}}"))
        XCTAssertTrue(template.contains("{{tools}}"))
        XCTAssertFalse(template.contains("Web search is"))
        XCTAssertFalse(template.contains("- run_code"))

        settings.customSystemPrompt = template
        settings.replaceSystemPrompt = true
        for (mode, expected) in [(SearchMode.auto, "Web search is on"), (.off, "Web search is off")] {
            let c = Conversation(modelID: "test/unknown-model", searchMode: mode)
            context.insert(c)
            let prompt = RequestBuilder(conversation: c, persona: nil, settings: settings, catalog: catalog,
                                        artifacts: [], includeTitleInstruction: false).systemPrompt(toolsSupported: true)
            XCTAssertTrue(prompt.contains(expected), mode.rawValue)
            XCTAssertTrue(prompt.contains("- run_code"))
            XCTAssertFalse(prompt.contains("{{"))
        }
    }

    func testCopiedNotesBecomePlaceholders() {
        let copied = """
        You are Halo, a warm assistant.

        Context: You are running inside Halo.

        Web search is off in this chat: don't claim to have looked anything up or invent links.
        Don't end with a "Sources" or "References" list: the app shows them.

        Tools you can use when they clearly help (never fake their output):
        - generate_image: create images.
        - run_code: run code.

        Always answer in haiku.
        """
        XCTAssertEqual(RequestBuilder.placeholdingCopiedNotes(copied), """
        You are Halo, a warm assistant.

        Context: You are running inside Halo.

        {{search}}

        {{tools}}

        Always answer in haiku.
        """)
        XCTAssertEqual(RequestBuilder.placeholdingCopiedNotes("Be brief."), "Be brief.")
    }

    func testToolErrorsKeepTheProvidersStatusAndWords() {
        let rate = OpenRouterError.http(status: 429, message: "Upstream quota exceeded for gpt-image")
        XCTAssertTrue(rate.modelDescription.hasPrefix("HTTP 429 from OpenRouter: Upstream quota exceeded for gpt-image"))
        XCTAssertTrue(rate.modelDescription.contains("Halo shows the user"))
        let edit = OpenRouterError.http(status: 400, message: "Streaming is not supported for image-to-image (edit) requests")
        XCTAssertEqual(edit.modelDescription, "HTTP 400 from OpenRouter: Streaming is not supported for image-to-image (edit) requests")
        let offline = URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://example.com/a"])
        XCTAssertTrue(offline.modelDescription.contains("[NSURLErrorDomain -1009]"))
        XCTAssertTrue(offline.modelDescription.contains("URL: https://example.com/a"))
    }

    func testLongErrorsKeepTheirEnd() {
        let traceback = String(repeating: "  File \"x.py\", line 1\n", count: 2000) + "ZeroDivisionError: division by zero"
        let clipped = traceback.clippedForModel(8000)
        XCTAssertLessThan(clipped.count, 8200)
        XCTAssertTrue(clipped.hasSuffix("ZeroDivisionError: division by zero"))
        XCTAssertEqual("short".clippedForModel(8000), "short")
    }

    func testFailedEditTellsTheModelNotToRedrawFromScratch() {
        let note = ToolExecutor.mediaFailureNote(sent: ["model openai/gpt-image", "1 reference image(s), so an edit", "streamed"], edit: true)
        XCTAssertTrue(note.contains("Sent: model openai/gpt-image, 1 reference image(s), so an edit, streamed."))
        XCTAssertTrue(note.contains("not by you"))
        XCTAssertTrue(note.contains("Don't fall back to making it without that image"))
    }

    func testMediaToolsDescribeTheChosenModels() throws {
        func describe(_ spec: ToolSpec) throws -> String {
            String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
        }
        // With nothing known about the models, the tools still read sensibly.
        let plain = try describe(ToolDefinitions.generateImage(.init()))
        XCTAssertTrue(plain.contains("plain descriptive sentences"))
        XCTAssertFalse(plain.contains("Current model"))

        let speechJSON = #"{"id":"google/tts","name":"Google: TTS","supported_voices":["Kore","Puck"]}"#
        let speech = try JSONDecoder().decode(ORModel.self, from: Data(speechJSON.utf8))
        let voice = try describe(ToolDefinitions.generateSpeech(.init(speech: speech, speechName: "TTS", defaultVoice: "Kore")))
        XCTAssertTrue(voice.contains("One of: Kore, Puck"))
        XCTAssertTrue(voice.contains("default voice (Kore)"))

        let videoJSON = #"{"id":"v/1","name":"V: One","supported_durations":[8,4],"supported_aspect_ratios":["16:9","9:16"],"generate_audio":false,"supported_frame_images":["first_frame"]}"#
        let video = try JSONDecoder().decode(VideoModelInfo.self, from: Data(videoJSON.utf8))
        let clip = try describe(ToolDefinitions.generateVideo(.init(video: video, videoName: "One")))
        XCTAssertTrue(clip.contains("lengths of 4, 8 seconds"))
        XCTAssertTrue(clip.contains("silent clips"))
        XCTAssertFalse(clip.contains("Sound: dialogue"))
    }

    /// A recording goes out under its file's own format; only MP3 has a MIME type that maps back to one.
    func testAudioAttachmentFormatFollowsTheFile() {
        func item(_ filename: String, _ mime: String) -> MediaItem {
            MediaItem(id: "a", kind: .audio, filename: filename, mimeType: mime)
        }
        XCTAssertEqual(RequestBuilder.audioFormat(for: item("x.wav", "audio/wav")), "wav")
        XCTAssertEqual(RequestBuilder.audioFormat(for: item("x.M4A", "audio/m4a")), "m4a")
        XCTAssertEqual(RequestBuilder.audioFormat(for: item("x.mp3", "audio/mpeg")), "mp3")
        XCTAssertEqual(RequestBuilder.audioFormat(for: item("x.bin", "audio/x-wav")), "wav")
        XCTAssertEqual(RequestBuilder.audioFormat(for: item("x", "audio/mpeg")), "mp3")
    }

    /// Asking for four from a model that makes two per call is two calls of two, not three.
    func testImageRequestsAskOnlyForWhatIsMissing() {
        func total(wanted: Int, perCall: Int) -> (images: Int, calls: Int) {
            var have = 0, calls = 0
            while have < wanted {
                have += ToolExecutor.imagesToAsk(wanted: wanted, have: have, perCall: perCall)
                calls += 1
            }
            return (have, calls)
        }
        XCTAssertTrue(total(wanted: 4, perCall: 2) == (4, 2))
        XCTAssertTrue(total(wanted: 3, perCall: 2) == (3, 2))
        XCTAssertTrue(total(wanted: 4, perCall: 1) == (4, 4))
        XCTAssertTrue(total(wanted: 2, perCall: 4) == (2, 1))
    }

    func testUpdateArtifactDoesNotCrossConversations() throws {
        let first = Conversation(modelID: "m")
        let second = Conversation(modelID: "m")
        context.insert(first)
        context.insert(second)
        let artifact = Artifact(title: "Secret", kind: .markdown, language: nil, content: "original", conversationID: first.id)
        context.insert(artifact)
        let msg = append(.tool, "", to: second, tool: .running)
        try context.save()

        let client = OpenRouterClient(keyProvider: { nil })
        let engine = ChatEngine(client: client, catalog: ModelCatalog(client: client), settings: AppSettings(),
                                account: AccountStore(client: client), context: context)
        engine.tools.updateArtifact(msg, args: ["artifact_id": .string(artifact.id.uuidString), "content": "overwritten"], conversation: second)
        XCTAssertEqual(artifact.latestContent, "original")
        XCTAssertEqual(msg.toolState?.status, .failed)
    }

    func testSandboxFilesCarryUniqueIDsAcrossChats() throws {
        let a = try MediaStore.save(Data("12345".utf8), kind: .text, mimeType: "text/plain", ext: "csv", originalName: "data.csv")
        let b = try MediaStore.save(Data("abcde".utf8), kind: .text, mimeType: "text/plain", ext: "csv", originalName: "data.csv")
        defer { MediaStore.delete(a); MediaStore.delete(b) }
        let c1 = Conversation(modelID: "m"), c2 = Conversation(modelID: "m")
        context.insert(c1); context.insert(c2)
        let m1 = append(.user, "analyze", to: c1); m1.media = [a]
        let m2 = append(.user, "analyze", to: c2); m2.media = [b]
        let f1 = try XCTUnwrap(AttachmentBridge.files(in: c1).first)
        let f2 = try XCTUnwrap(AttachmentBridge.files(in: c2).first)
        XCTAssertEqual(f1.name, "data.csv")
        XCTAssertEqual(f2.name, "data.csv")
        XCTAssertEqual(f1.size, f2.size)
        XCTAssertNotEqual(f1.id, f2.id)
    }

    func testImageDownscalerHandlesExtremeAspectRatioAndZeroSize() {
        XCTAssertNil(ImageDownscaler.jpegData(from: PlatformImage()))
        let panoramic = PlatformImage.render(size: CGSize(width: 4096, height: 2)) { ctx in
            ctx.setFillColor(PlatformColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 4096, height: 2))
        }
        let data = ImageDownscaler.jpegData(from: panoramic, maxDimension: 2048)
        XCTAssertNotNil(data)
        XCTAssertGreaterThan(data?.count ?? 0, 0)
    }

    func testBackupImportCancelsBackgroundReplies() throws {
        let c = Conversation(modelID: "m")
        context.insert(c)
        append(.user, "Hello", to: c)
        append(.assistant, "partial", to: c, status: .background)
        try context.save()
        let url = try ExportService.exportAll(context: context, includeMedia: false)
        defer { try? FileManager.default.removeItem(at: url) }

        let target = try ModelContainer(for: Conversation.self, Message.self, Persona.self, Artifact.self, UsageRecord.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        XCTAssertEqual(try ExportService.importBackup(from: url, context: target.mainContext), 1)
        let imported = try XCTUnwrap(try target.mainContext.fetch(FetchDescriptor<Conversation>()).first)
        XCTAssertEqual(imported.orderedMessages.last?.status, .cancelled)
    }
}
