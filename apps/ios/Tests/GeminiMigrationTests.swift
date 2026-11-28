import XCTest
@testable import MuralCore

final class GeminiMigrationTests: XCTestCase {
    func testSetupAndAudio() throws {
        let raw = try GeminiLiveProtocol.setup(model: "gemini-3.8-live", instructions: "Teach English", voice: "Puck")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let setup = try XCTUnwrap(root["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-3.8-live")
        XCTAssertEqual((setup["generationConfig"] as? [String: Any])?["responseModalities"] as? [String], ["AUDIO"])
        XCTAssertNotNil(setup["inputAudioTranscription"])
        XCTAssertNotNil(setup["outputAudioTranscription"])
        XCTAssertThrowsError(try GeminiLiveProtocol.setup(model: "models/", instructions: ""))
        XCTAssertThrowsError(try GeminiLiveProtocol.setup(model: "../bad", instructions: ""))
        XCTAssertThrowsError(try GeminiLiveProtocol.audioChunk(Data([1])))
        XCTAssertThrowsError(try GeminiLiveProtocol.audioChunk(Data()))
        let audio = try JSONSerialization.jsonObject(with: GeminiLiveProtocol.audioChunk(Data([0, 1]))) as? [String: Any]
        let realtime = try XCTUnwrap(audio?["realtimeInput"] as? [String: Any])
        XCTAssertEqual((realtime["audio"] as? [String: String])?["mimeType"], "audio/pcm;rate=16000")
        let end = try JSONSerialization.jsonObject(with: GeminiLiveProtocol.audioStreamEnd()) as? [String: Any]
        XCTAssertEqual((end?["realtimeInput"] as? [String: Bool])?["audioStreamEnd"], true)
    }

    func testTranscriptsAndInterruption() throws {
        let event = Data(#"{"setupComplete":{},"serverContent":{"interrupted":true,"inputTranscription":{"text":"hi"},"outputTranscription":{"text":"hello"},"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQIDBA=="}}]},"turnComplete":true}}"#.utf8)
        XCTAssertEqual(try GeminiLiveProtocol.decode(event), [.setupComplete, .interrupted, .userTranscript("hi"), .assistantTranscript("hello"), .audioPCM24k(Data([1,2,3,4])), .turnComplete])
    }

    func testMalformedProviderErrorAndAudio() throws {
        XCTAssertThrowsError(try GeminiLiveProtocol.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try GeminiLiveProtocol.decode(Data(#"{"error":{"code":403}}"#.utf8)))
        XCTAssertThrowsError(try GeminiLiveProtocol.decode(Data(#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQ=="}}]}}}"#.utf8)))
        XCTAssertEqual(try GeminiLiveProtocol.decode(Data(#"{"goAway":{},"sessionResumptionUpdate":{"newHandle":"test"}}"#.utf8)), [.goAway, .sessionResumptionToken("test")])
    }

    @MainActor func testClosedConnectionAndInvalidTokenWithoutNetwork() async throws {
        let socket = GeminiLiveSocket(tokenIssuer: { "" })
        do {
            try await socket.connect(model: "gemini-3.8-live", instructions: "")
            XCTFail("Invalid token accepted")
        } catch GeminiLiveSocket.SocketError.invalidToken {}
        do {
            try await socket.sendAudio(Data([0, 1]))
            XCTFail("Audio sent without setup")
        } catch GeminiLiveSocket.SocketError.notConnected {}
        XCTAssertFalse(socket.ready)
        socket.disconnect()
        XCTAssertFalse(socket.connected)
        do {
            try await socket.connect(model: "gemini-3.8-live", instructions: "")
            XCTFail("Invalid token accepted on retry")
        } catch GeminiLiveSocket.SocketError.invalidToken {}
    }

    @MainActor func testCancellationDuringTokenIssuance() async throws {
        let socket = GeminiLiveSocket(tokenIssuer: {
            try await Task.sleep(for: .seconds(30))
            return "not-a-real-token"
        })
        let attempt = Task { try await socket.connect(model: "gemini-3.8-live", instructions: "") }
        attempt.cancel()
        do {
            try await attempt.value
            XCTFail("Cancelled connection completed")
        } catch is CancellationError {}
        XCTAssertFalse(socket.connected)
        XCTAssertFalse(socket.ready)
        socket.disconnect()
    }

    @MainActor func testSearchFailsBeforeCredentialOrNetwork() async throws {
        let client = GeminiTextClient(proxy: { _ in throw CancellationError() })
        do {
            _ = try await client.generate(instructions: "", input: "", search: true)
            XCTFail("Search unexpectedly enabled")
        } catch GeminiTextClient.Failure.searchUnsupported {}
    }

    @MainActor func testFlashLiteProxyCarriesSchemaAndParsesAnswer() async throws {
        let client = GeminiTextClient { body in
            XCTAssertEqual(body["instructions"] as? String, "Translate")
            XCTAssertEqual(body["input"] as? String, "hola")
            XCTAssertEqual((body["schema"] as? [String: String])?["type"], "string")
            return [
                "candidates": [["finishReason": "STOP", "content": ["parts": [
                    ["thought": true, "text": "private"], ["text": "hello"]
                ]]]],
                "usageMetadata": ["promptTokenCount": 12, "candidatesTokenCount": 3]
            ]
        }
        let result = try await client.generate(instructions: "Translate", input: "hola", schema: ["type": "string"])
        XCTAssertEqual(result.text, "hello")
        XCTAssertEqual(result.usage, .init(inputTokens: 12, outputTokens: 3))
    }
}
