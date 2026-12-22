import Accelerate
import Foundation

/// Greedy single-layer RNN-T using the matching FP32 E2E head, not the
/// differently projected ONNX Advance input.
struct GigaAMAdaptiveDecoder {
    static let width = 320
    static let vocabularySize = 1_024
    static let shapes = [[1_025, 320], [1_280, 320], [1_280, 320], [1_280], [1_280],
                         [320, 768], [320], [320, 320], [320], [1_025, 320], [1_025]]
    private let tensors: [[Float]]
    private let pieces: [String]
    private let unknownText: String

    init(weights: [Float], pieces: [String], unknownText: String) throws {
        let sizes = Self.shapes.map { $0.reduce(1, *) }
        guard pieces.count == Self.vocabularySize, weights.count == sizes.reduce(0, +) else {
            throw GigaAMAdaptiveError.invalidAsset("RNN-T head")
        }
        var offset = 0
        tensors = sizes.map { size in
            defer { offset += size }
            return Array(weights[offset..<(offset + size)])
        }
        self.pieces = pieces
        self.unknownText = unknownText
    }

    private func product(_ matrix: [Float], _ vector: [Float], into result: inout [Float]) {
        vDSP_mmul(matrix, 1, vector, 1, &result, 1, vDSP_Length(result.count), 1, vDSP_Length(vector.count))
    }

    /// One decoder state per recording; an encoder-window boundary is not an utterance boundary.
    struct Session {
        var cell = [Float](repeating: 0, count: GigaAMAdaptiveDecoder.width)
        var hidden = [Float](repeating: 0, count: GigaAMAdaptiveDecoder.width)
        var prediction = [Float]()
        var started = false
    }

    func tokens(in encoded: [Float], frames: Int) throws -> [Int] {
        var session = Session()
        return try tokens(in: encoded, frames: frames, session: &session)
    }

    func tokens(in encoded: [Float], frames: Int, session: inout Session) throws -> [Int] {
        let width = Self.width
        let encodedWidth = GigaAMAdaptivePolicy.encoderWidth
        let vocabulary = Self.vocabularySize
        guard frames > 0, encoded.count == encodedWidth * frames else { throw GigaAMAdaptiveError.invalidTensor }
        var projected = [Float](repeating: 0, count: width * frames)
        vDSP_mmul(tensors[5], 1, encoded, 1, &projected, 1,
                  vDSP_Length(width), vDSP_Length(frames), vDSP_Length(encodedWidth))
        var state = session.cell
        var hidden = session.hidden
        var prediction = session.started ? session.prediction : tensors[8]
        var gates = [Float](repeating: 0, count: 4 * width)
        var embeddingGates = gates
        var joint = hidden
        var logits = [Float](repeating: 0, count: vocabulary + 1)

        func advance(_ token: Int) {
            product(tensors[2], hidden, into: &gates)
            if token != vocabulary {
                let start = token * width
                product(tensors[1], Array(tensors[0][start..<(start + width)]), into: &embeddingGates)
            }
            for i in gates.indices {
                gates[i] += tensors[3][i] + tensors[4][i]
                if token != vocabulary { gates[i] += embeddingGates[i] }
            }
            for i in 0..<width {
                let input = Self.sigmoid(gates[i])
                let forget = Self.sigmoid(gates[width + i])
                let candidate = tanhf(gates[2 * width + i])
                let output = Self.sigmoid(gates[3 * width + i])
                state[i] = forget * state[i] + input * candidate
                hidden[i] = output * tanhf(state[i])
            }
            product(tensors[7], hidden, into: &prediction)
            for i in 0..<width { prediction[i] += tensors[8][i] }
        }

        // Blank uses a zero embedding initially. It never advances the RNN state
        // inside the loop; only a nonblank token changes the prediction.
        if !session.started { advance(vocabulary) }
        var tokens: [Int] = []
        for frame in 0..<frames {
            if frame.isMultiple(of: 16) { try Task.checkCancellation() }
            for _ in 0..<3 {
                for i in 0..<width {
                    joint[i] = max(0, projected[i * frames + frame] + tensors[6][i] + prediction[i])
                }
                product(tensors[9], joint, into: &logits)
                var token = 0
                var score = -Float.infinity
                for i in logits.indices {
                    let value = logits[i] + tensors[10][i]
                    if value > score { score = value; token = i }
                }
                if token == vocabulary { break }
                tokens.append(token)
                advance(token)
            }
        }
        session = Session(cell: state, hidden: hidden, prediction: prediction, started: true)
        return tokens
    }

    func text(for tokens: [Int]) -> String {
        tokens.map { $0 == 0 ? unknownText : pieces[$0] }
            .joined()
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sigmoid(_ value: Float) -> Float { 1 / (1 + expf(-value)) }
}
