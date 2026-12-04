import CoreML
import FluidAudio
import XCTest
@testable import ParakeetPlugin

final class ParakeetCtcLogProbabilitiesTests: XCTestCase {
    /// The values FluidAudio 0.17.5 computes from the same output: every frame read through
    /// `NSNumber` subscripts, then only the frames that cover the audio kept.
    func testLogProbabilitiesMatchFluidAudioForTheFramesThatCoverTheAudio() throws {
        let frames = 188
        let tokens = 5
        let sampleCount = 54_000  // 3.375 s of a 15 s window
        let layouts: [(shape: [Int], dataType: MLMultiArrayDataType, index: (Int, Int) -> [Int])] = [
            ([1, tokens, 1, frames], .float16, { frame, token in [0, token, 0, frame] }),
            ([1, frames, tokens], .float32, { frame, token in [0, frame, token] }),
        ]
        for layout in layouts {
            let logits = try MLMultiArray(shape: layout.shape.map { NSNumber(value: $0) }, dataType: layout.dataType)
            func key(_ frame: Int, _ token: Int) -> [NSNumber] { layout.index(frame, token).map { NSNumber(value: $0) } }
            // The best token moves with the frame, so a wrong frame index or stride changes the result.
            for frame in 0..<frames {
                for token in 0..<tokens {
                    logits[key(frame, token)] = NSNumber(
                        value: Float((token + frame) % tokens) * 0.5 + Float(frame % 3) * 0.125 * Float(token)
                    )
                }
            }

            let result = try ParakeetCtcLogProbabilities.logProbabilities(
                fromLogits: logits,
                sampleCount: sampleCount,
                blankId: tokens - 1
            )

            let covering = Int(ceil(Double(sampleCount) / (240_000.0 / Double(frames))))
            let expected = CtcKeywordSpotter.applyLogSoftmax(
                rawLogits: (0..<covering).map { frame in (0..<tokens).map { logits[key(frame, $0)].floatValue } },
                blankId: tokens - 1
            )
            XCTAssertEqual(covering, 43)
            XCTAssertEqual(Set(expected.prefix(tokens)).count, tokens)
            XCTAssertEqual(result.logProbs, expected, "\(layout.shape)")
            XCTAssertEqual(result.frameDuration, Double(sampleCount) / Double(covering) / 16_000)
        }
    }

    /// Audio longer than one window is split into windows that overlap by 2 s, and the
    /// overlapping frames are averaged in probability space, as FluidAudio 0.17.5 does.
    func testLongAudioUsesOverlappingWindows() {
        XCTAssertEqual(ParakeetCtcLogProbabilities.windowRanges(sampleCount: 240_000), [0..<240_000])
        XCTAssertEqual(
            ParakeetCtcLogProbabilities.windowRanges(sampleCount: 573_063),
            [0..<240_000, 208_000..<448_000, 416_000..<573_063]
        )

        // 1/16 s per frame: the 2 s overlap is 32 frames.
        let first = ParakeetCtcLogProbabilities.Result(
            logProbs: Array(repeating: [logf(0.2), logf(0.8)], count: 40), frameDuration: 0.0625)
        let second = ParakeetCtcLogProbabilities.Result(
            logProbs: Array(repeating: [logf(0.6), logf(0.4)], count: 40), frameDuration: 0.0625)
        let merged = ParakeetCtcLogProbabilities.merge([first, second])

        XCTAssertEqual(merged.logProbs.count, 48)
        XCTAssertEqual(merged.frameDuration, 0.0625)
        XCTAssertEqual(merged.logProbs[7], first.logProbs[7])
        XCTAssertEqual(merged.logProbs[8][0], logf(0.4), accuracy: 1e-6)
        XCTAssertEqual(merged.logProbs[39][1], logf(0.6), accuracy: 1e-6)
        XCTAssertEqual(merged.logProbs[40], second.logProbs[32])
    }
}
