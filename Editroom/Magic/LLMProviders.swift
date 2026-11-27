import Foundation

/// One AI endpoint the user registered: an OpenAI-compatible server (llama.cpp's, vLLM, a home-grown
/// one) that answers `GET <base>/models` the way OpenAI does. Just a name, where it lives, and a key.
///
/// Registered endpoints are kept in `UserDefaults` as one JSON blob (key `llmProviders`). This is a
/// registry and a reachability check only: Magic still makes its edits through the Claude or ChatGPT
/// app, and picks these up when it runs local models itself.
struct LLMProvider: Codable, Identifiable, Equatable {
    var id = UUID()
    /// What the user calls it, shown in the list ("Home server", "Office vLLM"…).
    var name: String
    /// `http://localhost:8080/v1` — the part before `/models`, the way OpenAI clients name it.
    var baseURL: String
    /// Sent as `Authorization: Bearer …` when set. Servers on this Mac usually leave it empty.
    /// Kept with the other Editroom settings (plain text in `UserDefaults`); a machine-wide
    /// secret store is a later call, the same as for every other setting here.
    var apiKey: String = ""

    /// `<base>/models`, slashes trimmed so `…:8080`, `…:8080/` and `…:8080/v1` all answer.
    var modelsURL: URL? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/models")
    }
}

/// The list of registered endpoints, and the check of whether each one answers.
@MainActor final class LLMProviderStore: ObservableObject {
    static let shared = LLMProviderStore()

    @Published var providers: [LLMProvider] = [] {
        didSet { persist() }
    }

    /// One endpoint's answer to being tried.
    enum Outcome: Equatable {
        /// Reachable; the names it listed (possibly none — reached, but lists nothing).
        case reachable([String])
        /// Not reachable, or refused: why, in one line for the row.
        case failed(String)
    }

    private static let key = "llmProviders"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([LLMProvider].self, from: data) {
            providers = saved
        }
    }

    func add(_ provider: LLMProvider) {
        providers.append(provider)
    }

    func update(_ provider: LLMProvider) {
        guard let i = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        providers[i] = provider
    }

    func remove(_ provider: LLMProvider) {
        providers.removeAll { $0.id == provider.id }
    }

    /// Ask the endpoint for its models, the OpenAI way. Never throws: the reason it didn't work
    /// comes back as `Outcome.failed`, ready to show in the row.
    func test(_ provider: LLMProvider) async -> Outcome {
        guard let url = provider.modelsURL else { return .failed("No server address yet.") }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "accept")
        if !provider.apiKey.isEmpty {
            request.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("The server did not answer in HTTP.") }
            guard (200..<300).contains(http.statusCode) else {
                return .failed(http.statusCode == 401 || http.statusCode == 403
                               ? "The key was refused (HTTP \(http.statusCode))."
                               : "The server replied HTTP \(http.statusCode).")
            }
            // The OpenAI shape is {"data": [{"id": "model-name"}, …]}; a plain {"models": ["name", …]}
            // is what some local servers answer instead, so take either.
            struct Entry: Decodable { let id: String? }
            struct OpenAI: Decodable { let data: [Entry]? }
            if let decoded = try? JSONDecoder().decode(OpenAI.self, from: data), let entries = decoded.data {
                return .reachable(entries.compactMap { $0.id }.filter { !$0.isEmpty })
            }
            struct Plain: Decodable { let models: [String]? }
            if let decoded = try? JSONDecoder().decode(Plain.self, from: data), let names = decoded.models {
                return .reachable(names)
            }
            return .failed("It answered, but not as a list of models.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(providers) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
