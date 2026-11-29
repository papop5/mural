import SwiftUI
import FoundationModels
import Translation
import Speech
import AVFoundation
import Observation
import MuralCore

// This build deliberately has no network AI provider. Legacy code is not invoked.
@main struct MuralApp: App {
    @State private var store: LearningStore?
    @State private var startupError: String?

    init() {
        do { _store = State(initialValue: try LearningStore()) }
        catch { _startupError = State(initialValue: "Mural could not open the existing learning database. No data was deleted.") }
    }

    var body: some Scene {
        WindowGroup {
            if let store {
                AppleOnlyRoot(store: store).preferredColorScheme(.light)
            } else {
                ContentUnavailableView("Learning data unavailable", systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(startupError ?? "Please keep your existing data and try again."))
            }
        }
    }
}

private final class AppleSpeechObserver: NSObject, AVSpeechSynthesizerDelegate {
    var onFinish: (@MainActor () -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onFinish?() }
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onFinish?() }
    }
}

private struct AppleLine: Codable, Identifiable {
    var id: UUID = UUID()
    var role: String
    var text: String
}

@MainActor @Observable private final class AppleTutor {
    var lines: [AppleLine] = []
    var status = "Ready to practice"
    var transcript = ""
    var isListening = false
    var isThinking = false
    var isSpeaking = false
    var error: String?
    var speechLanguage = "en-US"
    private let engine = AVAudioEngine()
    private let speaker = AVSpeechSynthesizer()
    private let speechObserver = AppleSpeechObserver()
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var modelTask: Task<Void, Never>?
    private var session: LanguageModelSession?
    private let storageKey = "mural.apple-only.transcripts.v1"
    private let store: LearningStore
    private var currentRecord: SessionRecord?

    init(store: LearningStore) {
        self.store = store
        speaker.delegate = speechObserver
        speechObserver.onFinish = { [weak self] in
            self?.isSpeaking = false
            self?.status = "Ready to practice"
        }
        if let stored = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([AppleLine].self, from: stored) {
            lines = decoded
        }
    }

