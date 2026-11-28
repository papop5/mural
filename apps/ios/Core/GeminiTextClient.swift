import Foundation

/// Minimal Flash-Lite text provider. Use through an existing consent gate;
/// never silently fall back to a billable API or send user data before consent.
@MainActor public final class GeminiTextClient {
    public struct Usage: Equatable { public let inputTokens: Int; public let outputTokens: Int }
    public struct Result { public let text: String; public let usage: Usage }
    public enum Failure: LocalizedError {
        case missingOutput, searchUnsupported
        public var errorDescription: String? {
            switch self {
            case .missingOutput: "Gemini did not return text."
            case .searchUnsupported: "Web-grounded search is not enabled for Gemini in Mural."
            }
        }
    }
    public typealias Proxy = @MainActor ([String: Any]) async throws -> [String: Any]
    private let proxy: Proxy
    public init(proxy: @escaping Proxy) { self.proxy = proxy }

    public func generate(instructions: String, input: String, schema: [String: Any]? = nil,
                  search: Bool = false) async throws -> Result {
        guard !search else { throw Failure.searchUnsupported }
        try Task.checkCancellation()
        var body: [String: Any] = ["instructions": instructions, "input": input]
        if let schema { body["schema"] = schema }
        let root = try await proxy(body)
        try Task.checkCancellation()
        let candidates = root["candidates"] as? [[String: Any]] ?? []
        guard candidates.first?["finishReason"] as? String == "STOP" else { throw Failure.missingOutput }
        let parts = (candidates.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw Failure.missingOutput }
        let metadata = root["usageMetadata"] as? [String: Any] ?? [:]
        return Result(text: text, usage: Usage(
            inputTokens: metadata["promptTokenCount"] as? Int ?? 0,
            outputTokens: metadata["candidatesTokenCount"] as? Int ?? 0
        ))
    }
}
