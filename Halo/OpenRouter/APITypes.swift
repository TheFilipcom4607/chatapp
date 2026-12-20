import Foundation

// MARK: - Models catalog

struct ORModel: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var description: String?
    var contextLength: Int?
    var created: Double?
    var pricing: Pricing?
    var architecture: Architecture?
    var supportedParameters: [String]?
    var reasoning: ReasoningInfo?
    var supportedVoices: [String]?
    var topProvider: TopProvider?
    var canonicalSlug: String?
    var benchmarks: Benchmarks?
    /// Set when the weights are on Hugging Face: an open-weight model.
    var huggingFaceID: String?
    /// 0 to 100 from Design Arena, set by the catalog against the rest of the list; not decoded.
    var design: Double? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, description, created, pricing, architecture, reasoning, benchmarks
        case canonicalSlug = "canonical_slug"
        case huggingFaceID = "hugging_face_id"
        case contextLength = "context_length"
        case supportedParameters = "supported_parameters"
        case supportedVoices = "supported_voices"
        case topProvider = "top_provider"
    }

    struct Pricing: Codable, Hashable, Sendable {
        var prompt: FlexibleDouble?
        var completion: FlexibleDouble?
        var request: FlexibleDouble?
        var image: FlexibleDouble?
        var webSearch: FlexibleDouble?
        var inputCacheRead: FlexibleDouble?

        enum CodingKeys: String, CodingKey {
            case prompt, completion, request, image
            case webSearch = "web_search"
            case inputCacheRead = "input_cache_read"
        }
    }

    struct Architecture: Codable, Hashable, Sendable {
        var inputModalities: [String]?
        var outputModalities: [String]?
        enum CodingKeys: String, CodingKey {
            case inputModalities = "input_modalities"
            case outputModalities = "output_modalities"
        }
    }

    struct ReasoningInfo: Codable, Hashable, Sendable {
        var supportedEfforts: [String]?
        var defaultEffort: String?
        var mandatory: Bool?
        enum CodingKeys: String, CodingKey {
            case mandatory
            case supportedEfforts = "supported_efforts"
            case defaultEffort = "default_effort"
        }
    }

    struct TopProvider: Codable, Hashable, Sendable {
        var maxCompletionTokens: Int?
        enum CodingKeys: String, CodingKey { case maxCompletionTokens = "max_completion_tokens" }
    }

    struct Benchmarks: Codable, Hashable, Sendable {
        var artificialAnalysis: AAScores?
        /// Design Arena's blind-vote Elo per category: what chat models build (websites, games, UI
        /// components…), and images and voices for media models.
        var designArena: [ArenaScore]?
        enum CodingKeys: String, CodingKey {
            case artificialAnalysis = "artificial_analysis"
            case designArena = "design_arena"
        }
    }

    /// e.g. category "website" (or "gamedev", "image", "text-to-speech"), Elo 1317, 56% of votes won,
    /// 5th of every model Design Arena has tested in that category.
    struct ArenaScore: Codable, Hashable, Sendable {
        /// "models" for one-shot prompts, "agents" for multi-step agent runs.
        var arena: String? = nil
        var category: String
        var elo: Double
        /// Percent, 0 to 100.
        var winRate: Double? = nil
        var rank: Int? = nil

        enum CodingKeys: String, CodingKey {
            case arena, category, elo, rank
            case winRate = "win_rate"
        }
    }

    /// Artificial Analysis indexes at the model's best effort.
    struct AAScores: Codable, Hashable, Sendable {
        var intelligenceIndex: Double?
        var codingIndex: Double?
        var agenticIndex: Double?
        enum CodingKeys: String, CodingKey {
            case intelligenceIndex = "intelligence_index"
            case codingIndex = "coding_index"
            case agenticIndex = "agentic_index"
        }
    }

    // Convenience

    /// "Anthropic: Claude Sonnet 5.5" → "Claude Sonnet 5.5"
    var shortName: String {
        if let r = name.range(of: ": ") { return String(name[r.upperBound...]) }
        return name
    }
    var providerName: String {
        if let r = name.range(of: ": ") { return String(name[..<r.lowerBound]) }
        return id.split(separator: "/").first.map(String.init)?.capitalized ?? ""
    }
    var isOpenWeights: Bool { !(huggingFaceID ?? "").isEmpty }
    var supportsTools: Bool { supportedParameters?.contains("tools") ?? false }
    var supportsReasoning: Bool { supportedParameters?.contains("reasoning") ?? false }
    var supportsVision: Bool { architecture?.inputModalities?.contains("image") ?? false }
    var supportsFiles: Bool { architecture?.inputModalities?.contains("file") ?? false }
    var supportsAudioInput: Bool { architecture?.inputModalities?.contains("audio") ?? false }
    var isFree: Bool { id.hasSuffix(":free") || ((pricing?.prompt?.value ?? 1) == 0 && (pricing?.completion?.value ?? 1) == 0) }
    /// Routers such as openrouter/auto are priced "-1": it depends on the model they pick.
    var hasVariablePrice: Bool { (pricing?.prompt?.value ?? 0) < 0 || (pricing?.completion?.value ?? 0) < 0 }
    /// Nil when unknown, including a router's "-1".
    var promptPricePerMillion: Double? { pricing?.prompt?.value.flatMap { $0 < 0 ? nil : $0 * 1_000_000 } }
    var completionPricePerMillion: Double? { pricing?.completion?.value.flatMap { $0 < 0 ? nil : $0 * 1_000_000 } }
    var intelligence: Double? { benchmarks?.artificialAnalysis?.intelligenceIndex }
    var coding: Double? { benchmarks?.artificialAnalysis?.codingIndex }
    var agentic: Double? { benchmarks?.artificialAnalysis?.agenticIndex }
    func arenaElo(_ category: String) -> Double? { benchmarks?.designArena?.first { $0.category == category }?.elo }
    /// Search that ignores case, spaces and punctuation, so "gpt 6" and "gpt6" find "GPT-6".
    func matches(search query: String) -> Bool {
        let q = Self.searchKey(query)
        guard !q.isEmpty else { return id.localizedCaseInsensitiveContains(query) || name.localizedCaseInsensitiveContains(query) }
        return Self.searchKey(id).contains(q) || Self.searchKey(name).contains(q)
    }
    private static func searchKey(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    var reasoningEfforts: [String] {
        guard supportsReasoning else { return [] }
        let efforts = reasoning?.supportedEfforts ?? ["high", "medium", "low"]
        return reasoning?.mandatory == true ? efforts.filter { $0 != "none" } : efforts
    }

    /// The composer and request must agree after switching to a model with different levels.
    func resolvedEffort(_ wanted: String?) -> String? {
        guard supportsReasoning, let wanted else { return nil }
        if wanted == "none" { return reasoning?.mandatory == true ? nil : wanted }
        if reasoning?.supportedEfforts == nil || reasoningEfforts.contains(wanted) { return wanted }
        let available = reasoningEfforts.filter { $0 != "none" }
        let scale = ["minimal", "low", "medium", "high", "xhigh", "max"]
        guard let w = scale.firstIndex(of: wanted) else { return available.first }
        return available.min { a, b in
            abs((scale.firstIndex(of: a) ?? 2) - w) < abs((scale.firstIndex(of: b) ?? 2) - w)
        }
    }
}

