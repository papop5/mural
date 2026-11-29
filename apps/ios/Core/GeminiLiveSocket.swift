import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Network layer only; intentionally does not import UIKit or touch Mural's existing UI.
/// A trusted token issuer must supply an ephemeral Gemini Live token. Never put a
/// long-lived Google developer API key into the distributed application bundle.
@MainActor public final class GeminiLiveSocket {
    enum SocketError: LocalizedError {
        case alreadyConnected, notConnected, invalidToken, closed, frameTooLarge
        var errorDescription: String? {
            switch self {
            case .alreadyConnected: "Gemini is already connected."
            case .notConnected: "Gemini is not connected."
            case .invalidToken: "The Gemini session token was missing or invalid."
            case .closed: "The Gemini connection closed."
            case .frameTooLarge: "The Gemini message was too large."
            }
        }
    }
    public enum Authentication { case ephemeralToken, apiKey }
    public typealias TokenIssuer = @Sendable () async throws -> String
    public var onEvent: ((GeminiLiveProtocol.Event) -> Void)?
    public var onFailure: ((String) -> Void)?
    private let tokenIssuer: TokenIssuer
    private let authentication: Authentication
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var receiving: Task<Void, Never>?
    private var connectionID = UUID()
    private var connecting = false
    private(set) var connected = false
    public private(set) var ready = false
    private(set) var resumptionHandle: String?

    public init(tokenIssuer: @escaping TokenIssuer, authentication: Authentication = .ephemeralToken,
                session: URLSession = .shared) {
        self.tokenIssuer = tokenIssuer
        self.authentication = authentication
        self.session = session
    }

    public func connect(model: String, instructions: String, voice: String? = nil) async throws {
        guard socket == nil, !connecting else { throw SocketError.alreadyConnected }
        connecting = true
        let id = UUID()
        connectionID = id
        defer { if connectionID == id { connecting = false } }
        let credential = try await tokenIssuer()
        try Task.checkCancellation()
        guard connectionID == id else { throw CancellationError() }
        guard !credential.isEmpty, credential.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw SocketError.invalidToken
        }
        let setup = try GeminiLiveProtocol.setup(model: model, instructions: instructions, voice: voice)
        // Personal mode uses the documented standard endpoint; ephemeral mode remains available.
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "generativelanguage.googleapis.com"
        switch authentication {
        case .apiKey:
            components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
            components.queryItems = [URLQueryItem(name: "key", value: credential)]
        case .ephemeralToken:
            components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained"
            components.queryItems = [URLQueryItem(name: "access_token", value: credential)]
        }
        guard let url = components.url else { throw SocketError.invalidToken }
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 4_194_304
        socket = task
        ready = false
        connected = false
        task.resume()
        do {
            // The first application-level frame MUST be setup.
            try await task.send(.string(String(decoding: setup, as: UTF8.self)))
            try Task.checkCancellation()
            guard connectionID == id else { throw CancellationError() }
            connected = true
            receiving = Task { [weak self] in await self?.receiveLoop(task, id: id) }
        } catch {
            if connectionID == id { disconnect() }
            throw error
        }
    }

    public func sendAudio(_ pcm16kMono: Data) async throws {
        guard ready, let socket else { throw SocketError.notConnected }
        try await socket.send(.string(String(decoding: GeminiLiveProtocol.audioChunk(pcm16kMono), as: UTF8.self)))
    }
    public func sendText(_ text: String) async throws {
        guard ready, let socket else { throw SocketError.notConnected }
        try await socket.send(.string(String(decoding: GeminiLiveProtocol.text(text), as: UTF8.self)))
    }
    public func endAudioStream() async throws {
        guard ready, let socket else { throw SocketError.notConnected }
        try await socket.send(.string(String(decoding: GeminiLiveProtocol.audioStreamEnd(), as: UTF8.self)))
    }
    public func disconnect() {
        connectionID = UUID(); connecting = false
        receiving?.cancel(); receiving = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil; connected = false; ready = false; resumptionHandle = nil
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask, id: UUID) async {
        do {
            while !Task.isCancelled, connectionID == id {
                let frame = try await task.receive()
                let payload: Data
                switch frame {
                case .data(let bytes): payload = bytes
                case .string(let text): payload = Data(text.utf8)
                @unknown default: continue
                }
                guard payload.count <= 4_194_304 else { throw SocketError.frameTooLarge }
                for event in try GeminiLiveProtocol.decode(payload) {
                    guard connectionID == id else { return }
                    switch event {
                    case .setupComplete: ready = true
                    case .sessionResumptionToken(let token): resumptionHandle = token
                    default: break
                    }
                    onEvent?(event)
                }
            }
        } catch {
            guard connectionID == id, !Task.isCancelled else { return }
            task.cancel(with: .goingAway, reason: nil)
            connected = false; ready = false; socket = nil
            // Do not include the URL/token or raw provider response in an error.
            onFailure?("Gemini Live disconnected. Start a new conversation.")
        }
    }
}
