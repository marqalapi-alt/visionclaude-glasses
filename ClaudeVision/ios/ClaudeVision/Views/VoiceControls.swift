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
            voicePicker
            if voices.isEmpty {
                Text("No matching voice found. iOS will try its default voice. You can download voices in Accessibility settings.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Picker("Voice profile", selection: $preferences.profile) {
                ForEach(VoiceProfile.allCases, id: \.self) { profile in
                    Text(profile.title).tag(profile)
                }
            }
            .pickerStyle(.navigationLink)

            adjustment("Speech rate", $preferences.tuning.rate, SpeechTuning.rates)
            adjustment("Pitch", $preferences.tuning.pitch, SpeechTuning.pitches)
            adjustment("Volume", $preferences.tuning.volume, SpeechTuning.volumes)

            Button(action: togglePreview) {
                Label(speechManager.isPreviewing ? "Stop preview" : "Preview voice",
                      systemImage: speechManager.isPreviewing ? "stop.circle" : "play.circle")
            }
            .disabled(!speechManager.isPreviewing && (isProcessing || speechManager.isSpeaking))

            Button("Reset voice and language to defaults") {
                if speechManager.isPreviewing { speechManager.stopPreview() }
                preferences = SpeechPreferences()
            }
            Text("Profiles adjust the pace, pitch and volume of an Apple voice. Moving a slider saves a Custom profile. Reset restores Italian, Automatic and Natural.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var voicePicker: some View {
        Picker("System voice", selection: $preferences.voiceID) {
            Text(voices.first.map { "Automatic · \(voiceLabel($0))" } ?? "Automatic · System default").tag("")
            ForEach(voices, id: \.identifier) { voice in
                Text(voiceLabel(voice)).tag(voice.identifier)
            }
            if !preferences.voiceID.isEmpty && !voices.contains(where: { $0.identifier == preferences.voiceID }) {
                Text("Unavailable · Using Automatic").tag(preferences.voiceID)
            }
        }
        .pickerStyle(.navigationLink)
        .onChange(of: preferences.language, initial: true) { _, language in
            voices = language.installedVoices
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { voices = preferences.language.installedVoices }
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