struct ModelList<T: Decodable & Sendable>: Decodable, Sendable {
    var data: [T]
}

/// One row of OpenRouter's unofficial per-effort Artificial Analysis list, e.g.
/// "Claude Sonnet 5.5 (High, Default Fallback)" for `anthropic/claude-sonnet-5.5-20260928`.
/// The same list also holds media arenas: rows whose `model_type` is "text-to-image", "text-to-video",
/// "image-to-video" or "text-to-speech" carry an Elo instead of evaluations.
struct AAEffortRow: Decodable, Sendable {
    var permaslug: String
    var aaName: String
    var benchmarkData: BenchmarkData?
    var openrouterSlug: String?
    var heuristicOpenrouterSlug: String?

    enum CodingKeys: String, CodingKey {
        case permaslug
        case aaName = "aa_name"
        case benchmarkData = "benchmark_data"
        case openrouterSlug = "openrouter_slug"
        case heuristicOpenrouterSlug = "heuristic_openrouter_slug"
    }

    struct BenchmarkData: Decodable, Sendable {
        /// Every benchmark AA ran, by its key ("gpqa", "hle", …); null for those it didn't. Loosely
        /// typed, so one odd value can't fail the whole list.
        var evaluations: [String: JSONValue]?
        var modelType: String?
        var elo: Double?
        enum CodingKeys: String, CodingKey {
            case evaluations, elo
            case modelType = "model_type"
        }
    }

