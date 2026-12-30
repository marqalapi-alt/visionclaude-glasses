import AVFoundation
import Foundation

enum SpeechLanguage: String, Codable, CaseIterable {
    case italian = "it-IT"
    case english = "en-US"
    case spanish = "es-ES"

    var title: String {
        switch self {
        case .italian: return "Italiano (Italia)"
        case .english: return "English (US)"
        case .spanish: return "Español (España)"
        }
    }

    var sample: String {
        switch self {
        case .italian: return "Buongiorno. La tua voce è pronta. Come posso aiutarti oggi?"
        case .english: return "Good morning. Your voice is ready. How can I help you today?"
        case .spanish: return "Buenos días. Tu voz está lista. ¿Cómo puedo ayudarte hoy?"
        }
    }

    func recognitionHints(for word: String) -> [String] {
        let name = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        switch self {
        case .italian: return [name, "Ehi \(name)", "Ciao \(name)", "Hey \(name)"]
        case .english: return [name, "Hey \(name)"]
        case .spanish: return [name, "Oye \(name)", "Hola \(name)", "Hey \(name)"]
        }
    }

    var installedVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter {
            $0.identifier.hasPrefix("com.apple.")
                && $0.language.replacingOccurrences(of: "_", with: "-").lowercased() == rawValue.lowercased()
                && !$0.voiceTraits.contains(.isPersonalVoice)
        }.sorted { lhs, rhs in
            let left = lhs.voiceTraits.contains(.isNoveltyVoice)
            let right = rhs.voiceTraits.contains(.isNoveltyVoice)
            if left != right { return !left }
            if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

enum VoiceProfile: String, Codable, CaseIterable {
    case natural, elegant, robotic, custom

    var usesEffects: Bool { self == .elegant || self == .robotic }

    var title: String {
        switch self {
        case .natural: return "Natural"
        case .elegant: return "JARVIS · Refined"
        case .robotic: return "ULTRON · Metallic"
        case .custom: return "Custom"
        }
    }
}

struct SpeechTuning: Codable, Equatable {
    static let rates: ClosedRange<Float> = 0.3...0.7
    static let pitches: ClosedRange<Float> = 0.5...2
    static let volumes: ClosedRange<Float> = 0...1

    var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    var pitch: Float = 1
    var volume: Float = 1

    var bounded: SpeechTuning {
        SpeechTuning(rate: min(max(rate, Self.rates.lowerBound), Self.rates.upperBound),
                     pitch: min(max(pitch, Self.pitches.lowerBound), Self.pitches.upperBound),
                     volume: min(max(volume, Self.volumes.lowerBound), Self.volumes.upperBound))
    }
}

struct SpeechPreferences: Codable, Equatable {
    var language: SpeechLanguage = .italian
    var profile: VoiceProfile = .natural
    private var voiceIDs: [String: String] = [:]
    private var custom = SpeechTuning()
    // Optional keys preserve the original synthesized Codable layout on upgrade.
    var outputLanguage: SpeechLanguage?
    private var characterTuning: [String: SpeechTuning]?

    var spokenLanguage: SpeechLanguage { outputLanguage ?? language }

    private var voiceKey: String {
        profile.usesEffects ? profile.rawValue + "." + spokenLanguage.rawValue : spokenLanguage.rawValue
    }

    func automaticVoice(in voices: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
        // The list is already ordered by quality. Never guess gender from a name.
        if profile.usesEffects, let male = voices.first(where: {
            $0.gender == .male && !$0.voiceTraits.contains(.isNoveltyVoice)
        }) { return male }
        return voices.first
    }

    func selectedVoice(in voices: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
        voices.first { $0.identifier == voiceID } ?? automaticVoice(in: voices)
    }

    mutating func resetProfile() {
        guard profile.usesEffects else { return }
        let prefix = profile.rawValue + "."
        voiceIDs = voiceIDs.filter { !$0.key.hasPrefix(prefix) }
        characterTuning?[profile.rawValue] = nil
    }

    var voiceID: String {
        get { voiceIDs[voiceKey] ?? "" }
        set { voiceIDs[voiceKey] = newValue.isEmpty ? nil : newValue }
    }

    // Tuning a character keeps its effects and leaves the other profiles alone.
    var tuning: SpeechTuning {
        get {
            if profile.usesEffects, let saved = characterTuning?[profile.rawValue] {
                return saved.bounded
            }
            switch profile {
            case .natural: return SpeechTuning()
            case .elegant: return SpeechTuning(rate: 0.47, pitch: 0.92, volume: 0.95)
            case .robotic: return SpeechTuning(rate: 0.43, pitch: 0.80, volume: 1)
            case .custom: return custom.bounded
            }
        }
        set {
            if profile.usesEffects {
                if characterTuning == nil { characterTuning = [:] }
                characterTuning?[profile.rawValue] = newValue.bounded
            } else {
                custom = newValue.bounded
                profile = .custom
            }
        }
    }

    func utterance(for text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        // Resolve again at playback in case a download was removed since selection.
        utterance.voice = selectedVoice(in: spokenLanguage.installedVoices)
        if utterance.voice == nil, let fallback = AVSpeechSynthesisVoice(language: spokenLanguage.rawValue),
           fallback.identifier.hasPrefix("com.apple."), !fallback.voiceTraits.contains(.isPersonalVoice) {
            utterance.voice = fallback
        }
        let settings = tuning
        utterance.rate = settings.rate
        utterance.pitchMultiplier = settings.pitch
        utterance.volume = settings.volume
        return utterance
    }
}
