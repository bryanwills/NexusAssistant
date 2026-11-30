import SwiftUI
import Observation

@Observable
final class AppSettings {
    static let shared = AppSettings()

    @ObservationIgnored private let defaults: UserDefaults

    var serverURL: String { didSet { defaults.set(serverURL, forKey: "serverURL") } }
    var defaultModel: String { didSet { defaults.set(defaultModel, forKey: "defaultModel") } }
    var userName: String { didSet { defaults.set(userName, forKey: "userName") } }
    var aboutMe: String { didSet { defaults.set(aboutMe, forKey: "aboutMe") } }
    var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: "systemPrompt") } }
    var temperature: Double { didSet { defaults.set(temperature, forKey: "temperature") } }
    var flavor: CatppuccinFlavor { didSet { defaults.set(flavor.rawValue, forKey: "flavor") } }
    var hapticsEnabled: Bool { didSet { defaults.set(hapticsEnabled, forKey: "hapticsEnabled") } }

    // Voice
    /// Seconds of silence after speech before the utterance is sent to the model.
    var silenceTimeout: Double { didSet { defaults.set(silenceTimeout, forKey: "silenceTimeout") } }
    var speakResponses: Bool { didSet { defaults.set(speakResponses, forKey: "speakResponses") } }
    /// AVSpeechSynthesisVoice identifier; empty = best available system voice.
    var voiceIdentifier: String { didSet { defaults.set(voiceIdentifier, forKey: "voiceIdentifier") } }
    /// AVSpeechUtterance rate (0...1, system default ≈ 0.5).
    var speechRate: Double { didSet { defaults.set(speechRate, forKey: "speechRate") } }
    var wakeWordEnabled: Bool { didSet { defaults.set(wakeWordEnabled, forKey: "wakeWordEnabled") } }
    var wakePhrase: String { didSet { defaults.set(wakePhrase, forKey: "wakePhrase") } }

    // Tools
    /// Let the model call tools (tasks, memory, time) when the model supports it.
    var toolsEnabled: Bool { didSet { defaults.set(toolsEnabled, forKey: "toolsEnabled") } }
    /// SearXNG instance used by `web_search` (must have the JSON format enabled). Empty = DuckDuckGo fallback.
    var searxngURL: String { didSet { defaults.set(searxngURL, forKey: "searxngURL") } }
    /// Let thinking models reason before answering. Off = faster replies (Ollama `think: false`).
    var thinkingEnabled: Bool { didSet { defaults.set(thinkingEnabled, forKey: "thinkingEnabled") } }
    /// After each reply, quietly extract durable facts about the user into Memory.
    var autoMemoryEnabled: Bool { didSet { defaults.set(autoMemoryEnabled, forKey: "autoMemoryEnabled") } }

    // Text-to-speech engine
    var ttsEngine: TTSEngine { didSet { defaults.set(ttsEngine.rawValue, forKey: "ttsEngine") } }
    /// Base URL of an OpenAI-compatible TTS server (e.g. Kokoro-FastAPI at http://100.73.71.29:8880).
    var ttsServerURL: String { didSet { defaults.set(ttsServerURL, forKey: "ttsServerURL") } }
    var ttsModel: String { didSet { defaults.set(ttsModel, forKey: "ttsModel") } }
    var ttsVoice: String { didSet { defaults.set(ttsVoice, forKey: "ttsVoice") } }

    static let defaultSystemPrompt = "You are Nexus, a helpful, concise personal assistant."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        serverURL = defaults.string(forKey: "serverURL") ?? "http://100.73.71.29:11434"
        defaultModel = defaults.string(forKey: "defaultModel") ?? "qwen3.5:9b"
        userName = defaults.string(forKey: "userName") ?? ""
        aboutMe = defaults.string(forKey: "aboutMe") ?? ""
        systemPrompt = defaults.string(forKey: "systemPrompt") ?? Self.defaultSystemPrompt
        temperature = defaults.object(forKey: "temperature") as? Double ?? 0.7
        flavor = defaults.string(forKey: "flavor").flatMap(CatppuccinFlavor.init(rawValue:)) ?? .mocha
        hapticsEnabled = defaults.object(forKey: "hapticsEnabled") as? Bool ?? true
        silenceTimeout = defaults.object(forKey: "silenceTimeout") as? Double ?? 1.5
        speakResponses = defaults.object(forKey: "speakResponses") as? Bool ?? true
        voiceIdentifier = defaults.string(forKey: "voiceIdentifier") ?? ""
        speechRate = defaults.object(forKey: "speechRate") as? Double ?? 0.54
        wakeWordEnabled = defaults.object(forKey: "wakeWordEnabled") as? Bool ?? false
        wakePhrase = defaults.string(forKey: "wakePhrase") ?? "hey nexus"
        toolsEnabled = defaults.object(forKey: "toolsEnabled") as? Bool ?? true
        searxngURL = defaults.string(forKey: "searxngURL") ?? "http://100.73.71.29:8888"
        thinkingEnabled = defaults.object(forKey: "thinkingEnabled") as? Bool ?? false
        autoMemoryEnabled = defaults.object(forKey: "autoMemoryEnabled") as? Bool ?? true
        ttsEngine = defaults.string(forKey: "ttsEngine").flatMap(TTSEngine.init(rawValue:)) ?? .system
        ttsServerURL = defaults.string(forKey: "ttsServerURL") ?? "http://100.73.71.29:8880"
        ttsModel = defaults.string(forKey: "ttsModel") ?? "kokoro"
        ttsVoice = defaults.string(forKey: "ttsVoice") ?? "bm_george"
    }

    var baseURL: URL? {
        var raw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty else { return nil }
        if !raw.contains("://") { raw = "http://" + raw }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host() != nil else { return nil }
        return url
    }

    func composedSystemPrompt() -> String {
        var prompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty { prompt = Self.defaultSystemPrompt }
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { prompt += "\n\nThe user's name is \(name)." }
        let about = aboutMe.trimmingCharacters(in: .whitespacesAndNewlines)
        if !about.isEmpty { prompt += "\n\nAbout the user:\n\(about)" }
        prompt += "\n\nCurrent date: \(Date().formatted(date: .complete, time: .shortened))."
        return prompt
    }
}

enum TTSEngine: String, CaseIterable, Identifiable {
    /// Apple voices on the iPhone (best with a downloaded Premium/Enhanced voice).
    case system
    /// Neural voices from an OpenAI-compatible `/v1/audio/speech` server on your network.
    case server

    var id: String { rawValue }
    var label: String { self == .system ? "iPhone voice" : "Neural voice (server)" }
}
