import Foundation

/// A model the Ask panel can use. The thread stays the same; only its model changes.
public struct AskModel: Hashable, Sendable, Identifiable {
    public let name: String
    /// T3 Code's provider instance, such as `claudeAgent`.
    public let provider: String
    public let slug: String
    /// Quick questions want the least thinking a model offers.
    public let option: String

    public var id: String { "\(provider)/\(slug)" }

    public static let all: [AskModel] = [
        AskModel(name: "Gemini Helium", provider: "antigravity", slug: "gemini-helium", option: "thought_level=low"),
        AskModel(name: "Gemini Neon", provider: "antigravity", slug: "gemini-4-neon", option: "thought_level=low"),
        AskModel(name: "Claude Haiku 5.5", provider: "claudeAgent", slug: "claude-haiku-5-5", option: "effort=low"),
        AskModel(name: "Claude Sonnet 5.6", provider: "claudeAgent", slug: "claude-sonnet-5-6", option: "effort=low"),
        AskModel(name: "Claude Opus 5.6", provider: "claudeAgent", slug: "claude-opus-5-6", option: "effort=low"),
        AskModel(name: "GPT-6-Luna", provider: "codex", slug: "gpt-6-luna", option: "reasoningEffort=low"),
    ]

    public static let `default` = all[0]

    private struct ProviderCache: Decodable {
        struct Model: Decodable { let slug: String }
        let enabled: Bool?
        let status: String?
        let models: [Model]?
    }

    /// The models T3 Code last reported as ready. A provider it has no readable record of is kept,
    /// because a wrong guess there would hide a working model.
    public static func available(in cachesDir: URL) -> [AskModel] {
        let usable = all.filter { model in
            let file = cachesDir.appendingPathComponent("\(model.provider).json")
            guard let data = try? Data(contentsOf: file),
                  let cache = try? JSONDecoder().decode(ProviderCache.self, from: data) else { return true }
            if cache.enabled == false || (cache.status ?? "ready") != "ready" { return false }
            return cache.models?.contains { $0.slug == model.slug } ?? true
        }
        return usable.isEmpty ? all : usable
    }

    /// The neighbour `step` places away in `models`, wrapping around.
    public static func neighbour(of model: AskModel, step: Int, in models: [AskModel]) -> AskModel {
        guard !models.isEmpty else { return model }
        guard let index = models.firstIndex(of: model) else { return models[0] }
        let count = models.count
        return models[((index + step) % count + count) % count]
    }
}
