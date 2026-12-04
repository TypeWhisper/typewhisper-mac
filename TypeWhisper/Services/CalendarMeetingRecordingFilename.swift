import Foundation

enum CalendarMeetingRecordingFilename {
    private static let maximumTitleGraphemes = 120
    private static let maximumTitleUTF8Bytes = 200
    private static let maximumFilenameUTF8Bytes = 255

    static func preferredBaseName(title: String, date: Date = Date()) -> String {
        let datePrefix = datePrefixString(for: date)
        let sanitizedTitle = sanitizeTitle(title)
        if sanitizedTitle.isEmpty {
            return "\(datePrefix) - Recording"
        }
        return "\(datePrefix) - \(sanitizedTitle)"
    }

    static func sanitizedBaseName(_ value: String, fallbackDate: Date = Date()) -> String {
        let normalized = normalize(value)
        return normalized.isEmpty ? "Recording \(timestampString(for: fallbackDate))" : normalized
    }

    static func availableURL(
        in directory: URL,
        preferredBaseName: String,
        fileExtension: String,
        fallbackDate: Date = Date(),
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:),
        fileNamesInDirectory: (URL) -> [String] = {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []
        }
    ) -> URL {
        let baseName = sanitizedBaseName(preferredBaseName, fallbackDate: fallbackDate)
        // A recording's `.txt`, `.recording-id.json` and other files keep its name taken after
        // its audio was moved away. A new recording with that name would take over the earlier
        // recording's ID and overwrite its files (#1774).
        let existingNames = fileNamesInDirectory(directory)
            .filter { !$0.hasPrefix(".") }
            .map(comparableFileName)
        let isNameTakenByRecordingFiles = { (candidateName: String) in
            let name = comparableFileName(candidateName)
            return existingNames.contains { $0 == name || $0.hasPrefix(name + ".") }
        }
        var suffix = 1
        while true {
            let collisionSuffix = suffix == 1 ? "" : " \(suffix)"
            let extensionByteCount = fileExtension.isEmpty ? 0 : fileExtension.utf8.count + 1
            let baseNameByteLimit = max(
                1,
                maximumFilenameUTF8Bytes - extensionByteCount - collisionSuffix.utf8.count
            )
            let truncatedBaseName = prefix(
                baseName,
                fittingUTF8ByteCount: baseNameByteLimit
            )
            let candidateName = truncatedBaseName + collisionSuffix
            let candidate = directory
                .appendingPathComponent(candidateName)
                .appendingPathExtension(fileExtension)
            if !fileExists(candidate.path), !isNameTakenByRecordingFiles(candidateName) {
                return candidate
            }
            suffix += 1
        }
    }

    /// File systems may ignore case and Unicode normalization, so names that differ only in
    /// those count as the same.
    private static func comparableFileName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    private static func sanitizeTitle(_ title: String) -> String {
        let graphemeLimited = String(normalize(title).prefix(maximumTitleGraphemes))
        return prefix(graphemeLimited, fittingUTF8ByteCount: maximumTitleUTF8Bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func prefix(
        _ value: String,
        fittingUTF8ByteCount maximumByteCount: Int
    ) -> String {
        var byteCount = 0
        var result = ""
        for character in value {
            let characterByteCount = String(character).utf8.count
            guard byteCount + characterByteCount <= maximumByteCount else { break }
            result.append(character)
            byteCount += characterByteCount
        }
        return result
    }

    private static func normalize(_ value: String) -> String {
        let precomposed = value.precomposedStringWithCanonicalMapping
        let normalizedScalars = precomposed.unicodeScalars.map { scalar in
            if CharacterSet.controlCharacters.contains(scalar)
                || scalar == "/"
                || scalar == ":" {
                return UnicodeScalar(0x20)!
            }
            return scalar
        }
        let withoutInvalidScalars = String(String.UnicodeScalarView(normalizedScalars))
        let collapsed = withoutInvalidScalars
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.drop(while: { $0 == "." || $0.isWhitespace }).description
    }

    private static func timestampString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: date)
    }

    private static func datePrefixString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: date)
    }
}