    /// The OpenRouter model id a media row is about.
    var modelID: String { openrouterSlug ?? heuristicOpenrouterSlug ?? permaslug }

    /// The benchmarks with a score: indexes on a 0–100 scale, the rest as fractions (0.85 = 85%).
    var evaluations: [String: Double] {
        (benchmarkData?.evaluations ?? [:]).compactMapValues { value -> Double? in
            if case .number(let n) = value { return n }
            return nil
        }
    }

    var intelligence: Double? { evaluations["artificial_analysis_intelligence_index"] }

    /// The effort named first in the parentheses, as the API spells it; nil for "(Reasoning)",
    /// dates, "Preview" and the like.
    var effort: String? {
        guard let open = aaName.firstIndex(of: "(") else { return nil }
        let inside = aaName[aaName.index(after: open)...].prefix { $0 != "," && $0 != ")" }
        let word = inside.trimmingCharacters(in: .whitespaces).lowercased()
        switch word {
        case "low", "minimal", "medium", "high", "xhigh", "max": return word
        case "non-reasoning": return "none"
        default: return nil
        }
    }
}

// MARK: - Image models (/images/models)

struct ImageModelInfo: Decodable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var description: String?
    var created: Double?
    var architecture: ORModel.Architecture?
    var supportedParameters: [String: ParamDescriptor]?
    var supportsStreaming: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, description, created, architecture
        case supportedParameters = "supported_parameters"
        case supportsStreaming = "supports_streaming"
    }

    struct ParamDescriptor: Decodable, Hashable, Sendable {
        var type: String?
        var values: [String]?
        var min: Double?
        var max: Double?
    }

    /// "Google: Nano Banana 2 (Gemini 3.1 Flash Image)" → "Nano Banana 2"; a "Preview" in the
    /// brackets stays: "Nano Banana 2 Preview".
    var shortName: String {
        var short = name
        if let r = short.range(of: ": ") { short = String(short[r.upperBound...]) }
        if short.hasSuffix(")"), let open = short.range(of: " (", options: .backwards) {
            let inside = short[open.upperBound...].dropLast()
            short = String(short[..<open.lowerBound]) + (inside.localizedCaseInsensitiveContains("preview") ? " Preview" : "")
        }
        return short
    }
    var aspectRatios: [String] { supportedParameters?["aspect_ratio"]?.values ?? [] }
    var resolutions: [String] { supportedParameters?["resolution"]?.values ?? [] }
    var supportsReferences: Bool { (supportedParameters?["input_references"]?.max ?? 0) > 0 }
    /// Edit-only and style models refuse a request without a reference image.
    var requiresReferences: Bool { (supportedParameters?["input_references"]?.min ?? 0) > 0 }
    var makesVectors: Bool { supportedParameters?["output_format"]?.values?.contains("svg") ?? false }
    /// Most models make one image per request.
    var maxCount: Int { Int(supportedParameters?["n"]?.max ?? 1) }
    /// "auto", "low" … "max", for the models that have a quality knob.
    var qualities: [String] { supportedParameters?["quality"]?.values ?? [] }
    var supportsTransparency: Bool { supportedParameters?["background"]?.values?.contains("transparent") ?? false }
    /// Sends partial renders while it works.
    var streams: Bool { supportsStreaming ?? false }
}

