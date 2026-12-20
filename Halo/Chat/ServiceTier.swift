import Foundation

/// Fast is stored and reported under OpenRouter's canonical name, "priority".
enum ServiceTier: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard, flex, priority, ultrafast

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .flex: return "Flex"
        case .priority: return "Fast"
        case .ultrafast: return "Ultrafast"
        }
    }

    var blurb: String {
        switch self {
        case .standard: return "Normal speed and price"
        case .flex: return "Cheaper, but slower and can fail when busy"
        case .priority: return "Faster, costs more"
        case .ultrafast: return "Tries Ultrafast first, then Fast and Standard"
        }
    }

    /// One line for the model menu's header: tier, price and the trade-off in a word.
    func menuTitle(_ price: TierPrice?) -> String {
        let note: String? = switch self {
        case .standard, .priority, .ultrafast: nil
        case .flex: "slower"
        }
        return ([title, price?.label, note].compactMap { $0 }).joined(separator: " · ")
    }

    /// The tier's icon in the model menu's palette.
    var icon: String { symbol ?? "gauge.with.dots.needle.50percent" }

    /// Marks a price that isn't Standard.
    var symbol: String? {
        switch self {
        case .standard: return nil
        case .flex: return "tortoise"
        case .priority: return "hare"
        case .ultrafast: return "bolt.fill"
        }
    }

    /// Omitting the tier can let OpenRouter include Fast endpoints in Standard routing.
    var requestValue: String { self == .standard ? "default" : rawValue }

    /// Match OpenRouter's first available tier for provider ordering and price estimates.
    func resolved(in prices: [ServiceTier: TierPrice]?) -> ServiceTier {
        if prices?[self] != nil { return self }
        if self == .ultrafast, prices?[.priority] != nil { return .priority }
        return .standard
    }

    init(response value: String?) {
        self = value.flatMap(ServiceTier.init(rawValue:)) ?? .standard
    }
}

/// A tier's price, USD per million tokens.
struct TierPrice: Codable, Hashable, Sendable {
    var prompt: Double
    var completion: Double

    var label: String { "\(Money.perMillion(prompt)) / \(Money.perMillion(completion))" }
}
