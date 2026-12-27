import AVFoundation
import Speech
import UIKit

enum VoiceCommand: String, Equatable, CaseIterable {
    case cast, shoot, summonAlbert, summonAlan, summonDemon, summonPatronus, lumos, revelio, nyan
}

/// Tracks consumed text so partial results do not cast the same command twice.
struct VoiceCommandParser {
    private var consumedCounts: [String: Int] = [:]
    private var consumedAudioSpans: [ClosedRange<TimeInterval>] = []
    private static let aliases = Dictionary(
        uniqueKeysWithValues: SpellCatalog.voiceAliases.map {
            (normalize($0.phrase), $0.command)
        })
    private static let pattern = try! NSRegularExpression(
        pattern: "\\b(?:"
            + aliases.keys.sorted { $0.count > $1.count }.map { phrase in
                phrase.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: "\\W+")
            }.joined(separator: "|") + ")\\b", options: [.caseInsensitive])

    // Synthetic transcription variants, not confirmed Speech outputs. Require final or settled text.
    private static let nyanTranscriptionPatterns = [
        "^\\W*(neon|knee\\W+on)\\W*$",
        "\\b(?:summon|cast)\\W+(neon|knee\\W+on)\\b",
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func normalize(_ phrase: String) -> String {
        phrase.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    mutating func consume(
        _ transcript: String, wordTimes: [(range: NSRange, start: TimeInterval)] = [],
        allowTranscriptionVariants: Bool = false
    )
        -> [VoiceCommand]
    {
        let transcriptRange = NSRange(transcript.startIndex..., in: transcript)
        var matches: [(range: NSRange, command: VoiceCommand)] = Self.pattern.matches(
            in: transcript, range: transcriptRange
        ).compactMap { match in
            guard let range = Range(match.range, in: transcript),
                let command = Self.aliases[Self.normalize(String(transcript[range]))]
            else { return nil }
            return (match.range, command)
        }
        if allowTranscriptionVariants {
            for pattern in Self.nyanTranscriptionPatterns {
                for match in pattern.matches(in: transcript, range: transcriptRange) {
                    matches.append((match.range(at: 1), .nyan))
                }
            }
            matches.sort { $0.range.location < $1.range.location }
        }
        var commands: [VoiceCommand] = []
        var counts: [String: Int] = [:]
        for match in matches {
            let key = match.command.rawValue
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            if !wordTimes.isEmpty {
                // Audio timestamps survive revisions to words and punctuation before a command.
                let matchedWords = wordTimes.filter { NSIntersectionRange($0.range, match.range).length > 0 }
                guard let start = matchedWords.first?.start, let lastStart = matchedWords.last?.start else { continue }
                var span = start...lastStart
                var wasConsumed = false
                // Merge revised aliases while retaining commands recognized later in earlier audio.
                consumedAudioSpans.removeAll { consumed in
                    guard span.lowerBound <= consumed.upperBound + 0.05,
                        consumed.lowerBound <= span.upperBound + 0.05
                    else { return false }
                    wasConsumed = true
                    span = min(span.lowerBound, consumed.lowerBound)...max(span.upperBound, consumed.upperBound)
                    return true
                }
                consumedAudioSpans.append(span)
                if wasConsumed { continue }
            } else if occurrence < consumedCounts[key, default: 0] {
                continue
            }
            commands.append(match.command)
        }
        for (key, count) in counts {
            consumedCounts[key] = max(consumedCounts[key, default: 0], count)
        }
        return commands
    }
}

@MainActor
final class VoiceCommands {
    var onCommand: ((VoiceCommand) -> Void)?
    var onTranscript: ((String, [VoiceCommand]) -> Void)?
    var onStatus: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var restart: Task<Void, Never>?
    private var settledTranscript: Task<Void, Never>?
    private var permissionTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var parser = VoiceCommandParser()
    private var wantsListening = false
    private var interrupted = false
    private var hasTap = false
    private var generation = 0

    deinit {
        restart?.cancel()
        settledTranscript?.cancel()
        permissionTask?.cancel()
        recognition?.cancel()
        engine.stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        guard !wantsListening else { return }
        wantsListening = true
        observeSession()
        permissionTask = Task { [weak self] in
            let speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }
            guard speech == .authorized else {
                self?.onStatus?("Voice is off. Enable Speech Recognition in Settings, or use the screen.")
                self?.wantsListening = false
                return
            }
            let microphone = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard let self, !Task.isCancelled, self.wantsListening else { return }
            guard microphone else {
                self.onStatus?("Voice is off. Enable Microphone in Settings, or use the screen.")
                self.wantsListening = false
                return
            }
            self.beginRecognition()
        }
    }

    func stop() {
        wantsListening = false
        permissionTask?.cancel()
        permissionTask = nil
        restart?.cancel()
        restart = nil
        endRecognition()
        // SpellAudio shares the session. Stopping input must not stop its playback.
    }

    private func beginRecognition() {
        guard wantsListening, !interrupted else { return }
        endRecognition()
        guard let recognizer, recognizer.isAvailable else {
            onStatus?("Voice is unavailable. Screen controls still work.")
            scheduleRestart(after: 4)
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord, mode: .default,
                options: [.defaultToSpeaker, .allowBluetooth, .allowAirPlay, .mixWithOthers])
            try session.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw NSError(
                    domain: "XArcanaVoice", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "No microphone is available."])
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.taskHint = .confirmation
            request.contextualStrings = SpellCatalog.voiceAliases.map(\.phrase)
            self.request = request
            parser = VoiceCommandParser()
            let currentGeneration = generation
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            hasTap = true
            recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let wordTimes =
                    result?.bestTranscription.segments.map {
                        (range: $0.substringRange, start: $0.timestamp)
                    } ?? []
                let isFinal = result?.isFinal == true
                let finished = isFinal || error != nil
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGeneration, self.wantsListening else { return }
                    self.settledTranscript?.cancel()
                    if let text {
                        self.publishTranscript(
                            text, wordTimes: wordTimes, allowTranscriptionVariants: isFinal, includeUnmatched: true)
                        if !finished {
                            // Streaming recognition can stay partial. Allow narrow variants after a stable interval.
                            self.settledTranscript = Task { [weak self] in
                                try? await Task.sleep(nanoseconds: 700_000_000)
                                guard !Task.isCancelled, let self,
                                    self.generation == currentGeneration, self.wantsListening
                                else { return }
                                self.publishTranscript(
                                    text, wordTimes: wordTimes, allowTranscriptionVariants: true,
                                    includeUnmatched: false)
                            }
                        }
                    }
                    if finished {
                        self.endRecognition()
                        if error != nil { self.onStatus?("Voice restarting. Screen controls still work.") }
                        self.scheduleRestart(after: error == nil ? 0.25 : 1.5)
                    }
                }
            }
            engine.prepare()
            try engine.start()
            onStatus?("Voice listening.")
            // Speech tasks have a limited duration. Renew before the service cuts input.
            scheduleRestart(after: 50)
        } catch {
            endRecognition()
            onStatus?("Voice could not start. Screen controls still work.")
            scheduleRestart(after: 4)
        }
    }

    private func publishTranscript(
        _ text: String, wordTimes: [(range: NSRange, start: TimeInterval)],
        allowTranscriptionVariants: Bool, includeUnmatched: Bool
    ) {
        let commands = parser.consume(
            text, wordTimes: wordTimes, allowTranscriptionVariants: allowTranscriptionVariants)
        if includeUnmatched || !commands.isEmpty { onTranscript?(text, commands) }
        for command in commands { onCommand?(command) }
    }

    private func endRecognition() {
        generation += 1
        settledTranscript?.cancel()
        settledTranscript = nil
        engine.stop()
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        request?.endAudio()
        recognition?.cancel()
        recognition = nil
        request = nil
    }

    private func scheduleRestart(after seconds: Double) {
        restart?.cancel()
        restart = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.beginRecognition()
        }
    }

    private func observeSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil, queue: .main
            ) { [weak self] notification in
                let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor in
                    guard let self, let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                    self.interrupted = type == .began
                    if self.interrupted {
                        self.restart?.cancel()
                        self.endRecognition()
                        self.onStatus?("Voice interrupted. Screen controls still work.")
                    } else if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        self.beginRecognition()
                    }
                }
            })
        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.endRecognition()
                    self.engine = AVAudioEngine()
                    self.beginRecognition()
                }
            })
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil, queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard
                    reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                        || reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
                else { return }
                Task { @MainActor in
                    guard let self, self.wantsListening else { return }
                    self.endRecognition()
                    self.scheduleRestart(after: 0.5)
                }
            })
    }
}