/// `/models/{id}/endpoints`: every provider endpoint for a chat model, one per tier it sells.
struct ModelEndpoints: Decodable, Sendable {
    var data: Payload

    struct Payload: Decodable, Sendable {
        var endpoints: [Endpoint]
    }

    struct Endpoint: Decodable, Sendable {
        /// "Relace | z-ai/glm-5.3-flash-20260826": host, then the model's canonical slug.
        var name: String?
        var providerName: String?
        var tag: String?
        var pricing: ORModel.Pricing?
        var serviceTier: String?
        var quantization: String?
        var uptime: Double?
        private var throughputMetric: Metric?
        private var latencyMetric: Metric?
        var throughput: Double? { throughputMetric?.value }
        var latency: Double? { latencyMetric?.value }

        enum CodingKeys: String, CodingKey {
            case name, pricing, quantization, tag
            case providerName = "provider_name"
            case serviceTier = "service_tier"
            case uptime = "uptime_last_30m"
            case throughputMetric = "throughput_last_30m"
            case latencyMetric = "latency_last_30m"
        }

        /// Current responses use numbers or null; percentile-shaped responses use their p50.
        struct Metric: Decodable, Sendable {
            var value: Double?

            init(from decoder: Decoder) throws {
                if let c = try? decoder.singleValueContainer(), let number = try? c.decode(Double.self) {
                    value = number
                    return
                }
                let c = try? decoder.container(keyedBy: CodingKeys.self)
                value = try c?.decodeIfPresent(FlexibleDouble.self, forKey: .p50)?.value
            }

            private enum CodingKeys: String, CodingKey { case p50 }
        }
    }

    /// The model's canonical slug, which OpenRouter's frontend stats are keyed by.
    var permaslug: String? {
        data.endpoints.lazy.compactMap { $0.name?.components(separatedBy: " | ").last }.first
    }

    /// Every endpoint with a usable token price, normalized to USD per million tokens.
    var infos: [EndpointInfo] {
        data.endpoints.compactMap { e in
            guard let tier = ServiceTier(rawValue: e.serviceTier ?? "standard"),
                  let p = e.pricing?.prompt?.value, let c = e.pricing?.completion?.value else { return nil }
            let fallback = e.providerName?.lowercased().replacingOccurrences(of: " ", with: "") ?? "unknown"
            let tag = e.tag?.isEmpty == false ? e.tag! : fallback
            let slug = tag.split(separator: "/").first.map(String.init) ?? fallback
            return EndpointInfo(slug: slug, name: e.providerName ?? slug, tag: tag, tier: tier,
                                prompt: p * 1_000_000, completion: c * 1_000_000,
                                quant: e.quantization?.lowercased() ?? "unknown",
                                tps: e.throughput, latency: e.latency, uptime: e.uptime)
        }
    }

    /// The cheapest price for each tier on offer.
    var tierPrices: [ServiceTier: TierPrice] {
        var result: [ServiceTier: TierPrice] = [:]
        for e in infos {
            let price = TierPrice(prompt: e.prompt, completion: e.completion)
            if let old = result[e.tier], old.prompt + old.completion <= price.prompt + price.completion { continue }
            result[e.tier] = price
        }
        return result
    }
}

struct ImageEndpoints: Decodable, Sendable {
    var id: String
    var endpoints: [Endpoint]

    struct Endpoint: Decodable, Sendable {
        var providerName: String?
        var pricing: [PriceItem]?
        enum CodingKeys: String, CodingKey {
            case pricing
            case providerName = "provider_name"
        }
    }

    struct PriceItem: Decodable, Sendable {
        var billable: String?
        var unit: String?
        var costUSD: Double?
        enum CodingKeys: String, CodingKey {
            case billable, unit
            case costUSD = "cost_usd"
        }
    }

