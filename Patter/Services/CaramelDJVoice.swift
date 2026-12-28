import Foundation
import AVFAudio

/// Voices bundled with Caramel-2 (English only).
enum CaramelVoice: String, CaseIterable, Identifiable {
    case female = "caramel-2-female"
    case male = "caramel-2-male"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .female: "Caramel 2 Female"
        case .male: "Caramel 2 Male"
        }
    }

    static let defaultVoice: CaramelVoice = .female

    static func voice(for identifier: String) -> CaramelVoice {
        CaramelVoice(rawValue: identifier) ?? .defaultVoice
    }
}

/// Delivery tones supported by Caramel-2. Upstream prepends a short
/// parenthesised style hint to the prompt text before tokenizing.
enum CaramelTone: String, CaseIterable, Codable, Sendable {
    case normal, happy, serious, thinking

    var displayName: String {
        switch self {
        case .normal: "Normal"
        case .happy: "Happy"
        case .serious: "Serious"
        case .thinking: "Thinking"
        }
    }

    /// Prompt prefix fed to the tokenizer. Matches the upstream `STYLES`
    /// table in caramel.py (Apache-2.0); `normal` adds nothing.
    var promptPrefix: String {
        switch self {
        case .normal: ""
        case .thinking: "(thoughtful and warm, speaking clearly with little pauses)"
        case .happy: "(warm, smiling, cheerful tone)"
        case .serious: "(serious, lower pitched, slow and restrained)"
        }
    }

    /// Picks the tone for the active DJ persona: an explicit choice on a
    /// custom persona wins; otherwise built-in personas map directly and
    /// custom personas fall back to the keyword guess.
    static func forPersona(_ persona: DJPersona) -> CaramelTone {
        if let chosen = persona.caramelTone { return chosen }
        switch persona.id {
        case DJPersona.alex.id, DJPersona.hype.id: return .happy
        case DJPersona.chill.id: return .thinking
        case DJPersona.newsAnchor.id: return .serious
        default: break
        }
        return guess(forDescriptor: persona.styleDescriptor)
    }

    /// Keyword guess from free-form persona instructions. Used as the
    /// automatic default when no explicit tone is set.
    static func guess(forDescriptor descriptor: String) -> CaramelTone {
        let words = Set(descriptor.lowercased().split { !$0.isLetter }.map(String.init))
        let scores: [(CaramelTone, Int)] = [
            (.serious, words.intersection(seriousWords).count),
            (.thinking, words.intersection(thinkingWords).count),
            (.happy, words.intersection(happyWords).count),
        ]
        if let best = scores.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
        return .normal
    }

    private static let seriousWords: Set<String> = [
        "serious", "authoritative", "anchor", "news", "broadcast", "formal",
        "stern", "grave", "somber", "solemn", "measured", "professional",
        "deadpan", "restrained", "journalist", "reporter", "newsreader",
    ]
    private static let thinkingWords: Set<String> = [
        "thoughtful", "thinking", "contemplative", "reflective", "mysterious",
        "philosophical", "poetic", "introspective", "dreamy", "soothing",
        "gentle", "soft", "quiet", "soulful", "wistful", "melancholy", "laid",
    ]
    private static let happyWords: Set<String> = [
        "happy", "cheerful", "energetic", "hype", "hyped", "upbeat", "playful",
        "fun", "funny", "enthusiastic", "enthusiasm", "joyful", "sunny", "bright",
        "lively", "breezy", "excited", "exciting", "party", "punchy", "friendly",
        "smiling", "cheer", "joy", "bubbly", "goofy", "witty",
    ]
}

/// Serializes access to the MLX engine (not Sendable) and loads it lazily
/// on the first render. Loading holds ~1.5 GB of weights in memory until
/// the provider is removed or the app exits.
private actor CaramelSynthesizer {

    private var engine: CaramelEngine?

    private func ensureLoaded() async throws -> CaramelEngine {
        if let engine { return engine }
        guard CaramelModel.isModelInstalled else { throw CaramelDJVoiceError.modelNotInstalled }
        await KokoroDownloadState.shared.begin(.loadingCaramel)
        defer { Task { @MainActor in KokoroDownloadState.shared.end() } }
        do {
            let loaded = try CaramelEngine(modelDirectory: CaramelModel.directory)
            engine = loaded
            return loaded
        } catch {
            throw CaramelDJVoiceError.initializationFailed(error.localizedDescription)
        }
    }

    func render(script: String, voice: String, tone: CaramelTone) async throws -> [Float] {
        let engine = try await ensureLoaded()
        do {
            return try engine.synthesize(script: script, voice: voice, tone: tone)
        } catch {
            throw CaramelDJVoiceError.synthesisFailed(error.localizedDescription)
        }
    }

    func unload() {
        engine = nil
    }
}

/// On-device TTS using Cloudy's Caramel-2 model through MLX Swift
/// (`ThinkOff/Caramel-2-8bit-iPhone`, 1.37 GB, 48 kHz mono).
///
/// Unlike Kokoro/Sherpa, this provider never downloads inside a render: the
/// model is 1.37 GB, so the user stages it explicitly from Settings. When the
/// model is absent or rendering fails, `DJVoiceRouter` falls back to its local
/// floor so the DJ segment is never stalled on a huge transfer.
final class CaramelDJVoice: DJVoiceProtocol, Sendable {

    private let synth = CaramelSynthesizer()

    func renderToFile(script: String, voiceIdentifier: String) async throws -> URL {
        try await renderToFile(script: script, voiceIdentifier: voiceIdentifier, tone: .normal)
    }

    func renderToFile(script: String, voiceIdentifier: String, tone: CaramelTone) async throws -> URL {
        let voice = CaramelVoice.voice(for: voiceIdentifier)
        Log.voice.info("Caramel TTS request (voice=\(voice.rawValue, privacy: .public), tone=\(tone.rawValue, privacy: .public), chars=\(script.count))")
        let started = ContinuousClock.now
        let samples = try await synth.render(script: script, voice: voice.rawValue, tone: tone)
        guard !samples.isEmpty else { throw CaramelDJVoiceError.synthesisFailed("no audio") }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("caf")
        try Self.writeCAF(samples: samples, sampleRate: CaramelEngine.sampleRate, to: outputURL)
        let elapsed = ContinuousClock.now - started
        Log.voice.info("Caramel TTS rendered \(samples.count, privacy: .public) samples in \(String(describing: elapsed), privacy: .public)")
        return outputURL
    }

    // MARK: - Model management

    func prepareModel(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await CaramelModel.install(progress: progress)
    }

    func removeModel() async throws {
        await synth.unload()
        try CaramelModel.removeModel()
        Log.voice.info("Caramel model cache cleared")
    }

    static var isModelInstalled: Bool { CaramelModel.isModelInstalled }

    private static func writeCAF(samples: [Float], sampleRate: Int, to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1) else {
            throw CaramelDJVoiceError.synthesisFailed("cannot create audio format")
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw CaramelDJVoiceError.synthesisFailed("cannot allocate audio buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            buffer.floatChannelData![0].update(from: base, count: samples.count)
        }
        try file.write(from: buffer)
    }
}
