import Foundation
import OSLog

/// Owns background preparation without taking the host's inference gate.
final class GigaAMAdaptivePreparation<Value: Sendable>: @unchecked Sendable {
    struct Ready: Sendable {
        let value: Value
        fileprivate let generation: UUID
    }

    private let lock = NSLock()
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var prepared: Ready?
    private var failed = false
    private let logger = Logger(subsystem: "com.typewhisper.gigaam", category: "adaptive-coreml")

    enum State: Sendable {
        case idle, preparing, ready, failed
    }

    var state: State {
        lock.withLock {
            if prepared != nil { return .ready }
            if task != nil { return .preparing }
            return failed ? .failed : .idle
        }
    }

    var ready: Ready? { lock.withLock { prepared } }

    @discardableResult
    func start(_ prepare: @escaping @Sendable () async throws -> Value) -> Task<Void, Never>? {
        lock.withLock {
            guard task == nil, prepared == nil, !failed else { return nil }
            let generation = self.generation
            let task = Task.detached(priority: .utility) { [weak self] in
                do {
                    try Task.checkCancellation()
                    let value = try await prepare()
                    try Task.checkCancellation()
                    self?.finish(value, generation: generation)
                } catch is CancellationError {
                    self?.finishCancellation(generation: generation)
                } catch {
                    self?.finish(nil, generation: generation)
                }
            }
            self.task = task
            return task
        }
    }

    private func finish(_ value: Value?, generation: UUID) {
        lock.withLock {
            guard self.generation == generation else { return }
            prepared = value.map { Ready(value: $0, generation: generation) }
            task = nil
            failed = value == nil
            if failed {
                logger.notice("Core ML preparation failed; using ONNX for this model load.")
            } else {
                logger.info("Adaptive Core ML prepared")
            }
        }
    }

    private func finishCancellation(generation: UUID) {
        lock.withLock {
            guard self.generation == generation else { return }
            task = nil
        }
    }

    func reject(_ result: Ready) {
        lock.withLock {
            guard generation == result.generation, prepared != nil else { return }
            prepared = nil
            failed = true
            logger.notice("Core ML inference failed; using ONNX for subsequent requests.")
        }
    }

    #if SWIFT_PACKAGE
    func wait() async -> Bool {
        let pending = lock.withLock { task }
        await pending?.value
        return ready != nil
    }
    #endif

    func reset() {
        lock.withLock {
            generation = UUID()
            task?.cancel()
            task = nil
            prepared = nil
            failed = false
        }
    }
}
