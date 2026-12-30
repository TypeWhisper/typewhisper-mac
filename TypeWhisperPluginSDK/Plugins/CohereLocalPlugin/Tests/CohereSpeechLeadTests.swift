import Foundation
import TypeWhisperPluginSDK
import XCTest

@testable import CohereLocalPlugin

final class CohereSpeechLeadTests: XCTestCase {
    func testDropsDigitalSilenceUpTo50MillisecondsBeforeTheVoice() {
        let audio = silence(0.3) + voice(1)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 4_000)
    }

    func testDropsANoiseFloorFarBelowTheVoice() {
        // Room noise 70 dB below the voice.
        let audio = noise(0.4, amplitude: 0.3 * 0.000_316) + voice(1)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 5_600)
    }

    func testKeepsRoomNoiseCloseToTheVoice() {
        // Breathing or a room 30 dB below the voice is part of the take.
        let audio = noise(0.4, amplitude: 0.3 * 0.031_6) + voice(1)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 0)
    }

    func testAQuietClickDoesNotStartTheSpeech() {
        // 20 ms click 40 dB below the voice, then silence until the voice at 0.5 s.
        let click = voice(0.02).map { $0 * 0.01 }
        let audio = silence(0.1) + click + silence(0.38) + voice(1)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 7_200)
    }

    func testKeepsAShortSoundBeforeAPause() {
        // 40 ms as loud as the voice could be a short word.
        let audio = voice(0.04) + silence(0.4) + voice(1)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 0)
    }

    func testKeepsAQuietOpeningWhenLouderSpeechFollows() {
        // Only two frames in each group of five clear the new threshold.
        let quiet = voice(4).enumerated().map { index, sample in
            let frame = index / CohereSpeechLead.frameLength
            return sample * (frame % 5 < 2 ? 0.006 : 0.002)
        }
        let audio = quiet + silence(3) + voice(27)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(quiet), 0)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 0)
    }

    func testDropsOnlyTheSilenceBeforeAQuietFirstWord() {
        let quiet = voice(4).map { $0 * 0.002 }
        let start = silence(3) + quiet
        let audio = start + silence(3) + voice(24)

        XCTAssertEqual(CohereSpeechLead.samplesToDrop(start), 47_200)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(audio), 47_200)
    }

    func testLeavesAudioThatStartsWithTheVoice() {
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(voice(1)), 0)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(silence(0.04) + voice(1)), 0)
    }

    func testLeavesALeadThatWouldLoseLessThan50Milliseconds() {
        // 80 ms would lose 30 ms, 120 ms loses 70 ms.
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(silence(0.08) + voice(1)), 0)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(silence(0.12) + voice(1)), 1_120)
    }

    func testLeavesSilenceAndShortAudio() {
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(silence(2)), 0)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop([]), 0)
        XCTAssertEqual(CohereSpeechLead.samplesToDrop(voice(0.05)), 0)
    }

    func testRequestSendsTheAudioFrom50MillisecondsBeforeTheVoice() {
        let samples = silence(0.3) + voice(1)

        let upload = CrispAsrServer.requestAudio(for: audioData(samples))

        XCTAssertEqual(upload.lead, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(upload.wavData, PluginWavEncoder.encode(Array(samples.dropFirst(4_000))))
    }

    func testRequestSendsAudioThatStartsWithTheVoiceUnchanged() {
        let chunk = audioData(voice(1))

        let upload = CrispAsrServer.requestAudio(for: chunk)

        XCTAssertEqual(upload.lead, 0)
        XCTAssertEqual(upload.wavData, chunk.wavData)
    }

    func testTimesCountFromTheStartOfTheChunkAgain() {
        let parsed = (
            result: PluginTranscriptionResult(
                text: "Installed the version.",
                detectedLanguage: "en",
                segments: [PluginTranscriptionSegment(text: "Installed the version.", start: 0.05, end: 1.1)]
            ),
            words: [
                PluginWordTiming(text: "Installed", start: 0.05, end: 0.5),
                PluginWordTiming(text: "the", start: 0.5, end: 0.6),
            ]
        )

        let timed = CrispAsrServer.shifted(parsed, by: 0.25)

        XCTAssertEqual(timed.result.text, "Installed the version.")
        XCTAssertEqual(timed.result.detectedLanguage, "en")
        XCTAssertEqual(timed.result.segments.map(\.start), [0.3])
        XCTAssertEqual(timed.result.segments.map(\.end), [1.35])
        XCTAssertEqual(timed.words.map(\.text), ["Installed", "the"])
        XCTAssertEqual(timed.words.map(\.start), [0.3, 0.75])
        XCTAssertEqual(timed.words.map(\.end), [0.75, 0.85])
    }

    private func audioData(_ samples: [Float]) -> AudioData {
        AudioData(
            samples: samples,
            wavData: PluginWavEncoder.encode(samples),
            duration: Double(samples.count) / 16_000
        )
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    /// A 200 Hz tone with an RMS of about 0.21.
    private func voice(_ seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map {
            0.3 * sin(2 * .pi * 200 * Float($0) / 16_000)
        }
    }

    /// Repeatable noise with the given peak amplitude.
    private func noise(_ seconds: Double, amplitude: Float) -> [Float] {
        var state: UInt32 = 12_345
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return amplitude * (Float(state) / Float(UInt32.max) * 2 - 1)
        }
    }
}
