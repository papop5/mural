import Foundation

/// A transport-neutral codec. No API keys, network calls, UI changes, or audio capture.
/// Intended to live alongside Mural's existing LiveTransport until the new provider
/// is explicitly selected and its native audio pipeline has been validated.
public enum GeminiLiveProtocol {
    enum Failure: Error, Equatable {
        case invalidMessage
        case invalidAudio
        case invalidModel
        case providerError
    }

    public enum Event: Equatable {
        case setupComplete
        case userTranscript(String)
        case assistantTranscript(String)
        case audioPCM24k(Data)
        case interrupted
        case turnComplete
        case goAway
        case sessionResumptionToken(String)
    }

    static func setup(model: String, instructions: String, voice: String? = nil) throws -> Data {
        let clean = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = clean.hasPrefix("models/") ? String(clean.dropFirst(7)) : clean
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else { throw Failure.invalidModel }
        var generation: [String: Any] = ["responseModalities": ["AUDIO"], "maxOutputTokens": 1024]
        if let voice, !voice.isEmpty {
            generation["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
        }
        let config: [String: Any] = [
            "model": clean.hasPrefix("models/") ? clean : "models/\(clean)",
            "generationConfig": generation,
            "systemInstruction": ["parts": [["text": instructions]]],
            "inputAudioTranscription": [:] as [String: String],
            "outputAudioTranscription": [:] as [String: String]
        ]
        return try JSONSerialization.data(withJSONObject: ["setup": config])
    }

    /// Expects signed, little-endian, 16-bit MONO PCM at exactly 16 kHz.
    /// This function does not convert audio captured by AVAudioEngine.
    static func audioChunk(_ pcm16k: Data) throws -> Data {
        guard !pcm16k.isEmpty, pcm16k.count.isMultiple(of: 2) else { throw Failure.invalidAudio }
        let payload: [String: Any] = ["realtimeInput": [
            "audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm16k.base64EncodedString()]
        ]]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    static func audioStreamEnd() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["realtimeInput": ["audioStreamEnd": true]])
    }

    static func text(_ message: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["realtimeInput": ["text": message]])
    }

    static func decode(_ message: Data) throws -> [Event] {
        guard let root = try JSONSerialization.jsonObject(with: message) as? [String: Any] else {
            throw Failure.invalidMessage
        }
        if root["error"] != nil { throw Failure.providerError }
        var events: [Event] = []
        if root["setupComplete"] != nil { events.append(.setupComplete) }
        if root["goAway"] != nil { events.append(.goAway) }
        if let update = root["sessionResumptionUpdate"] as? [String: Any],
           let token = update["newHandle"] as? String, !token.isEmpty {
            events.append(.sessionResumptionToken(token))
        }
        if let server = root["serverContent"] as? [String: Any] {
            if server["interrupted"] as? Bool == true { events.append(.interrupted) }
            if let item = server["inputTranscription"] as? [String: Any],
               let value = item["text"] as? String, !value.isEmpty { events.append(.userTranscript(value)) }
            if let item = server["outputTranscription"] as? [String: Any],
               let value = item["text"] as? String, !value.isEmpty { events.append(.assistantTranscript(value)) }
            if let turn = server["modelTurn"] as? [String: Any],
               let parts = turn["parts"] as? [[String: Any]] {
                for part in parts {
                    guard let blob = part["inlineData"] as? [String: Any] else { continue }
                    guard let mime = blob["mimeType"] as? String,
                          mime == "audio/pcm;rate=24000" || mime == "audio/pcm",
                          let base64 = blob["data"] as? String,
                          let bytes = Data(base64Encoded: base64), !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { throw Failure.invalidAudio }
                    events.append(.audioPCM24k(bytes))
                }
            }
            if server["turnComplete"] as? Bool == true { events.append(.turnComplete) }
        }
        return events
    }
}
