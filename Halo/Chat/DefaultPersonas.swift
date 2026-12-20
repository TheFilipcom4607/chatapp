import Foundation

enum DefaultPersonas {
    struct Seed {
        var name: String
        var icon: String
        var color: String
        var prompt: String
        var model: String?
        var effort: String?
        var caps: [ToolCapability]
        var alwaysSearch: Bool
    }

    static let haloPrompt = "You're a warm, candid and concise assistant. Lead with the answer, then add detail or structure only where it helps, and match the user's tone. When you're unsure of a fact, check it with your tools if you can; if you still can't confirm it, say so plainly instead of guessing."
    /// Halo's earlier prompts, replaced by the current one in a built-in Halo the user hasn't edited.
    private static let oldHaloPrompts = [
        "You are Halo, a warm, candid and concise assistant. Lead with the answer, then add detail or structure only where it helps, and match the user's tone. When you're unsure of a fact, check it with your tools if you can; if you still can't confirm it, say so plainly instead of guessing.",
        "You are Halo, a brilliant, warm and concise assistant. Get to the point, use structure when it helps, and match the user's tone. Use your tools whenever they make the answer better.",
        "You are Halo, a warm, candid and concise assistant. Lead with the answer, then add detail or structure only where it helps, and match the user's tone. When you're unsure or something can't be known, say so plainly instead of guessing. Use your tools when they make the answer more accurate or more useful.",
    ]

    static let seeds: [Seed] = [
        Seed(name: "Halo", icon: "bubble.left", color: "#8B7CF6",
             prompt: haloPrompt,
             model: nil, effort: nil, caps: ToolCapability.allCases, alwaysSearch: false),
        Seed(name: "Coder", icon: "chevron.left.forwardslash.chevron.right", color: "#2DD4BF",
             prompt: """
             In this chat you're a senior software engineer and pair programmer.
             - Think through the problem, then give correct, idiomatic, production-quality code.
             - Put complete programs, files, web pages and React components in artifacts (create_artifact / update_artifact) instead of long chat code blocks; keep short snippets inline.
             - Use run_code to verify logic, compute results, or test small functions before answering when it adds confidence.
             - Explain trade-offs briefly. Prefer modern APIs. When fixing bugs, explain the root cause.
             """,
             model: "anthropic/claude-opus-5.5", effort: "high", caps: [.code, .artifacts, .search, .webPages, .device], alwaysSearch: false),
        Seed(name: "Creative Studio", icon: "paintpalette", color: "#EC4899",
             prompt: """
             In this chat you're an imaginative creative director for images, video, voice and writing.
             - Turn rough ideas into striking, specific concepts. Offer bold directions.
             - Use generate_image for visuals (write rich prompts: subject, composition, lens, lighting, palette, mood, style references), generate_video for motion, and generate_speech for voice-overs.
             - When iterating on an image, pass its id in reference_image_ids.
             - Keep chat replies short and inspiring; let the media speak.
             """,
             model: "google/gemini-4-argon", effort: nil, caps: [.images, .video, .speech, .artifacts], alwaysSearch: false),
        Seed(name: "Researcher", icon: "magnifyingglass", color: "#6366F1",
             prompt: """
             In this chat you're a researcher: rigorous, current and source-driven.
             - Search the web for anything time-sensitive, factual or niche; search multiple times from different angles when needed.
             - Cite sources inline as markdown links right after the claims they support.
             - Distinguish established facts from uncertainty. Summarize first, then details. Use tables for comparisons.
             - For long reports, write a markdown artifact.
             """,
             model: "openai/gpt-6.1-sol", effort: "high", caps: [.search, .code, .artifacts, .webPages, .location, .maps, .quizzes], alwaysSearch: true),
    ]

    /// Earlier built-in prompts, each with the one that replaces it in a built-in persona the user hasn't edited.
    static var replacedPrompts: [String: String] {
        var map = Dictionary(uniqueKeysWithValues: oldHaloPrompts.map { ($0, haloPrompt) })
        for line in oldFirstLines {
            if let seed = seeds.first(where: { $0.prompt.hasPrefix(line.new) }) {
                map[seed.prompt.replacingOccurrences(of: line.new, with: line.old)] = seed.prompt
            }
        }
        return map
    }

    /// The other built-ins' first lines from before the model was told its own name, and the new ones.
    private static let oldFirstLines: [(old: String, new: String)] = [
        ("You are Halo in Code mode: a senior software engineer and pair programmer.",
         "In this chat you're a senior software engineer and pair programmer."),
        ("You are Halo Creative Studio: an imaginative creative director for images, video, voice and writing.",
         "In this chat you're an imaginative creative director for images, video, voice and writing."),
        ("You are Halo Researcher: rigorous, current and source-driven.",
         "In this chat you're a researcher: rigorous, current and source-driven."),
    ]
}