    /// Rough per-image estimate. Token-priced models are assumed ~1300 output tokens (≈1K image).
    var estimatedCostPerImage: Double? {
        let prices = endpoints.compactMap { e -> Double? in
            guard let item = e.pricing?.first(where: { $0.billable == "output_image" }), let cost = item.costUSD else { return nil }
            switch item.unit {
            case "image": return cost
            case "megapixel": return cost * 1.05
            case "token": return cost * 1300
            default: return cost
            }
        }
        return prices.min()
    }

    /// Billed by output token, so `estimatedCostPerImage` is a guess at the token count.
    var isTokenPriced: Bool {
        let units = endpoints.compactMap { $0.pricing?.first(where: { $0.billable == "output_image" })?.unit }
        return !units.isEmpty && units.allSatisfy { $0 == "token" }
    }
}

// MARK: - Images (/images)

struct ImageGenerationRequest: Encodable, Sendable {
    var model: String
    var prompt: String
    var aspectRatio: String?
    var resolution: String?
    var n: Int?
    var inputReferences: [JSONValue]?
    var quality: String?
    var background: String?
    var stream: Bool?

    enum CodingKeys: String, CodingKey {
        case model, prompt, resolution, n, quality, background, stream
        case aspectRatio = "aspect_ratio"
        case inputReferences = "input_references"
    }
}

/// One `data:` line of a streamed `/images` response: a partial render, the finished image, or an error.
struct ImageStreamEvent: Decodable, Sendable {
    var type: String
    var b64JSON: String?
    var mediaType: String?
    var usage: Usage?
    var error: APIErrorBody?

    enum CodingKeys: String, CodingKey {
        case type, usage, error
        case b64JSON = "b64_json"
        case mediaType = "media_type"
    }
}

struct ImageGenerationResponse: Decodable, Sendable {
    var data: [Item]
    var usage: Usage?

    struct Item: Decodable, Sendable {
        var b64JSON: String?
        var url: String?
        var mediaType: String?
        enum CodingKeys: String, CodingKey {
            case url
            case b64JSON = "b64_json"
            case mediaType = "media_type"
        }
    }
}

// MARK: - Speech (/audio/speech)

struct SpeechRequest: Encodable, Sendable {
    var model: String
    var input: String
    var voice: String?
    var instructions: String?
    var responseFormat: String = "mp3"
    var speed: Double?

    enum CodingKeys: String, CodingKey {
        case model, input, voice, instructions, speed
        case responseFormat = "response_format"
    }

    /// The format a provider insists on, from errors like
    /// `Gemini TTS only supports response_format="pcm". Got "mp3".`
    static func requiredFormat(in message: String) -> String? {
        guard let match = message.firstMatch(of: /only supports response_format="(\w+)"/) else { return nil }
        return String(match.1)
    }
}

/// Raw PCM speech (16-bit little-endian) wrapped in a WAV header, so players can open it.
enum WAV {
    /// The sample rate a "audio/pcm;rate=24000" content type names; Gemini's 24 kHz otherwise.
    static func sampleRate(contentType: String?) -> Int {
        guard let contentType, let match = contentType.firstMatch(of: /rate=(\d+)/), let rate = Int(match.1) else { return 24_000 }
        return rate
    }

    static func wrap(pcm: Data, sampleRate: Int, channels: Int = 1, bitsPerSample: Int = 16) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let byteRate = sampleRate * channels * bitsPerSample / 8
        var header = Data("RIFF".utf8)
        header += le(UInt32(36 + pcm.count))
        header += Data("WAVEfmt ".utf8)
        header += le(UInt32(16))              // fmt chunk size
        header += le(UInt16(1))               // PCM
        header += le(UInt16(channels))
        header += le(UInt32(sampleRate))
        header += le(UInt32(byteRate))
        header += le(UInt16(channels * bitsPerSample / 8))
        header += le(UInt16(bitsPerSample))
        header += Data("data".utf8)
        header += le(UInt32(pcm.count))
        return header + pcm
    }
}

// MARK: - Video (/videos)

