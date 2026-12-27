import Foundation

/// 探测本机回环地址上运行的 Ollama 或 LM Studio 服务及已安装模型列表。
///
/// 仅访问 `127.0.0.1` 的固定端口（11434 / 1234），不发送任何活动记录或凭据。
public enum LocalModelDiscovery {
    public struct Service: Codable, Sendable, Equatable, Identifiable {
        public var id: String { provider }
        public var provider: String
        public var baseURL: URL
        public var models: [String]
        public var requiresAPIKey: Bool

        public init(provider: String, baseURL: URL, models: [String], requiresAPIKey: Bool = false) {
            self.provider = provider
            self.baseURL = baseURL
            self.models = models
            self.requiresAPIKey = requiresAPIKey
        }
    }

    private struct OllamaTagsResponse: Decodable {
        struct Model: Decodable { var name: String }
        var models: [Model]
    }

    private struct OpenAIModelsResponse: Decodable {
        struct Entry: Decodable { var id: String }
        var data: [Entry]
    }

    public static func discover(
        timeout: TimeInterval = 1.5,
        session: URLSession? = nil
    ) async -> [Service] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let network = session ?? URLSession(configuration: config)
        defer { if session == nil { network.finishTasksAndInvalidate() } }

        var services: [Service] = []
        if let ollama = await probeOllama(session: network, timeout: timeout) {
            services.append(ollama)
        }
        if let lmStudio = await probeLMStudio(session: network, timeout: timeout) {
            services.append(lmStudio)
        }
        return services
    }

    private static func probeOllama(session: URLSession, timeout: TimeInterval) async -> Service? {
        guard let tagsURL = URL(string: "http://127.0.0.1:11434/api/tags"),
              let openAIURL = URL(string: "http://127.0.0.1:11434/v1") else { return nil }
        var request = URLRequest(url: tagsURL, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(OllamaTagsResponse.self, from: data) else {
            return nil
        }
        let models = decoded.models.map(\.name).filter { !$0.isEmpty }.sorted()
        return Service(provider: "Ollama", baseURL: openAIURL, models: models)
    }

    private static func probeLMStudio(session: URLSession, timeout: TimeInterval) async -> Service? {
        guard let modelsURL = URL(string: "http://127.0.0.1:1234/v1/models"),
              let openAIURL = URL(string: "http://127.0.0.1:1234/v1") else { return nil }
        var request = URLRequest(url: modelsURL, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(OpenAIModelsResponse.self, from: data) else {
            return nil
        }
        let models = decoded.data.map(\.id).filter { !$0.isEmpty }.sorted()
        return Service(provider: "LM Studio", baseURL: openAIURL, models: models)
    }
}
