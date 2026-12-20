import SwiftUI

struct MessageDetailsView: View {
    let messageID: UUID
    @Environment(ChatEngine.self) private var engine
    @Environment(ModelCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var stats: GenerationStats?

    var body: some View {
        NavigationStack {
            List {
                if let m = engine.message(id: messageID) {
                    let usage = m.usage
                    Section("Model") {
                        row("Model", catalog.displayName(m.modelID ?? ""), style: .name)
                        row("Model id", m.modelID ?? "–", style: .id)
                        row("Provider", stats?.providerName ?? m.provider ?? "–", style: .name)
                        if m.serviceTier != nil { row("Tier", ServiceTier(response: m.serviceTier).title, style: .name) }
                    }
                    Section("Cost") {
                        row("This reply", Money.format(m.cost))
                        if let conv = m.conversation { row("Whole chat", Money.format(conv.totalCost)) }
                        // Not for the web search tool's wrapper record, which bills nothing itself (see OpenRouter timing).
                        if let stats, let total = stats.totalCost, (stats.nativeTokensCompletion ?? stats.tokensCompletion ?? 0) > 0 {
                            row("OpenRouter billed", Money.format(total))
                        }
                    }
                    Section("Tokens") {
                        row("Input", "\(usage?.promptTokens ?? 0)")
                        row("Cached input", "\(usage?.cachedTokens ?? 0)")
                        row("Output", "\(usage?.completionTokens ?? 0)")
                        row("Reasoning", "\(usage?.reasoningTokens ?? 0)")
                    }
                    if let searches = usage?.webSearches, searches > 0 {
                        Section("Web search") {
                            row("Searches", "\(searches)")
                            if let config = m.searchConfig {
                                row("Engine", "\(config.engine.title) · \(config.depth.title)", style: .name)
                                if let each = config.estimatedCostPerSearch(model: catalog.model(m.modelID ?? "")) {
                                    row("Search cost", "≈\(SearchPrices.format(each * Double(searches)))")
                                }
                            }
                        }
                    }
                    Section("Speed") {
                        if let first = m.firstDeltaLatency { row("First token", String(format: "%.2fs", first)) }
                        if let latency = m.latency { row("First answer token", String(format: "%.2fs", latency)) }
                        if let duration = m.duration { row("Total time", String(format: "%.2fs", duration)) }
                        if let speed = ModelSpeed.effectiveSpeed(m) { row("Effective speed", tokensPerSecond(speed)) }
                        let stream = ModelSpeed.streamSpeed(m)
                        if let stream { row("Stream speed", tokensPerSecond(stream)) }
                        // Same as stream speed when there was no thinking, so only shown then or for older replies.
                        if let speed = ModelSpeed.tokensPerSecond(m), stream == nil || (usage?.reasoningTokens ?? 0) > 0 {
                            row("Answer speed", tokensPerSecond(speed))
                        }
                    }
                    // OpenRouter's own clock: from when it got the request, so no network on either end. A reply
                    // that carried the web search tool gets the id of a wrapper with no tokens and a 1 ms latency,
                    // whose timings say nothing about the model, so it's left out.
                    if let stats, let latency = stats.latency, let generation = stats.generationTime,
                       let out = stats.nativeTokensCompletion ?? stats.tokensCompletion, out > 0 {
                        Section("OpenRouter timing") {
                            row("First token", String(format: "%.2fs", latency / 1000))
                            row("Generating", String(format: "%.2fs", generation / 1000))
                            if latency + generation > 50 { row("Effective speed", tokensPerSecond(Double(out) / ((latency + generation) / 1000))) }
                            if generation > 50 { row("Stream speed", tokensPerSecond(Double(out) / (generation / 1000))) }
                        }
                    }
                    if let id = m.generationID {
                        Section("Generation") {
                            row("Id", id, style: .id)
                            Link("Open in OpenRouter activity", destination: URL(string: "https://openrouter.ai/activity")!)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Details")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { dismiss() } label: { Image(systemName: "xmark") } } }
            .macSheetBar("Details") {
                EmptyView()
            } trailing: {
                Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
            }
            .task {
                if let id = engine.message(id: messageID)?.generationID {
                    stats = try? await engine.client.generation(id: id)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func tokensPerSecond(_ speed: Double) -> String { String(format: "%.0f tokens/s", speed) }

    /// Names read in the body font; numbers and ids in the readout font, like everywhere else.
    private enum RowStyle { case name, number, id }

    private func row(_ label: String, _ value: String, style: RowStyle = .number) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(style == .name ? .body : style == .id ? .readout(.caption) : .readout(.subheadline))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
                .lineLimit(1)
        }
    }
}
