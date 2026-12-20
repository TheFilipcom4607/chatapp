import Foundation
import SwiftData

@Model
final class Conversation {
    @Attribute(.unique) var id: UUID
    var title: String
    var titleIsSet: Bool
    var createdAt: Date
    var updatedAt: Date
    var modelID: String
    var personaID: UUID?
    var isPinned: Bool
    /// Position among pinned chats, lowest first. Nil for chats pinned before ordering existed.
    var pinOrder: Int?
    /// When the chat was archived. Archived chats are hidden from the main list.
    var archivedAt: Date?
    /// Kept in step with `searchModeRaw` so older builds and backups still read sensibly.
    var webSearch: Bool
    /// A `SearchMode` raw value; nil for chats from before it existed (they follow `webSearch`).
    var searchModeRaw: String?
    /// A `SearchDepth` raw value; nil is Standard.
    var searchDepthRaw: String?
    var reasoningEffort: String?
    /// A `ServiceTier` raw value; nil follows the model's tier, else the default, in Settings.
    var serviceTier: String?
    var totalCost: Double
    /// Network shell commands run without asking in this chat ("Allow in chat"). Nil is no.
    var allowsShellNetwork: Bool?
    /// Last message of the branch on screen (see Branching.swift). Nil for chats from before branching.
    var activeLeafID: UUID?
    @Relationship(deleteRule: .cascade, inverse: \Message.conversation) var messages: [Message] = []

    init(modelID: String, personaID: UUID? = nil, searchMode: SearchMode? = nil, searchDepth: SearchDepth? = nil,
         reasoningEffort: String? = nil) {
        self.id = UUID()
        self.title = "New chat"
        self.titleIsSet = false
        self.createdAt = .now
        self.updatedAt = .now
        self.modelID = modelID
        self.personaID = personaID
        self.isPinned = false
        self.webSearch = searchMode.map { $0 != .off } ?? false
        self.searchModeRaw = searchMode?.rawValue
        self.searchDepthRaw = searchDepth?.rawValue
        self.reasoningEffort = reasoningEffort
        self.totalCost = 0
    }

    var searchMode: SearchMode {
        get { searchModeRaw.flatMap(SearchMode.init(rawValue:)) ?? (webSearch ? .auto : .off) }
        set {
            searchModeRaw = newValue.rawValue
            webSearch = newValue != .off
        }
    }

    var searchDepth: SearchDepth {
        get { searchDepthRaw.flatMap(SearchDepth.init(rawValue:)) ?? .standard }
        set { searchDepthRaw = newValue.rawValue }
    }

    var nextSortIndex: Int { (messages.map(\.sortIndex).max() ?? -1) + 1 }

    var isArchived: Bool {
        get { archivedAt != nil }
        set { archivedAt = newValue ? (archivedAt ?? .now) : nil }
    }
}

@Model
final class Message {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var sortIndex: Int
    /// The message this one follows on its branch; nil for a first message or chats from before branching.
    var parentID: UUID?
    var roleRaw: String
    var text: String
    var reasoning: String
    var reasoningDetailsData: Data?
    var toolCallsData: Data?
    var toolCallID: String?
    var toolStateData: Data?
    var annotationsData: Data?
    var mediaData: Data?
    var modelID: String?
    var provider: String?
    /// The tier that served the reply, as reported by OpenRouter.
    var serviceTier: String?
    var generationID: String?
    var usageData: Data?
    var cost: Double
    var latency: Double?          // seconds to the first word of the answer
    /// Seconds to the first thing the model sent, thinking included; nil on replies saved before it was kept.
    var firstDeltaLatency: Double?
    var duration: Double?         // seconds total
    var statusRaw: String
    var errorText: String?
    /// The reply read aloud (encoded `[MediaItem]`, in order), kept so playing it again is free.
    var spokenAudioData: Data?
    /// The `SearchConfig` the reply searched with (JSON), so its details can price the searches.
    var searchConfigRaw: String?
    /// On a user message: it was sent to several models at once, whose replies are its children.
    var isCompare: Bool?
    var conversation: Conversation?

    init(role: MessageRole, text: String = "", sortIndex: Int = 0, modelID: String? = nil, status: MessageStatus = .complete) {
        self.id = UUID()
        self.createdAt = .now
        self.sortIndex = sortIndex
        self.roleRaw = role.rawValue
        self.text = text
        self.reasoning = ""
        self.modelID = modelID
        self.cost = 0
        self.statusRaw = status.rawValue
    }

    var role: MessageRole { MessageRole(rawValue: roleRaw) ?? .user }
    var status: MessageStatus {
        get { MessageStatus(rawValue: statusRaw) ?? .complete }
        set { statusRaw = newValue.rawValue }
    }