struct VideoModelInfo: Decodable, Hashable, Sendable, Identifiable {
    var id: String
    var canonicalSlug: String?
    var name: String
    var description: String?
    var supportedResolutions: [String]?
    var supportedAspectRatios: [String]?
    var supportedDurations: [Int]?
    var supportedFrameImages: [String]?
    var generateAudio: Bool?
    var pricingSkus: [String: String]?
    var created: Double?

    enum CodingKeys: String, CodingKey {
        case id, name, description, created
        case canonicalSlug = "canonical_slug"
        case supportedResolutions = "supported_resolutions"
        case supportedAspectRatios = "supported_aspect_ratios"
        case supportedDurations = "supported_durations"
        case supportedFrameImages = "supported_frame_images"
        case generateAudio = "generate_audio"
        case pricingSkus = "pricing_skus"
    }

    var shortName: String {
        if let r = name.range(of: ": ") { return String(name[r.upperBound...]) }
        return name
    }
    var supportsFirstFrame: Bool { supportedFrameImages?.contains("first_frame") ?? false }
    /// Edit, upscale and restyle models take a video in and list neither resolutions nor frames.
    var needsVideoInput: Bool { (supportedResolutions ?? []).isEmpty && (supportedFrameImages ?? []).isEmpty }

    /// Best-effort cost estimate from the SKU map (formats vary per provider).
    func estimatedCost(seconds: Int, resolution: String?, audio: Bool) -> Double? {
        guard let skus = pricingSkus, !skus.isEmpty else { return nil }
        let res = (resolution ?? "").lowercased()
        func value(_ key: String) -> Double? { skus[key].flatMap(Double.init) }
        // Prefer keys mentioning seconds and the chosen resolution / audio mode.
        let secondKeys = skus.keys.filter { $0.contains("second") }
        if !secondKeys.isEmpty {
            func score(_ k: String) -> Int {
                var s = 0
                if !res.isEmpty, k.contains(res) { s += 4 }
                if audio, k.contains("with_audio") { s += 2 }
                if !audio, k.contains("without_audio") { s += 2 }
                if k.contains("reference") || k.contains("input") { s -= 5 }
                // Penalize resolution-specific keys that don't match.
                for r in ["480p", "720p", "768p", "1080p", "2k", "4k"] where r != res && k.contains(r) { s -= 3 }
                return s
            }
            if let best = secondKeys.max(by: { score($0) < score($1) }), var per = value(best) {
                if best.hasPrefix("cents") { per /= 100 }
                return per * Double(seconds)
            }
        }
        if let generate = value("generate") { return generate }
        // Token-priced (Seedance): about width × height × 24 fps / 1024 tokens per second.
        if let perToken = value(audio ? "video_tokens" : "video_tokens_without_audio") ?? value("video_tokens") {
            let pixels: Double = switch res {
            case "480p": 854 * 480
            case "1080p": 1920 * 1080
            case "4k": 3840 * 2160
            default: 1280 * 720
            }
            return perToken * pixels * 24 / 1024 * Double(seconds)
        }
        return nil
    }
}

struct VideoGenerationRequest: Encodable, Sendable {
    var model: String
    var prompt: String
    var duration: Int?
    var resolution: String?
    var aspectRatio: String?
    var generateAudio: Bool?
    var frameImages: [JSONValue]?

    enum CodingKeys: String, CodingKey {
        case model, prompt, duration, resolution
        case aspectRatio = "aspect_ratio"
        case generateAudio = "generate_audio"
        case frameImages = "frame_images"
    }
}

struct VideoJob: Decodable, Sendable {
    var id: String
    var pollingURL: String?
    var status: String
    var urls: [String]?
    var unsignedURLs: [String]?
    var error: String?
    var usage: Usage?

    enum CodingKeys: String, CodingKey {
        case id, status, urls, error, usage
        case pollingURL = "polling_url"
        case unsignedURLs = "unsigned_urls"
    }

