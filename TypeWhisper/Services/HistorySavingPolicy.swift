import Foundation

/// Whether TypeWhisper may add new records to History. Dictation, the Recorder and
/// speaker detection all ask here, so a rule that forbids saving takes effect for all of
/// them. Records that exist already stay readable and can still be deleted.
enum HistorySavingPolicy {
    static func savesNewRecords(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.historyEnabled) as? Bool ?? true
    }
}
