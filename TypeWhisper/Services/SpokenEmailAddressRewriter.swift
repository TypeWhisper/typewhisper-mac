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
/// Text the engine already wrote as an address stays as it is, even when it differs from the
/// stored address (`annalee@example.com` with `anna.lee@example.com` stored) or a word before
/// it would complete one (`Email anna@example.com` with `emailanna@example.com` stored): it
/// may be a different recipient.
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
        rewrite(segments: [text])[0]
    }

    /// Rewrites consecutive segments of one transcript. The segments are matched as one text, so
    /// an address that continues in later segments (`… dot com` | `dot` | `au`) is not cut
    /// short; an address has to lie within one segment to be rewritten there.
    func rewrite(segments: [String]) -> [String] {
        guard !matchers.isEmpty, !segments.isEmpty else { return segments }

        var result = segments
        for matcher in matchers {
            let context = result.joined(separator: " ")
            let contextRange = NSRange(context.startIndex..., in: context)
            var bounds: [NSRange] = []
            var offset = 0
            for segment in result {
                let length = segment.utf16.count
                bounds.append(NSRange(location: offset, length: length))
                offset += length + 1
            }
            let writtenAddresses = Self.writtenAddressExpression?.matches(in: context, range: contextRange) ?? []
            // Matches in reverse order, so replacing one keeps the ranges of the earlier ones valid.
            for match in matcher.expression.matches(in: context, range: contextRange).reversed() {
                guard let index = bounds.firstIndex(where: {
                          match.range.location >= $0.location && NSMaxRange(match.range) <= NSMaxRange($0)
                      }),
                      !writtenAddresses.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 })
                else { continue }
                let localRange = NSRange(location: match.range.location - bounds[index].location, length: match.range.length)
                guard let range = Range(localRange, in: result[index]),
                      !Self.isEmailAddress(String(result[index][range])) else { continue }
                result[index].replaceSubrange(range, with: matcher.address)
            }
        }
        return result
    }

    /// Runs `transform` with every written email address in `text` swapped for a placeholder,
    /// so text rules such as spoken punctuation cannot change part of an address.
    static func preservingWrittenAddresses(in text: String, _ transform: (String) -> String) -> String {
        guard text.contains("@"), let writtenAddressExpression else { return transform(text) }
        let matches = writtenAddressExpression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return transform(text) }

        var masked = text
        var placeholders: [(placeholder: String, address: String)] = []
        for (index, match) in matches.enumerated().reversed() {
            guard let range = Range(match.range, in: masked),
                  let scalar = Unicode.Scalar(placeholderBase + UInt32(index)) else { continue }
            placeholders.append((String(Character(scalar)), String(masked[range])))
            masked.replaceSubrange(range, with: String(Character(scalar)))
        }

        var result = transform(masked)
        for (placeholder, address) in placeholders {
            result = result.replacingOccurrences(of: placeholder, with: address)
        }
        return result
    }

    // Start of Supplementary Private Use Area-B; speech engines never emit these scalars.
    private static let placeholderBase: UInt32 = 0x100000

    private static let writtenAddressExpression = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}._%+\-@])[\p{L}\p{N}](?:[\p{L}\p{N}._%+\-]*[\p{L}\p{N}])?@(?:[\p{L}\p{N}](?:[\p{L}\p{N}\-]*[\p{L}\p{N}])?\.)+\p{L}{2,}(?![\p{L}\p{N}@])"#
    )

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

        // Not the tail of a longer word or address, written (`bob.anna`, `bob . anna`) or
        // spoken (`bob dot anna`, `bob plus anna`). A sentence period before the address
        // (`My address. anna at …`) is fine.
        var pattern = #"(?<![\p{L}\p{N}._%+\-@])(?<!\h[._%+@]\h{1,4})"#
        pattern += #"(?<!\b(?:dot|punkt|plus|dash|hyphen|bindestrich|underscore|unterstrich)\h{1,4})"#
        pattern += spokenPattern(for: localPart, isDomain: false)
        pattern += #"(?:\h*@\h*|\h+(?:at|ät)\h+)"#
        pattern += spokenPattern(for: domain, isDomain: true)
        // Not the start of a longer address, written (`.com.au`, ` . au`, `-labs`) or spoken
        // (`dot com dot au`, `dash labs`, `Punkt com Punkt au`). A sentence period does not
        // count as a continuation, and neither does a dictated `Punkt` that ends the sentence:
        // after `Punkt`, only a top-level domain at the end of the text, before punctuation or
        // before another dot continues the address. A top-level domain is spelled in lowercase
        // or all capitals, unlike the capitalized word that starts a new sentence (`Punkt Danke`).
        pattern += #"(?![\p{L}\p{N}_@]|\h*-\h*[\p{L}\p{N}]|\.[\p{L}\p{N}]|\h+\.\h*[\p{L}\p{N}]"#
        pattern += #"|\h+(?:dot|dash|hyphen|bindestrich)\h+[\p{L}\p{N}]"#
        pattern += #"|\h+punkt\h+(?-i:[a-z]{2,}|[A-Z]{2,})(?:\h*(?:[.,;:!?)]|$)|\h+(?:dot|punkt)\h))"#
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
            return #"(?:\h*\+\h*|\h+plus\h+|[\h\-]*)"#
        default:
            // Only the local part has other separators (`%`); they may go unspoken as well.
            return #"(?:\h*"# + NSRegularExpression.escapedPattern(for: String(character)) + #"\h*|[\h\-]*)"#
        }
    }
}