    var toolCalls: [ToolCall] {
        get { toolCallsData?.decoded([ToolCall].self) ?? [] }
        set { toolCallsData = newValue.isEmpty ? nil : newValue.encoded }
    }
    var reasoningDetails: [JSONValue] {
        get { reasoningDetailsData?.decoded([JSONValue].self) ?? [] }
        set { reasoningDetailsData = newValue.isEmpty ? nil : newValue.encoded }
    }
    var annotations: [JSONValue] {
        get { annotationsData?.decoded([JSONValue].self) ?? [] }
        set { annotationsData = newValue.isEmpty ? nil : newValue.encoded }
    }
    var media: [MediaItem] {
        get { mediaData?.decoded([MediaItem].self) ?? [] }
        set { mediaData = newValue.isEmpty ? nil : newValue.encoded }
    }
    var searchConfig: SearchConfig? {
        get { searchConfigRaw.flatMap { try? SearchConfig(encoded: $0) } }
        set { searchConfigRaw = newValue?.encoded }
    }
    var toolState: ToolState? {
        get { toolStateData?.decoded(ToolState.self) }
        set { toolStateData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }
    var usage: Usage? {
        get { usageData?.decoded(Usage.self) }
        set { usageData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }
    var spokenAudio: [MediaItem] {
        get { spokenAudioData?.decoded([MediaItem].self) ?? [] }
        set { spokenAudioData = newValue.isEmpty ? nil : newValue.encoded }
    }
    var citations: [Citation] { Citation.from(annotations: annotations) }
}

@Model
final class Artifact {
    @Attribute(.unique) var id: UUID
    var conversationID: UUID?
    var title: String
    var kindRaw: String
    var language: String?
    var createdAt: Date
    var updatedAt: Date
    var versionsData: Data?

    init(title: String, kind: ArtifactKind, language: String?, content: String, conversationID: UUID?) {
        self.id = UUID()
        self.conversationID = conversationID
        self.title = title
        self.kindRaw = kind.rawValue
        self.language = language
        self.createdAt = .now
        self.updatedAt = .now
        self.versionsData = [ArtifactVersion(number: 1, content: content, createdAt: .now, summary: "Created")].encoded
    }

    var kind: ArtifactKind { ArtifactKind(rawValue: kindRaw) ?? .markdown }
    var versions: [ArtifactVersion] {
        get { versionsData?.decoded([ArtifactVersion].self) ?? [] }
        set { versionsData = newValue.encoded }
    }
    var latest: ArtifactVersion? { versions.last }
    var latestContent: String { latest?.content ?? "" }

    func version(_ number: Int?) -> ArtifactVersion? {
        guard let number else { return latest }
        return versions.first { $0.number == number } ?? latest
    }

    @discardableResult
    func addVersion(content: String, summary: String?) -> Int {
        var v = versions
        let n = (v.last?.number ?? 0) + 1
        v.append(ArtifactVersion(number: n, content: content, createdAt: .now, summary: summary))
        versions = v
        updatedAt = .now
        return n
    }
}

@Model
final class Persona {
    @Attribute(.unique) var id: UUID
    var name: String
    var icon: String
    var colorHex: String
    var systemPrompt: String
    var modelID: String?
    var reasoningEffort: String?
    var capabilitiesRaw: String
    /// Kept in step with `searchModeRaw`: true when new chats always search.
    var alwaysSearch: Bool
    /// A `SearchMode` raw value for new chats; nil for personas from before it existed.
    var searchModeRaw: String?
    /// A `SearchDepth` raw value for new chats; nil is Standard.
    var searchDepthRaw: String?
    /// A `SearchEngine` raw value; nil follows Settings.
    var searchEngineRaw: String?
    var isBuiltin: Bool
    var sortIndex: Int

    init(name: String, icon: String, colorHex: String, systemPrompt: String, modelID: String?,
         reasoningEffort: String?, capabilities: [ToolCapability], alwaysSearch: Bool, isBuiltin: Bool, sortIndex: Int) {
        self.id = UUID()
        self.name = name
        self.icon = icon
        self.colorHex = colorHex
        self.systemPrompt = systemPrompt
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.capabilitiesRaw = capabilities.map(\.rawValue).joined(separator: ",")
        self.alwaysSearch = alwaysSearch
        self.isBuiltin = isBuiltin
        self.sortIndex = sortIndex
    }

    var searchMode: SearchMode {
        get { searchModeRaw.flatMap(SearchMode.init(rawValue:)) ?? (alwaysSearch ? .always : .auto) }
        set {
            searchModeRaw = newValue.rawValue
            alwaysSearch = newValue == .always
        }
    }

    var searchDepth: SearchDepth {
        get { searchDepthRaw.flatMap(SearchDepth.init(rawValue:)) ?? .standard }
        set { searchDepthRaw = newValue.rawValue }
    }

    var searchEngine: SearchEngine? {
        get { searchEngineRaw.flatMap(SearchEngine.init(rawValue:)) }
        set { searchEngineRaw = newValue?.rawValue }
    }

    var capabilities: Set<ToolCapability> {
        get { Set(capabilitiesRaw.split(separator: ",").compactMap { ToolCapability(rawValue: String($0)) }) }
        set { capabilitiesRaw = ToolCapability.allCases.filter { newValue.contains($0) }.map(\.rawValue).joined(separator: ",") }
    }
}

@Model
final class UsageRecord {
    var id: UUID
    var date: Date
    var conversationID: UUID?
    var messageID: UUID?
    var kindRaw: String
    var modelID: String
    var cost: Double
    var promptTokens: Int
    var completionTokens: Int
    var cachedTokens: Int
    var reasoningTokens: Int
    /// A streamed reply's time to first answer token and total time, kept here so the model's
    /// measured speed outlives the chat it came from. Nil when there's no honest speed to give.
    var latency: Double?
    var duration: Double?

    init(kind: UsageKind, modelID: String, cost: Double, conversationID: UUID?, messageID: UUID?,
         promptTokens: Int = 0, completionTokens: Int = 0, cachedTokens: Int = 0, reasoningTokens: Int = 0) {
        self.id = UUID()
        self.date = .now
        self.kindRaw = kind.rawValue
        self.modelID = modelID
        self.cost = cost
        self.conversationID = conversationID
        self.messageID = messageID
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
    }

    var kind: UsageKind { UsageKind(rawValue: kindRaw) ?? .other }
}
