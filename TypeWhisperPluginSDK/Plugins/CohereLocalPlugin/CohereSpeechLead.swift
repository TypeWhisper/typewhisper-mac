import Accelerate
import Foundation

/// The near silence before the first word of a request, which Cohere Transcribe 2 should not
/// hear.
///
/// After such a lead, Transcribe 2 and 2 Nano sometimes write a word nobody said in front of the
/// first one, mostly a subject: "Installed the version." comes out as "He installed the
/// version." The model normalizes its features over the whole clip, so a lead of digital zeros
/// or of a noise floor 60 dB and more below the voice turns into values far from anything it
/// saw in training. Recordings on a Mac often start with 15 to 30 ms of zeros while the input
/// starts, and in a quiet room the floor after them lies that far below the voice.
///
/// With 0.3 s of silence in front of 578 synthetic English sentences, CrispASR wrote an unspoken
/// word in front of 111 of them with Nano and 94 with Transcribe 2 Q5_K. Dropping the lead up to
/// 50 ms before the voice brought that down to 2 and 1. On 1,180 benchmark clips and 4,470 runs
/// with Dictionary terms the word error rate stayed within 0.04 points.
enum CohereSpeechLead {
    static let sampleRate = 16_000
    /// 20 ms at 16 kHz.
    static let frameLength = 320
    /// A later peak can push quiet words below the voice threshold. After 400 ms
    /// of possible speech, trim only digital silence before the first sound.
    private static let maximumNoiseFrames = 20
    /// A frame counts as voice within this many dB of the loudest frame.
    static let decibelsBelowPeak: Float = 50
    /// Voice frames in a row that mark the start of speech, so a single click does not.
    static let voiceFramesInARow = 3
    /// The lead kept in front of the voice, 50 ms at 16 kHz, so the first sound is not cut.
    static let keptLead = 800
    /// Less than this, 50 ms at 16 kHz, is not worth dropping.
    static let shortestDrop = 800
    /// A sound before the voice within this many dB of the loudest frame keeps the whole lead.
    static let decibelsBelowPeakForASound: Float = 30

    /// How many samples at the start of 16 kHz `samples` lie before the voice, less the 50 ms
    /// kept in front of it. 0 when that is less than 50 ms, when a loud sound comes before the
    /// voice, or when the audio has no voice.
    static func samplesToDrop(_ samples: [Float]) -> Int {
        let frameCount = samples.count / frameLength
        guard frameCount >= voiceFramesInARow else { return 0 }
        var levels = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { audio in
            levels.withUnsafeMutableBufferPointer { level in
                guard let audio = audio.baseAddress,
                      let level = level.baseAddress else { return }
                for frame in 0..<frameCount {
                    vDSP_rmsqv(
                        audio + frame * frameLength,
                        1,
                        level + frame,
                        vDSP_Length(frameLength)
                    )
                }
            }
        }
        guard let peak = levels.max(), peak > 0 else { return 0 }
        let threshold = peak * pow(10, -decibelsBelowPeak / 20)
        var voiceFrames = 0
        for (frame, level) in levels.enumerated() {
            voiceFrames = level >= threshold ? voiceFrames + 1 : 0
            if voiceFrames == voiceFramesInARow {
                let firstVoiceFrame = frame + 1 - voiceFramesInARow
                let firstSound = levels[..<firstVoiceFrame].firstIndex { $0 > 0 } ?? firstVoiceFrame
                let start = firstVoiceFrame - firstSound > maximumNoiseFrames
                    ? firstSound : firstVoiceFrame
                let drop = start * frameLength - keptLead
                guard drop >= shortestDrop else { return 0 }
                let sound = peak * pow(10, -decibelsBelowPeakForASound / 20)
                let loudest = levels[..<firstVoiceFrame].max() ?? 0
                return loudest >= sound ? 0 : drop
            }
        }
        return 0
    }
}
