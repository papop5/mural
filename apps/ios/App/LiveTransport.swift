import Foundation
import AVFoundation
import MuralCore
import os
@preconcurrency import WebRTC

enum ConnectionState: Equatable { case idle, connecting, active, closing, ended, failed }

struct HostedConnectRequest {
    let client: HostedClient
    let owner: HostedOwner
    let language: String
    let requestedMilliseconds: Int
}

@MainActor final class LiveTransport: NSObject {
    var onEvent: (([String: Any]) -> Void)?
    var onLevels: ((Double, Double) -> Void)?
    var onFailure: ((String) -> Void)?
    var onHostedLease: ((HostedLease) -> Void)?
    private var factory: RTCPeerConnectionFactory?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var localTrack: RTCAudioTrack?
    private var meterTask: Task<Void, Never>?
    private var attempt = UUID()
    private(set) var started = false
    private(set) var isMuted = false
    private var closing = false
    private var ownsAudioActivation = false
    private var lastInput = 0.0, lastOutput = 0.0
    private lazy var networkRecovery = makeNetworkRecovery()
    private func makeNetworkRecovery(timeout: Duration = .seconds(8)) -> VoiceConnectionRecovery {
        VoiceConnectionRecovery(timeout: timeout) { [weak self] in
            guard let self, self.peer != nil, !self.closing else { return }
            self.onFailure?("The network connection was lost. Tap to start a new conversation.")
        }
    }
    private var hostedLease: HostedLease?
    private var hostedClient: HostedClient?
    private var hostedCloseRequested = false
    private var gemini: GeminiConversationAudio?