    var isTerminal: Bool { ["completed", "failed", "cancelled", "expired"].contains(status) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        pollingURL = try c.decodeIfPresent(String.self, forKey: .pollingURL)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        urls = try c.decodeIfPresent([String].self, forKey: .urls)
        unsignedURLs = try c.decodeIfPresent([String].self, forKey: .unsignedURLs)
        usage = try c.decodeIfPresent(Usage.self, forKey: .usage)
        // `error` is documented as a string but tolerate objects.
        if let s = try? c.decodeIfPresent(String.self, forKey: .error) { error = s }
        else if let o = try? c.decodeIfPresent(APIErrorBody.self, forKey: .error) { error = o.message }
        else { error = nil }
    }
}

// MARK: - Account

struct KeyInfo: Decodable, Sendable, Hashable {
    var label: String?
    var limit: Double?
    var limitRemaining: Double?
    var limitReset: String?
    var usage: Double?
    var usageDaily: Double?
    var usageWeekly: Double?
    var usageMonthly: Double?
    var isFreeTier: Bool?

    enum CodingKeys: String, CodingKey {
        case label, limit, usage
        case limitRemaining = "limit_remaining"
        case limitReset = "limit_reset"
        case usageDaily = "usage_daily"
        case usageWeekly = "usage_weekly"
        case usageMonthly = "usage_monthly"
        case isFreeTier = "is_free_tier"
    }
}

/// Per-endpoint speed from OpenRouter's unofficial frontend API, the numbers its Providers table
/// shows: p50 over the last 30 minutes. The public endpoints API leaves these null.
struct EndpointStatsList: Decodable, Sendable {
    var data: [Row]

    struct Row: Decodable, Sendable {
        /// The endpoint tag, as in the public API ("wafer/us").
        var providerSlug: String?
        var stats: Stats?

        struct Stats: Decodable, Sendable {
            var p50Latency: FlexibleDouble?
            var p50Throughput: FlexibleDouble?

            enum CodingKeys: String, CodingKey {
                case p50Latency = "p50_latency"
                case p50Throughput = "p50_throughput"
            }
        }

        enum CodingKeys: String, CodingKey {
            case providerSlug = "provider_slug"
            case stats
        }
    }

    /// Tag to tok/s and seconds to first token (the API reports milliseconds).
    var byTag: [String: (tps: Double?, latency: Double?)] {
        var result: [String: (tps: Double?, latency: Double?)] = [:]
        for row in data {
            guard let tag = row.providerSlug, let stats = row.stats else { continue }
            result[tag] = (stats.p50Throughput?.value, stats.p50Latency?.value.map { $0 / 1000 })
        }
        return result
    }
}

struct DataEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    var data: T
}

struct CreditsInfo: Decodable, Sendable, Hashable {
    var totalCredits: Double
    var totalUsage: Double
    var balance: Double { totalCredits - totalUsage }

    enum CodingKeys: String, CodingKey {
        case totalCredits = "total_credits"
        case totalUsage = "total_usage"
    }
}

struct GenerationStats: Decodable, Sendable, Hashable {
    var id: String?
    var model: String?
    var providerName: String?
    var totalCost: Double?
    var latency: Double?
    var generationTime: Double?
    var tokensPrompt: Int?
    var tokensCompletion: Int?
    var nativeTokensCompletion: Int?
    var nativeTokensReasoning: Int?
    var nativeTokensCached: Int?

    enum CodingKeys: String, CodingKey {
        case id, model, latency
        case providerName = "provider_name"
        case totalCost = "total_cost"
        case generationTime = "generation_time"
        case tokensPrompt = "tokens_prompt"
        case tokensCompletion = "tokens_completion"
        case nativeTokensCompletion = "native_tokens_completion"
        case nativeTokensReasoning = "native_tokens_reasoning"
        case nativeTokensCached = "native_tokens_cached"
    }
}

struct OAuthKeyResponse: Decodable, Sendable {
    var key: String
    var userID: String?
    enum CodingKeys: String, CodingKey {
        case key
        case userID = "user_id"
    }
}
