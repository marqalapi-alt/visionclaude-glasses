import AVFoundation
import SwiftUI

struct VoiceControls: View {
    @Binding var preferences: SpeechPreferences
    @ObservedObject var speechManager: SpeechManager
    let isProcessing: Bool
    let togglePreview: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var voices: [AVSpeechSynthesisVoice] = []

    var body: some View {
        Group {
            Picker("Spoken language", selection: $preferences.outputLanguage) {
                Text("Match recognition").tag(nil as SpeechLanguage?)
                ForEach(SpeechLanguage.allCases, id: \.self) { language in
                    Text(language.title).tag(Optional(language))
                }
            }
            Text("Sets pronunciation and preview language. Ask for a reply in that language to change the answer text.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Picker("Voice profile", selection: $preferences.profile) {
                ForEach(VoiceProfile.allCases, id: \.self) { profile in
                    Text(profile.title).tag(profile)
                }
            }
            .pickerStyle(.navigationLink)

            voicePicker
            engineStatus

            Group {
                adjustment("Speech rate", $preferences.tuning.rate, SpeechTuning.rates)
                adjustment("Pitch", $preferences.tuning.pitch, SpeechTuning.pitches)
                adjustment("Volume", $preferences.tuning.volume, SpeechTuning.volumes)
            }

            Button(action: togglePreview) {
                Label(speechManager.isPreviewing ? "Stop preview" : "Preview voice",
                      systemImage: speechManager.isPreviewing ? "stop.circle" : "play.circle")
            }
            .disabled(!speechManager.isPreviewing && (isProcessing || speechManager.isSpeaking))

            Group {
                if preferences.profile.usesEffects {
                    Button("Reset current profile") {
                        if speechManager.isPreviewing { speechManager.stopPreview() }
                        preferences.resetProfile()
                    }
                }
                Button("Reset voice and language to defaults") {
                    if speechManager.isPreviewing { speechManager.stopPreview() }
                    preferences = SpeechPreferences()
                }
            }
            Text("JARVIS and ULTRON save tuning separately, with a voice choice for each language. Adjusting Natural creates a Custom profile. Full reset restores Italian, Automatic and Natural.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var engineStatus: some View {
        let voice = preferences.selectedVoice(in: voices)
        let effects = preferences.profile.usesEffects
        let missing = voice == nil
        let name = preferences.profile == .robotic ? "Metallic resonance" : "Warm equalization"
        return VStack(alignment: .leading, spacing: 5) {
            Label(missing ? "System fallback" : (effects ? "\(name) · On device" : "Apple speech · On device"),
                  systemImage: missing ? "exclamationmark.triangle" : "waveform")
                .font(.subheadline.weight(.medium))
            if let voice {
                Text("\(voiceLabel(voice)) · \(preferences.spokenLanguage.rawValue)")
                if effects && voice.gender != .male {
                    Text("This voice is not marked male. Automatic prefers a male voice when installed.")
                }
            } else {
                Text("No matching voice found. iOS will try its default. Download voices in Accessibility settings.")
            }
            if let message = speechManager.voiceNotice {
                Text(message).foregroundStyle(.orange)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    private var voicePicker: some View {
        Picker("System voice", selection: $preferences.voiceID) {
            Text(preferences.automaticVoice(in: voices).map { "Automatic · \(voiceLabel($0))" } ?? "Automatic · System default").tag("")
            ForEach(voices, id: \.identifier) { voice in
                Text(voiceLabel(voice)).tag(voice.identifier)
            }
            if !preferences.voiceID.isEmpty && !voices.contains(where: { $0.identifier == preferences.voiceID }) {
                Text("Unavailable · Using Automatic").tag(preferences.voiceID)
            }
        }
        .pickerStyle(.navigationLink)
        .onChange(of: preferences.spokenLanguage, initial: true) { _, language in
            voices = language.installedVoices
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { voices = preferences.spokenLanguage.installedVoices }
        }
    }

    private func voiceLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: return "\(voice.name) · Premium"
        case .enhanced: return "\(voice.name) · Enhanced"
        default: return voice.name
        }
    }

    private func adjustment(_ title: String, _ value: Binding<Float>, _ bounds: ClosedRange<Float>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: bounds, step: 0.01) { Text(title) }
        }
    }
}