    func connect(api: APIClient, instructions: String, history: [[String: Any]], hosted: HostedConnectRequest? = nil) async throws {
        disconnect()
        closing = false
        hostedCloseRequested = false
        let token = UUID(); attempt = token
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw TransportError.microphone }
        try Task.checkCancellation()
        guard attempt == token else { throw CancellationError() }
        if HostedClient.usesGeminiPreview {
            let voice = GeminiConversationAudio()
            gemini = voice
            voice.onEvent = { [weak self, weak voice] event in
                guard let self, let voice, self.gemini === voice else { return }
                if event["type"] as? String == "session.started" { self.started = true }
                self.onEvent?(event)
            }
            voice.onLevels = { [weak self] in self?.onLevels?($0, $1) }
            voice.onFailure = { [weak self] in self?.onFailure?($0) }
            try await voice.connect(instructions: instructions)
            return
        }
        // WebRTC reapplies this configuration when its audio unit starts.
        // Setting AVAudioSession alone loses the speaker preference at that point.
        let audioConfiguration = RTCAudioSessionConfiguration()
        audioConfiguration.category = AVAudioSession.Category.playAndRecord.rawValue
        audioConfiguration.mode = AVAudioSession.Mode.voiceChat.rawValue
        audioConfiguration.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        RTCAudioSessionConfiguration.setWebRTC(audioConfiguration)
        let audio = RTCAudioSession.sharedInstance()
        audio.lockForConfiguration()
        do {
            try audio.setCategory(.playAndRecord, mode: .voiceChat, options: audioConfiguration.categoryOptions)
            try audio.setActive(true)
            ownsAudioActivation = true
            audio.unlockForConfiguration()
        } catch { audio.unlockForConfiguration(); throw error }
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
        self.factory = factory
        let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { throw TransportError.connection }
        self.peer = peer
        let source = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["googEchoCancellation": "true", "googNoiseSuppression": "true", "googAutoGainControl": "true"]))
        let track = factory.audioTrack(with: source, trackId: "mural-microphone")
        localTrack = track; isMuted = false
        peer.add(track, streamIds: ["mural-audio"])
        let dataConfig = RTCDataChannelConfiguration(); dataConfig.isOrdered = true
        guard let channel = peer.dataChannel(forLabel: "oai-events", configuration: dataConfig) else { throw TransportError.connection }
        self.channel = channel; channel.delegate = self
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { c in
            peer.offer(for: RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"], optionalConstraints: nil)) { sdp, error in
                if let error { c.resume(throwing: error) } else if let sdp { c.resume(returning: sdp) } else { c.resume(throwing: TransportError.connection) }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(offer) { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
        let deadline = Date().addingTimeInterval(10)
        while peer.iceGatheringState != .complete {
            try await Task.sleep(for: .milliseconds(100))
            guard attempt == token else { throw CancellationError() }
            guard Date() < deadline else { throw TransportError.timeout }
        }
        guard let sdp = peer.localDescription?.sdp else { throw TransportError.connection }
        let answer: String
        if let hosted {
            let lease = try await hosted.client.create(owner: hosted.owner, sdp: sdp, language: hosted.language,
                                                       instructions: instructions, requestedMilliseconds: hosted.requestedMilliseconds,
                                                       requestID: UUID(), history: history)
            guard attempt == token else {
                HostedCloseRecovery.shared.close(lease)
                throw CancellationError()
            }
            self.hostedLease = lease; self.hostedClient = hosted.client
            onHostedLease?(lease)
            answer = lease.answerSDP
            onEvent?(["type": "mural.session.created", "session": ["id": lease.providerSessionID]])
        } else {
            let result = try await api.post("live/sessions", body: [
                "session": ["model": "gpt-live-1", "instructions": instructions, "input": history,
                            "store": false, "delegation": ["type": "client"], "audio": ["output": ["voice": "marin"]]],
                "transport": ["type": "webrtc", "sdp": sdp]
            ])
            guard let transport = result["transport"] as? [String: Any], let received = transport["sdp"] as? String else { throw TransportError.connection }
            answer = received
            if let session = result["session"] as? [String: Any] { onEvent?(["type": "mural.session.created", "session": session]) }
        }
        guard attempt == token else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer)) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        let readyDeadline = Date().addingTimeInterval(20)
        while !started {
            try await Task.sleep(for: .milliseconds(100))
            guard attempt == token else { throw CancellationError() }
            guard Date() < readyDeadline else { throw TransportError.timeout }
        }
        startMetering()
    }

    @discardableResult func send(_ event: [String: Any]) -> Bool {
        if let gemini { return gemini.send(event) }
        guard let channel, channel.readyState == .open, let data = try? JSONSerialization.data(withJSONObject: event) else { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }
    func mute(_ muted: Bool) {
        isMuted = muted; localTrack?.isEnabled = !muted
        if let gemini { gemini.mute(muted); return }
        _ = send(["type": muted ? "session.input_audio.mute" : "session.input_audio.unmute", "event_id": UUID().uuidString])
    }
    func close() {
        networkRecovery.connected()
        closing = true; localTrack?.isEnabled = false; isMuted = true
        if let gemini { gemini.close(); return }
        _ = send(["type": "session.close", "event_id": UUID().uuidString])
        closeHostedSession()
    }
    func disconnect() {
        gemini?.disconnect(); gemini = nil
        networkRecovery.connected()
        closeHostedSession()
        hostedLease = nil; hostedClient = nil
        attempt = UUID(); meterTask?.cancel(); meterTask = nil
        started = false; closing = true
        localTrack?.isEnabled = false; localTrack = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.delegate = nil; peer?.close(); peer = nil; factory = nil
        if ownsAudioActivation {
            let audio = RTCAudioSession.sharedInstance(); audio.lockForConfiguration()
            try? audio.setActive(false); audio.unlockForConfiguration()
            ownsAudioActivation = false
        }
        lastInput = 0; lastOutput = 0; onLevels?(0, 0)
    }
    private func closeHostedSession() {
        guard !hostedCloseRequested, let lease = hostedLease, hostedClient != nil else { return }
        hostedCloseRequested = true
        HostedCloseRecovery.shared.close(lease)
    }
    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let peer = self.peer else { return }
                peer.statistics { [weak self] report in
                    var input = 0.0, output = 0.0
                    for stat in report.statistics.values {
                        let level = (stat.values["audioLevel"] as? NSNumber)?.doubleValue ?? 0
                        if stat.type == "inbound-rtp" { output = max(output, level) }
                        if stat.type == "media-source" { input = max(input, level) }
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.started else { return }
                        self.lastInput = self.lastInput * 0.35 + min(1, input * 4) * 0.65
                        self.lastOutput = self.lastOutput * 0.35 + min(1, output * 4) * 0.65
                        self.onLevels?(self.isMuted ? 0 : self.lastInput, self.lastOutput)
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
    #if DEBUG && targetEnvironment(simulator)
    // Offline lifecycle fixture drives the real WebRTC delegate and both teardown paths.
    // No microphone, network handshake or learner data is used.
    static func verifyRecoveryLifecycle() async -> Bool {
        let transport = LiveTransport()
        transport.networkRecovery = transport.makeNetworkRecovery(timeout: .milliseconds(80))
        var failures = 0
        transport.onFailure = { _ in failures += 1 }
        func installPeer() -> RTCPeerConnection? {
            let factory = RTCPeerConnectionFactory()
            transport.factory = factory
            let peer = factory.peerConnection(with: RTCConfiguration(), constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: transport)
            transport.peer = peer; transport.closing = false
            return peer
        }
        func deliver(_ peer: RTCPeerConnection, _ state: RTCIceConnectionState) async {
            transport.peerConnection(peer, didChange: state)
            try? await Task.sleep(for: .milliseconds(15))
        }
        defer { transport.disconnect() }
        for closeFirst in [true, false] {
            guard let old = installPeer() else { return false }
            await deliver(old, .disconnected)
            if closeFirst { transport.close() } else { transport.disconnect() }
            // Observe cancellation before the next connection's normal reset could mask it.
            try? await Task.sleep(for: .milliseconds(110))
            guard failures == 0 else { return false }
            transport.disconnect()
            guard let current = installPeer() else { return false }
            await deliver(old, .disconnected)
            await deliver(old, .failed)
            await deliver(current, .disconnected)
            await deliver(current, .connected)
            try? await Task.sleep(for: .milliseconds(110))
            guard failures == 0 else { return false }
            transport.disconnect()
        }
        guard let peer = installPeer() else { return false }
        await deliver(peer, .disconnected)
        await deliver(peer, .disconnected)
        try? await Task.sleep(for: .milliseconds(110))
        guard failures == 1 else { return false }
        await deliver(peer, .completed)
        await deliver(peer, .disconnected)
        try? await Task.sleep(for: .milliseconds(110))
        return failures == 2
    }
    #endif

    enum TransportError: LocalizedError {
        case microphone, connection, timeout
        var errorDescription: String? {
            switch self {
            case .microphone: "Allow microphone access in iPhone Settings → Mural to start a conversation."
            case .connection: "The voice connection couldn’t be established. Check your connection and try again."
            case .timeout: "The voice connection took too long. Please try again."
            }
        }
    }
}

@MainActor private final class GeminiConversationAudio {
    private enum Outbound: Sendable {
        case audio(UUID, Data, Double)
        case text(String, String)
        case endAudio
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private let outbox = AsyncStream.makeStream(of: Outbound.self, bufferingPolicy: .bufferingOldest(24))
    private var socket: GeminiLiveSocket?
    private var sender: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var closeTimer: Task<Void, Never>?
    private var audioActive = false
    private var captureID: UUID?
    private var playbackID = UUID()
    private var queuedFrames = 0
    private var startTime: TimeInterval?
    private var inputLevel = 0.0
    private var outputLevel = 0.0
    private var closing = false
    var onEvent: (([String: Any]) -> Void)?
    var onLevels: ((Double, Double) -> Void)?
    var onFailure: ((String) -> Void)?

    func connect(instructions: String) async throws {
        guard let client = HostedClient.shared else { throw HostedError.unavailable }
        let grant = try await client.gemini("live-token", body: ["instructions": instructions])
        try Task.checkCancellation()
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let token = grant["token"] as? String, token.hasPrefix("auth_tokens/"),
              let model = grant["model"] as? String, model == "gemini-3.8-live",
              let expiryText = grant["expiresAt"] as? String,
              let expiry = dates.date(from: expiryText), expiry.timeIntervalSinceNow > 0 else {
            throw HostedError.invalidResponse
        }
        let config = URLSessionConfiguration.ephemeral
        let socket = GeminiLiveSocket(tokenIssuer: { token },
            session: URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil))
        self.socket = socket
        socket.onEvent = { [weak self] in self?.handle($0) }
        socket.onFailure = { [weak self] message in
            guard let self else { return }
            if self.closing { self.finish() } else { self.onFailure?(message) }
        }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.onFailure?("Gemini did not start in time. Try again.")
        }
        defer { timeout.cancel() }
        do {
            try await socket.connect(model: model, instructions: instructions, voice: "Puck")
            while !socket.ready { try await Task.sleep(for: .milliseconds(50)) }
            try Task.checkCancellation()
            try startAudio()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LiveTransport.TransportError.connection
        }
        startTime = ProcessInfo.processInfo.systemUptime
        let stream = outbox.stream
        sender = Task { [weak self] in
            for await frame in stream {
                guard !Task.isCancelled, let self else { return }
                do {
                    switch frame {
                    case .audio(let id, let data, let level):
                        guard self.captureID == id, !self.closing else { continue }
                        self.inputLevel = level
                        try await socket.sendAudio(data)
                    case .text(let id, let text):
                        guard !self.closing else { continue }
                        try await socket.sendText(text)
                        self.onEvent?(["type": "session.gemini.appended", "client_event_id": id])
                    case .endAudio:
                        try await socket.endAudioStream()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if self.closing { self.finish() }
                    else { self.onFailure?("The Gemini connection ended. Your conversation has been saved.") }
                    return
                }
            }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !self.closing else { return }
                if Date() >= expiry.addingTimeInterval(-1) {
                    self.finish(reason: "Time limit")
                    return
                }
                self.onLevels?(self.captureID == nil ? 0 : self.inputLevel, self.queuedFrames > 0 ? self.outputLevel : 0)
                self.inputLevel *= 0.35
            }
        }
        onEvent?(["type": "session.started"])
    }

    private func startAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try audio.setActive(true)
        audioActive = true
        try engine.inputNode.setVoiceProcessingEnabled(true)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        try startCapture()
        engine.prepare()
        try engine.start()
        player.play()
    }

    private func startCapture() throws {
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else { throw LiveTransport.TransportError.connection }
        let id = UUID()
        let continuation = outbox.continuation
        captureID = id
        input.installTap(onBus: 0, bufferSize: 1024, format: source,
                         block: Self.captureTap(source: source, target: target, converter: converter, id: id, into: continuation))
    }

    private nonisolated static func captureTap(source: AVAudioFormat, target: AVAudioFormat, converter: AVAudioConverter,
                                               id: UUID, into continuation: AsyncStream<Outbound>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / source.sampleRate)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            let input = OSAllocatedUnfairLock(uncheckedState: Optional(buffer))
            let status = converter.convert(to: converted, error: nil) { _, status in
                input.withLockUnchecked { pending in
                    let buffer = pending
                    pending = nil
                    status.pointee = buffer == nil ? .noDataNow : .haveData
                    return buffer
                }
            }
            guard status != .error, let samples = converted.int16ChannelData?[0] else { return }
            let count = Int(converted.frameLength)
            guard count > 0 else { return }
            let data = Data(bytes: samples, count: count * MemoryLayout<Int16>.size)
            let energy = (0..<count).reduce(0.0) { sum, i in
                let sample = Double(samples[i]) / 32_768
                return sum + sample * sample
            }
            continuation.yield(.audio(id, data, min(1, 4 * sqrt(energy / Double(count)))))
        }
    }

    private func stopCapture() {
        guard captureID != nil else { return }
        captureID = nil
        engine.inputNode.removeTap(onBus: 0)
        inputLevel = 0
    }

    func mute(_ muted: Bool) {
        guard !closing else { return }
        if muted {
            stopCapture()
            if case .dropped = outbox.continuation.yield(.endAudio) {
                onFailure?("The Gemini audio connection could not keep up.")
            }
        } else if captureID == nil {
            do { try startCapture() } catch { onFailure?("The microphone could not be restarted.") }
        }
    }

    func send(_ event: [String: Any]) -> Bool {
        guard !closing, let id = event["event_id"] as? String, let type = event["type"] as? String,
              let content = event["content"] as? String else { return false }
        let text: String
        switch type {
        case "session.instructions.append": text = "Tutor direction: " + content
        case "session.commentary.append": text = "Speak this reply to the learner: " + content
        case "session.thinking.append": text = "Conversation context: " + content
        default: return false
        }
        if case .enqueued = outbox.continuation.yield(.text(id, text)) { return true }
        return false
    }

    private func handle(_ event: GeminiLiveProtocol.Event) {
        guard startTime != nil else { return }
        switch event {
        case .audioPCM24k(let data): if !closing { play(data) }
        case .interrupted: stopPlayback(restart: !closing)
        case .userTranscript(let text): transcript(text, direction: "input")
        case .assistantTranscript(let text): transcript(text, direction: "output")
        case .turnComplete: if closing { finish() }
        case .goAway: finish(reason: "Gemini ended the session")
        case .setupComplete, .sessionResumptionToken: break
        }
    }

    private var elapsed: Double { startTime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0 }

    private func transcript(_ text: String, direction: String) {
        let time = Int(elapsed * 1_000)
        onEvent?(["type": "session.\(direction)_transcript.delta", "delta": text, "start_ms": time, "end_ms": time])
    }

    private func play(_ data: Data) {
        let count = data.count / 2
        guard count > 0, count <= 24_000 * 12 - queuedFrames,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else {
            onFailure?("The Gemini audio connection could not keep up."); return
        }
        buffer.frameLength = AVAudioFrameCount(count)
        var energy = 0.0
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                let raw = bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)
                let sample = Float(Int16(littleEndian: raw)) / 32_768
                samples[i] = sample
                energy += Double(sample * sample)
            }
        }
        queuedFrames += count
        outputLevel = max(0.04, min(1, 4 * sqrt(energy / Double(count))))
        let id = playbackID
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackID == id else { return }
                self.queuedFrames -= count
            }
        }
    }

    private func stopPlayback(restart: Bool) {
        playbackID = UUID(); queuedFrames = 0; outputLevel = 0
        player.stop()
        if restart { player.play() }
    }

    func close() {
        guard !closing else { return }
        closing = true
        let flush = captureID != nil
        stopCapture(); stopPlayback(restart: false)
        if flush { outbox.continuation.yield(.endAudio) }
        closeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            self?.finish()
        }
    }

    private func finish(reason: String = "Ended by you") {
        guard startTime != nil else { return }
        let duration = elapsed
        disconnect()
        onEvent?(["type": "session.closed", "reason": reason, "usage": ["seconds": duration]])
    }

    func disconnect() {
        closing = true; startTime = nil
        outbox.continuation.finish()
        sender?.cancel(); sender = nil
        monitor?.cancel(); monitor = nil
        closeTimer?.cancel(); closeTimer = nil
        socket?.disconnect(); socket = nil
        stopCapture()
        if audioActive {
            stopPlayback(restart: false)
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioActive = false
        }
        onLevels?(0, 0)
    }
}

extension LiveTransport: RTCDataChannelDelegate, RTCPeerConnectionDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let closed = dataChannel.readyState == .closed
        Task { @MainActor [weak self] in
            guard let self, dataChannel === self.channel, closed, !self.closing else { return }
            self.onFailure?("The voice connection ended unexpectedly. Your conversation has been saved.")
        }
    }
    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        Task { @MainActor [weak self] in
            guard let self, dataChannel === self.channel,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if json["type"] as? String == "session.started" { self.started = true }
            self.onEvent?(json)
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor [weak self] in
            guard let self, peerConnection === self.peer, !self.closing else { return }
            switch newState {
            case .disconnected: self.networkRecovery.disconnected()
            case .connected, .completed: self.networkRecovery.connected()
            case .failed:
                self.networkRecovery.connected()
                self.onFailure?("The network connection was lost. Tap to start a new conversation.")
            default: break
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