    var available: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    func start() async {
        guard !isListening, !isThinking else { return }
        guard available else {
            error = "Apple Intelligence is not ready. Enable it in iPhone Settings and finish downloading its models."
            return
        }
        let permission = await AVAudioApplication.requestRecordPermission()
        guard permission else { error = "Microphone access is required."; return }
        let authorization = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status) }
        }
        guard authorization == .authorized else {
            error = "Enable Speech Recognition permission for Mural in iPhone Settings."
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: speechLanguage)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            error = "On-device speech recognition is not available for this language."
            return
        }
        transcript = ""
        speechTask?.cancel()
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? AVAudioSession.sharedInstance().setActive(true)
        speechRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let speechRequest else { return }
        speechRequest.requiresOnDeviceRecognition = true
        speechRequest.shouldReportPartialResults = true
        let format = engine.inputNode.outputFormat(forBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            speechRequest.append(buffer)
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            speechRequest.endAudio()
            self.speechRequest = nil
            self.error = "Unable to start microphone: \(error.localizedDescription)"
            return
        }
        isListening = true
        status = "Listening — tap Stop to send"
        speechTask = recognizer.recognitionTask(with: speechRequest) { [weak self] result, error in
            Task { @MainActor in
                if let result { self?.transcript = result.bestTranscription.formattedString }
                if let error, self?.isListening == true {
                    self?.error = "Speech recognition failed: \(error.localizedDescription)"
                    self?.stopListening(send: false)
                }
            }
        }
    }

    func stopListening(send: Bool) {
        guard isListening else { return }
        isListening = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        speechRequest?.endAudio()
        speechRequest = nil
        speechTask?.cancel()
        speechTask = nil
        status = "Ready to practice"
        let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if send && !spoken.isEmpty { Task { await reply(to: spoken) } }
    }

    func sendTyped(_ message: String) {
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isThinking else { return }
        Task { await reply(to: clean) }
    }

    private func reply(to input: String) async {
        guard available else { error = "Apple Intelligence model is unavailable."; return }
        stopSpeaking()
        isThinking = true
        status = "Apple Intelligence is preparing a reply"
        lines.append(AppleLine(role: "You", text: input))
        record(input, speaker: .user)
        persist()
        do {
            if session == nil {
                session = LanguageModelSession(instructions: """
                You are Mural, a friendly English conversation tutor for a Spanish-speaking learner.
                Keep responses conversational and concise, normally one or two short English sentences.
                Ask one easy follow-up question. If the learner uses Spanish, help them switch to simple English.
                Correct English gently, giving a brief example. Never claim you can hear audio; you receive a transcription.
                """)
            }
            let result = try await session!.respond(to: input)
            let answer = result.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else { throw NSError(domain: "Mural", code: 1) }
            lines.append(AppleLine(role: "Mural", text: answer))
            record(answer, speaker: .assistant)
            persist()
            isThinking = false
            status = "Speaking"
            speak(answer)
            Task { await assessLastUserTurn() }
        } catch {
            isThinking = false
            status = "Ready to practice"
            self.error = "Apple Intelligence could not respond: \(error.localizedDescription)"
        }
    }

    // Local educational evidence. Only quote actual spoken/typed words; never invent independent mastery.
    private func assessLastUserTurn() async {
        guard let record = currentRecord,
              let passage = record.passages.last(where: { $0.speaker == .user }) else { return }
        let targetID = passage.id
        let learnerText = passage.text
        guard !learnerText.isEmpty, learnerText.count <= 600 else { return }
        do {
            let evaluator = LanguageModelSession(instructions: """
                You evaluate a brief learner response for an English tutor. Return ONE compact JSON object only,
                no markdown, using keys outcome, level, goal, capability, and words.
                outcome is success, partial, breakdown, or uncertain. level is integer 0 through 5.
                goal is an achievable short English learning goal. capability is a short demonstrated skill.
                words is an array of at most 3 objects with form and meaning.
                Each form MUST be a verbatim word or short phrase within the learner's exact response.
                meaning is its concise Spanish meaning. Never claim the learner mastered a word.
                If there is insufficient evidence, use uncertain and an empty words array.
                """)
            let result = try await evaluator.respond(to: "Learner's exact response: " + learnerText)
            let raw = result.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let outcomeString = root["outcome"] as? String,
                  let outcome = Outcome(rawValue: outcomeString),
                  let level = root["level"] as? Int, (0...5).contains(level) else { return }
            let goal = root["goal"] as? String ?? ""
            let capability = root["capability"] as? String ?? ""
            let proposed = (root["words"] as? [[String: Any]] ?? []).prefix(3)
            let words: [WordProposal] = proposed.compactMap { word in
                guard let form = word["form"] as? String,
                      let meaning = word["meaning"] as? String,
                      !form.isEmpty, !meaning.isEmpty,
                      learnerText.localizedCaseInsensitiveContains(form) else { return nil }
                return WordProposal(lemma: form.lowercased(), meaning: meaning, form: form,
                    kind: .assisted, confidence: 0.85,
                    sourceIDs: passage.fragments.map(\.id), quote: form, language: record.languageID)
            }
            guard var latest = currentRecord,
                  latest.id == record.id,
                  let matchingPassage = latest.passages.first(where: { $0.id == targetID }),
                  matchingPassage.revisionKey == passage.revisionKey,
                  !latest.assessments.contains(where: { $0.passageID == targetID }) else { return }
            let proposal = Assessment(passageID: targetID, revisionKey: passage.revisionKey,
                outcome: outcome, suggestedLevel: level, nextGoal: goal, capability: capability,
                words: words, context: "apple-on-device")
            guard let validated = LearningEngine.validate(proposal, session: latest) else { return }
            latest.assessments.append(validated)
            currentRecord = latest
            store.save(latest)
        } catch {
            // A local model may decline structured evaluation. Keep the conversation usable.
        }
    }

    func speak(_ text: String) {
        stopSpeaking()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = 0.46
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        isSpeaking = true
        speaker.speak(utterance)
    }

    func stopSpeaking() {
        if speaker.isSpeaking { speaker.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }

    private func record(_ text: String, speaker: Speaker) {
        if currentRecord == nil {
            currentRecord = SessionRecord(languageID: store.language.id,
                title: "Apple Intelligence English practice")
        }
        guard var record = currentRecord else { return }
        let offset = record.nextTypedVoiceOffsetMS
        record.append(Fragment(speaker: speaker, text: text, startMS: offset, endMS: offset + 1,
            typed: speaker == .user))
        currentRecord = record
        store.save(record)
    }

    func reset() {
        stopListening(send: false)
        stopSpeaking()
        session = nil
        if var record = currentRecord {
            record.endedAt = .now
            record.endReason = "Ended by you"
            store.save(record)
            currentRecord = nil
        }
        lines.removeAll()
        persist()
        status = "Ready to practice"
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Array(lines.suffix(120))) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

private struct AppleOnlyRoot: View {
    let store: LearningStore
    @State private var tutor: AppleTutor
    init(store: LearningStore) {
        self.store = store
        _tutor = State(initialValue: AppleTutor(store: store))
    }
    @State private var selection = 0
    @State private var typed = ""
    @State private var showSettings = false
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var spanishTranslation = ""
    @State private var translatedReplyID: UUID?
    @State private var translating = false
    private let orange = Color(red: 0.93, green: 0.37, blue: 0.18)

    var body: some View {
        TabView(selection: $selection) {
            talk.tabItem { Label("Talk", systemImage: "waveform") }.tag(0)
            themes.tabItem { Label("Themes", systemImage: "square.grid.2x2") }.tag(1)
            words.tabItem { Label("Words", systemImage: "book") }.tag(2)
        }
        .tint(orange)
        .sheet(isPresented: $showSettings) { settings }
        .translationTask(translationConfiguration) { session in
            guard let last = tutor.lines.last(where: { $0.role == "Mural" }) else { return }
            let requestedID = last.id
            do {
                let response = try await session.translate(last.text)
                guard tutor.lines.last(where: { $0.role == "Mural" })?.id == requestedID else { return }
                spanishTranslation = response.targetText
                translatedReplyID = requestedID
            } catch {
                tutor.error = "Apple Translation is unavailable: \(error.localizedDescription)"
            }
            translating = false
        }
        .onChange(of: tutor.lines.count) { _, _ in
            spanishTranslation = ""
            translatedReplyID = nil
            translating = false
        }
        .alert("Mural", isPresented: Binding(get: { tutor.error != nil }, set: { if !$0 { tutor.error = nil } })) {
            Button("OK") { tutor.error = nil }
        } message: { Text(tutor.error ?? "") }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("mural").font(.system(size: 32, weight: .semibold, design: .rounded))
                Text("Apple Intelligence · On-device").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.title2).foregroundStyle(.black)
            }.accessibilityLabel("Settings")
        }
        .padding(.horizontal, 24).padding(.top, 18)
    }

    private var talk: some View {
        VStack(spacing: 14) {
            header
            Spacer(minLength: 6)
            MuralOrb(active: tutor.isListening || tutor.isSpeaking)
                .frame(width: 160, height: 160)
                .accessibilityHidden(true)
            Text(tutor.status).font(.subheadline).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(tutor.lines) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.role).font(.caption).foregroundStyle(orange)
                                Text(line.text).font(.body)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14))
                            .id(line.id)
                        }
                        if !tutor.transcript.isEmpty && tutor.isListening {
                            Text(tutor.transcript).italic().foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 22)
                }
                .onChange(of: tutor.lines.count) { _, _ in
                    if let last = tutor.lines.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            if !spanishTranslation.isEmpty,
               translatedReplyID == tutor.lines.last(where: { $0.role == "Mural" })?.id {
                Text(spanishTranslation).font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 22)
            }
            HStack {
                TextField("Type in English or Spanish", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("apple-typed-reply")
                Button("Send") { let value = typed; typed = ""; tutor.sendTyped(value) }
                    .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || tutor.isThinking)
            }.padding(.horizontal, 20)
            HStack(spacing: 20) {
                Button {
                    if tutor.isListening { tutor.stopListening(send: true) }
                    else { Task { await tutor.start() } }
                } label: {
                    Label(tutor.isListening ? "Stop & send" : "Talk", systemImage: tutor.isListening ? "stop.fill" : "mic.fill")
                        .font(.headline).frame(minWidth: 120).padding(14)
                        .background(orange, in: Capsule()).foregroundStyle(.white)
                }.disabled(tutor.isThinking)
                    .accessibilityIdentifier("apple-talk-button")
                if tutor.isSpeaking {
                    Button("Stop voice") { tutor.stopSpeaking() }
                }
            }.padding(.bottom, 4)
            Button("Translate last reply to Spanish") {
                spanishTranslation = ""
                translating = true
                if translationConfiguration == nil {
                    translationConfiguration = TranslationSession.Configuration(source: Locale.Language(identifier: "en"), target: Locale.Language(identifier: "es"))
                } else { translationConfiguration?.invalidate() }
            }.disabled(tutor.lines.last(where: { $0.role == "Mural" }) == nil || translating)
                .font(.footnote).padding(.bottom, 12)
        }
        .background(Color(red: 0.98, green: 0.97, blue: 0.94))
    }

    private var themes: some View {
        NavigationStack {
            List {
                Section("Original Mural themes · \(store.language.name)") {
                    ForEach(store.language.themes) { theme in
                        Button {
                            selection = 0
                            tutor.sendTyped("Let's practise the theme: \(theme.title). \(theme.subtitle). Ask me a simple question in English.")
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(theme.title).font(.headline)
                                    Text(theme.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: theme.symbol) }
                        }
                    }
                }
            }.navigationTitle("Themes")
        }
    }

    private var words: some View {
        NavigationStack {
            List {
                Section("Learning progress") {
                    LabeledContent("Level", value: store.learner.levelLabel)
                    LabeledContent("Reviewed responses", value: String(store.learner.observationCount))
                    Text(store.learner.nextGoal).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Original Mural vocabulary") {
                    if store.learner.words.isEmpty {
                        Text("No evaluated vocabulary yet. Your previous word records are preserved.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.learner.words) { word in
                        Button { tutor.speak(word.lemma) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(word.lemma).font(.headline)
                                Text(word.meaning).font(.subheadline).foregroundStyle(.secondary)
                                Text(word.label).font(.caption)
                            }
                        }
                    }
                }
                Section("Your practice history") {
                    ForEach(tutor.lines.filter { $0.role == "Mural" }) { line in
                        Button {
                            tutor.speak(line.text)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(line.text).lineLimit(3)
                                Label("Hear pronunciation", systemImage: "speaker.wave.2").font(.caption)
                            }
                        }
                    }
                }
            }.navigationTitle("Words")
        }
    }

    private var settings: some View {
        NavigationStack {
            Form {
                Section("Apple Intelligence") {
                    LabeledContent("Model", value: tutor.available ? "Available" : "Unavailable")
                    Text("Runs through Apple's Foundation Models. No Google or OpenAI API key.")
                }
                Section("Recognition") {
                    Picker("I will speak", selection: $tutor.speechLanguage) {
                        Text("English").tag("en-US")
                        Text("Spanish").tag("es-ES")
                    }
                    Text("On-device Speech Recognition is required. English replies use the iPhone's voice.")
                }
                Section("Your data") {
                    Button("Clear this version's conversations", role: .destructive) { tutor.reset() }
                    Text("New conversations also save to Mural's original learning database. Existing learning records are preserved. Clear only this Apple conversation display; earlier sessions remain saved.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
        }
    }
}
