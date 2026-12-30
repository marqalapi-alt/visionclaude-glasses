"""Offline source contracts and signal-model checks. Run with Python 3, no SDK.
These do not execute Swift, AVFoundation or the speech recognizer.
"""
from pathlib import Path
import math
import re
import unicodedata
import unittest

APP = Path(__file__).resolve().parents[1] / "ClaudeVision"


def source(name):
    return (APP / (name + ".swift")).read_text(encoding="utf-8")


prefs = source("Models/SpeechPreferences")
manager = source("Services/SpeechManager")
engine = source("Services/CharacterVoiceEngine")
session = source("ViewModels/SessionViewModel")
controls = source("Views/VoiceControls")


class VoiceContracts(unittest.TestCase):
    def test_legacy_keys_and_independent_languages(self):
        config = source("Models/ClaudeConfig")
        self.assertIn("try? c.decode(SpeechPreferences.self", config)
        for key in ["wakeWord", "listenMode", "gatewayHost", "gatewayPort", "awayHost", "channelToken"]:
            self.assertIn("forKey: ." + key, config)
        self.assertIn("var language: SpeechLanguage = .italian", prefs)
        self.assertIn("var outputLanguage: SpeechLanguage?", prefs)
        self.assertIn("outputLanguage ?? language", prefs)
        self.assertIn("language: config.speech.language", session)
        self.assertIn("preferences.spokenLanguage.sample", manager)
        self.assertIn("SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))", manager)
        self.assertEqual(set(re.findall(r'case \w+ = "([a-z]+-[A-Z]+)"', prefs)), {"it-IT", "en-US", "es-ES"})

    def test_tuning_and_voice_selection(self):
        self.assertIn("characterTuning?[profile.rawValue] = newValue.bounded", prefs)
        self.assertIn('profile.rawValue + "." + spokenLanguage.rawValue', prefs)
        self.assertIn("$0.gender == .male", prefs)
        self.assertIn("!$0.voiceTraits.contains(.isPersonalVoice)", prefs)
        self.assertIn('identifier.hasPrefix("com.apple.")', prefs)
        self.assertIn("?? automaticVoice(in: voices)", prefs)
        for field in ("pitch", "rate", "volume"):
            self.assertIn("$preferences.tuning." + field, controls)
        self.assertIn("$preferences.outputLanguage", controls)
        self.assertIn("speechManager.voiceNotice", controls)

    def test_no_voice_network_or_route_changes(self):
        for text in [manager, prefs, controls, engine]:
            for forbidden in ("URLSession", "https://", "setCategory(", "setPreferredInput(", "overrideOutputAudioPort("):
                self.assertNotIn(forbidden, text)
        self.assertNotIn("AVAudioSession", engine)
        self.assertNotIn("inputNode", engine)
        self.assertNotIn("playRemoteAudio", session)
        self.assertEqual(session.count("speakReply("), 4)

    def test_preview_and_late_callbacks(self):
        speak = manager.split("func speak(", 1)[1].split("func stopPreview()", 1)[0]
        self.assertLess(speak.index("stopListening()"), speak.index("engine.play("))
        self.assertIn("self.activeUtterance === utterance", speak)
        self.assertIn("self.recognitionRequest === request", manager)
        self.assertIn("self.silenceTimer === timer", manager)
        self.assertIn("!self.speechManager.isPreviewing", session)
        self.assertEqual(manager.count("characterEngine?.stop()"), 2)
        self.assertIn("guard ended, pending == 0", engine)
        self.assertIn(".dataPlayedBack", engine)
        self.assertIn("completion = nil", engine)
        self.assertIn("finish(started ? .interrupted : .unavailable)", engine)
        self.assertIn("case .unavailable:", speak)
        self.assertNotIn("startListening(followUp:", session.split("speechManager.onPreviewFinished =", 1)[1]
                         .split("speechManager.onSpeechFinished =", 1)[0])

    def test_camera_and_jarvis(self):
        self.assertIn('var wakeWord: String = "JARVIS"', source("Models/ClaudeConfig"))
        pattern = next(line for line in session.splitlines() if 'let pattern = "^' in line)
        parts = re.findall(r'"([^"]*)"', pattern)
        wake = re.compile((parts[0] + "jarvis" + parts[-1]).replace("\\\\", "\\"), re.I)
        for command in ["Jarvis", "Ehi JARVIS, guarda", "Ciao, Jarvis!", "Hey Jarvis", "Oye Jarvis", "Hola Jarvis"]:
            self.assertIsNotNone(wake.match(command))
        for sentence in ["Jarvison", "Parlo di Jarvis", "ciao"]:
            self.assertIsNone(wake.match(sentence))
        self.assertIn("lookRequested || HomeAssistantClient.pointsAtSomething(text)", session)
        self.assertIn("HomeAssistantClient.pointsAtSomething(partial)", session)
        self.assertIn("self?.lookPressed(source)", session)
        table = source("Services/HomeAssistantClient").split("let italianVisualPhrases = [", 1)[1].split("]", 1)[0]
        triggers = re.findall('"([^"]+)"', table)

        def visual(sentence):
            folded = unicodedata.normalize("NFD", sentence.casefold())
            text = " ".join(re.findall("[a-z]+", "".join(c for c in folded if not unicodedata.combining(c))))
            return any(" " + phrase + " " in " " + text + " " for phrase in triggers)

        for sentence in ["Cosa vedi?", "Che cos\u2019\u00e8 questo?", "Leggi l'etichetta", "Attiva la fotocamera",
                         "Cosa c'\u00e8 scritto?", "Guarda qui", "Descrivi la scena", "Cosa ho in mano?"]:
            self.assertTrue(visual(sentence), sentence)
        for sentence in ["Che ore sono?", "Mi riguarda?", "Che tempo far\u00e0 questa sera?", "Accendi la luce"]:
            self.assertFalse(visual(sentence), sentence)

    def test_resonance_design(self):
        # Ideal feedback model, without the extra attenuation of the low-pass.
        def value(key):
            return float(re.search(r"metal\." + key + r" = ([0-9.]+)", engine).group(1))

        delay = value("delayTime")
        feedback = value("feedback") / 100
        wet = value("wetDryMix") / 100
        tail = float(re.search(r"deadline: \.now\(\) \+ ([0-9.]+)", engine).group(1))
        self.assertTrue(0 < delay < 0.025 and 0 < wet < 0.5 and 0 < feedback < 1)
        self.assertLess(wet * feedback ** (math.floor(tail / delay) - 1), 0.001)
        peak = 1 - wet + wet / (1 - feedback)
        trough = 1 - wet - wet / (1 + feedback)
        self.assertGreater(20 * math.log10(peak / trough), 3)
        self.assertLess(value("lowPassCutoff"), 8000 / 2)
        self.assertIn("if robotic {", engine)
        self.assertIn("graph.connect(eq, to: metal", engine)
        self.assertIn("graph.connect(eq, to: graph.mainMixerNode", engine)


if __name__ == "__main__":
    unittest.main()
