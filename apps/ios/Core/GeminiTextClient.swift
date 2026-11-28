import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Minimal Flash-Lite text provider. Use through an existing consent gate;
/// never silently fall back to a billable API or send user data before consent.
@MainActor final class GeminiTextClient {
    struct Usage: Equatable { let inputTokens: Int; let outputTokens: Int }
    struct Result { let text: String; let usage: Usage }
    enum Failure: LocalizedError {
        case invalidModel, http(Int), malformedResponse, missingOutput, searchUnsupported
        var errorDescription: String? {
            switch self {
            case .invalidModel: "Invalid Gemini text model."
            case .http(let status): "Gemini returned HTTP \(status)."
            case .malformedResponse: "Gemini returned an invalid response."
            case .missingOutput: "Gemini did not return text."
            case .searchUnsupported: "Web-grounded search is not enabled for Gemini in Mural."
            }
        }
    }
    typealias TokenProvider = @Sendable () async throws -> String
    private let tokenProvider: TokenProvider
    private let session: URLSession
    private let model: String
    init(model: String = "gemini-2.5-flash-lite", tokenProvider: @escaping TokenProvider,
         session: URLSession = .shared) throws {
        guard !model.isEmpty, model.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else {
            throw Failure.invalidModel
        }
        self.model = model; self.tokenProvider = tokenProvider; self.session = session
    }
    /// `tokenProvider` is expected to return a *Gemini developer API key* or a
    /// backend-issued proxy credential. Never check the former into source control.
    /// For production, prefer a trusted backend to avoid exposing a developer key.
    func generate(instructions: String, input: String, schema: [String: Any]? = nil,
                  search: Bool = false) async throws -> Result {
        guard !search else { throw Failure.searchUnsupported }
        let credential = try await tokenProvider()
        try Task.checkCancellation()
        guard !credential.isEmpty else { throw Failure.malformedResponse }
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 40
        var config: [String: Any] = ["maxOutputTokens": 2200]
        if let schema {
            config["responseMimeType"] = "application/json"
            config["responseJsonSchema"] = schema
        }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": [["role": "user", "parts": [["text": input]]]],
            "generationConfig": config
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw Failure.http(http.statusCode) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.malformedResponse
        }
        let candidates = root["candidates"] as? [[String: Any]] ?? []
        let parts = (candidates.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw Failure.missingOutput }
        let metadata = root["usageMetadata"] as? [String: Any] ?? [:]
        return Result(text: text, usage: Usage(
            inputTokens: metadata["promptTokenCount"] as? Int ?? 0,
            outputTokens: metadata["candidatesTokenCount"] as? Int ?? 0
        ))
    }
}
