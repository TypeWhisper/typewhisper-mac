import Foundation

/// Writes a dictated email address the user keeps in the dictionary in its written form:
/// with `anna@examplelabs.com` stored, `Anna at Example Labs dot com` becomes
/// `anna@examplelabs.com`.
///
/// A match has to cover the whole stored address. Every letter and digit appears in order,
/// the `@` as `at`, `ät` or `@`, and every dot of the domain as `dot`, `Punkt` or `.`, so
/// sentences that merely contain "at" or "dot" never change. Spaces and hyphens between
/// letters do not count (`Example Labs`, `Example-Labs` and `examplelabs` all match), letter
/// case does not count, and separators inside the local part may go unspoken
/// (`anna lee` for `anna.lee`).
///
/// An address the engine already wrote, in any letter case, keeps the engine's spelling.
struct SpokenEmailAddressRewriter {
    private struct Matcher {
        let address: String
        let expression: NSRegularExpression
    }

    private let matchers: [Matcher]

    init(addresses: some Sequence<String>) {
        var seen = Set<String>()
        var matchers: [Matcher] = []
        for candidate in addresses {
            let address = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isEmailAddress(address),
                  seen.insert(address.lowercased()).inserted,
                  let expression = Self.expression(for: address) else { continue }
            matchers.append(Matcher(address: address, expression: expression))
        }
        // The longer address first, so `anna.lee@example.com` is not cut to `lee@example.com`.
        self.matchers = matchers.sorted { $0.address.count > $1.address.count }
    }

    func rewrite(_ text: String) -> String {
        guard !matchers.isEmpty, !text.isEmpty else { return text }

        var result = text
        for matcher in matchers {
            let matches = matcher.expression.matches(
                in: result,
                range: NSRange(result.startIndex..., in: result)
            )
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result),
                      result[range].caseInsensitiveCompare(matcher.address) != .orderedSame else { continue }
                result.replaceSubrange(range, with: matcher.address)
            }
        }
        return result
    }

    static func isEmailAddress(_ candidate: String) -> Bool {
        guard let addressExpression else { return false }
        return addressExpression.firstMatch(
            in: candidate,
            range: NSRange(candidate.startIndex..., in: candidate)
        ) != nil
    }

    /// Local part and every domain label start and end with a letter or digit, and the
    /// top-level domain has at least two letters.
    private static let addressExpression = try? NSRegularExpression(
        pattern: #"^[\p{L}\p{N}](?:[\p{L}\p{N}._%+\-]*[\p{L}\p{N}])?@(?:[\p{L}\p{N}](?:[\p{L}\p{N}\-]*[\p{L}\p{N}])?\.)+\p{L}{2,}$"#
    )

    private static func expression(for address: String) -> NSRegularExpression? {
        guard let atIndex = address.firstIndex(of: "@") else { return nil }
        let localPart = address[..<atIndex]
        let domain = address[address.index(after: atIndex)...]

        // Not the tail of a longer word or address.
        var pattern = #"(?<![\p{L}\p{N}._%+\-@])"#
        pattern += spokenPattern(for: localPart, isDomain: false)
        pattern += #"(?:\h*@\h*|\h+(?:at|ät)\h+)"#
        pattern += spokenPattern(for: domain, isDomain: true)
        // Not the start of a longer address (`.com.au`, `dot com dot au`). A sentence period
        // or a dictated `Punkt` after the address does not count as a continuation.
        pattern += #"(?![\p{L}\p{N}_@]|[.\-][\p{L}\p{N}]|\h+dot\h+[\p{L}\p{N}])"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func spokenPattern(for part: Substring, isDomain: Bool) -> String {
        var pattern = ""
        var follows = false
        for character in part {
            if character.isLetter || character.isNumber {
                if follows {
                    pattern += letterGap
                }
                pattern += NSRegularExpression.escapedPattern(for: String(character))
                follows = true
            } else {
                pattern += separatorPattern(for: character, isDomain: isDomain)
                follows = false
            }
        }
        return pattern
    }

    /// Between two letters: nothing, spaces or hyphens (`Example Labs`, `Example-Labs`).
    private static let letterGap = #"[\h\-]*"#

    private static func separatorPattern(for character: Character, isDomain: Bool) -> String {
        switch character {
        case ".":
            let spoken = #"\h*\.\h*|\h+(?:dot|punkt)\h+"#
            // A domain dot has to be said; the one in `anna.lee` may be left out.
            return isDomain ? "(?:\(spoken))" : "(?:\(spoken)|\(letterGap))"
        case "-":
            return #"(?:\h+(?:dash|hyphen|bindestrich)\h+|[\h\-]*)"#
        case "_":
            return #"(?:\h*_\h*|\h+(?:underscore|unterstrich)\h+|[\h\-]*)"#
        case "+":
            return #"(?:\h*\+\h*|\h+plus\h+)"#
        default:
            return #"\h*"# + NSRegularExpression.escapedPattern(for: String(character)) + #"\h*"#
        }
    }
}
