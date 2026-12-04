import Foundation
import os

// Use macOS's rotating unified log, not a second log file. Never pass user content or raw errors here.
enum DictationDiagnostics {
    static let version = "0.1.5"
    static let lifecycle = Logger(subsystem: "com.kazim.typewhisper.codex-dictation", category: "Lifecycle")
    static let transcription = Logger(subsystem: "com.kazim.typewhisper.codex-dictation", category: "Transcription")

    static func describeFailure(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let error = error as? CodexDictationError {
            switch error {
            case .consentRequired: return "consent_required"
            case .invalidCodexHome: return "invalid_codex_home"
            case .signInRequired: return "local_sign_in_unavailable"
            case .signInExpired: return "sign_in_rejected"
            case .accessDenied: return "access_denied"
            case .rateLimited: return "rate_limited"
            case .noAudio: return "no_audio"
            case .audioTooLarge: return "audio_too_large"
            case .translationUnavailable: return "translation_unavailable"
            case .invalidResponse: return "invalid_response"
            case .http(let status): return "http_\(status)"
            }
        }
        if let error = error as? URLError {
            if error.code == .cancelled { return "cancelled" }
            return "network_\(error.code.rawValue)"
        }
        return "other_error"
    }

    static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let interval = start.duration(to: .now).components
        return interval.seconds * 1_000 + interval.attoseconds / 1_000_000_000_000_000
    }
}
