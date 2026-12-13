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
/// A local part that only sounds like the stored one counts as well, because engines spell rare
/// names by ear: with `anneliese.vandenberg@example.com` stored, `Annalise Vandenberg at example
/// dot com` becomes the stored address. The domain still has to be spoken in full, the local
/// part of the stored address needs at least six letters or digits, and the dictated words have
/// to give the same `soundKey(for:)` as the stored local part. If another stored address of that
/// domain sounds alike, however short, the text stays as it is.
///
/// An address the engine already wrote becomes the stored address by the same rule: same domain,
/// a local part that sounds the same, and no other stored address of that domain that does
/// (`annalisevandenberg@example.com` becomes `anneliese.vandenberg@example.com`). Any other
/// written address stays as it is, even when a word before it would complete a stored one
/// (`Email anna@example.com` with `emailanna@example.com` stored): it may be a different
/// recipient.
struct SpokenEmailAddressRewriter {
    private struct Matcher {
        let address: String
        let expression: NSRegularExpression
    }

    /// The stored addresses of one domain, for dictated addresses whose local part only sounds
    /// like a stored one. `expression` finds the spoken `at` and domain. An address whose local
    /// part is too short to go by sound is not written, but it still makes a match ambiguous.
    private struct SoundAlikeMatcher {
        let domain: String
        let addresses: [(address: String, key: String, isEligible: Bool)]
        let expression: NSRegularExpression
    }

    private let matchers: [Matcher]
    private let soundAlikeMatchers: [SoundAlikeMatcher]

    init(addresses: some Sequence<String>) {
        var seen = Set<String>()
        var matchers: [Matcher] = []
        var soundAlikes: [String: [(address: String, key: String, isEligible: Bool)]] = [:]
        for candidate in addresses {
            let address = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isEmailAddress(address),
                  seen.insert(address.lowercased()).inserted,
                  let expression = Self.expression(for: address),
                  let atIndex = address.firstIndex(of: "@") else { continue }
            matchers.append(Matcher(address: address, expression: expression))

            let localPart = address[..<atIndex]
            let domain = address[address.index(after: atIndex)...].lowercased()
            let isEligible = Self.foldedLettersAndDigits(of: localPart).count >= Self.minimumSoundAlikeLength
            soundAlikes[domain, default: []].append((address, Self.soundKey(for: localPart), isEligible))
        }
        // The longer address first, so `anna.lee@example.com` is not cut to `lee@example.com`.
        self.matchers = matchers.sorted { $0.address.count > $1.address.count }
        self.soundAlikeMatchers = soundAlikes.keys.sorted().compactMap { domain in
            guard let addresses = soundAlikes[domain], addresses.contains(where: \.isEligible),
                  let expression = Self.domainExpression(for: Substring(domain)) else { return nil }
            return SoundAlikeMatcher(domain: domain, addresses: addresses, expression: expression)
        }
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
            let bounds = Self.segmentBounds(of: result)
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
        for matcher in soundAlikeMatchers {
            rewriteSoundAlikes(of: matcher, in: &result)
        }
        if !soundAlikeMatchers.isEmpty {
            rewriteWrittenSoundAlikes(in: &result)
        }
        return result
    }

    /// Replaces an address the engine wrote with the stored address of the same domain whose local
    /// part sounds the same, if no other stored address of that domain does.
    private func rewriteWrittenSoundAlikes(in segments: inout [String]) {
        let context = segments.joined(separator: " ")
        guard context.contains("@"), let writtenAddressExpression = Self.writtenAddressExpression else { return }
        let nsContext = context as NSString
        let bounds = Self.segmentBounds(of: segments)
        // Matches in reverse order, so replacing one keeps the ranges of the earlier ones valid.
        for match in writtenAddressExpression.matches(in: context, range: NSRange(location: 0, length: nsContext.length)).reversed() {
            let written = nsContext.substring(with: match.range)
            guard let atIndex = written.firstIndex(of: "@"),
                  !matchers.contains(where: { $0.address.caseInsensitiveCompare(written) == .orderedSame }),
                  let matcher = soundAlikeMatchers.first(where: {
                      $0.domain == written[written.index(after: atIndex)...].lowercased()
                  }),
                  // Only part of a longer address (`example.com dot au`, `bob dot annalee@`,
                  // `o'annalee@`), also across segments.
                  !Self.continuesDomain(in: context, at: NSMaxRange(match.range)),
                  Self.startsLocalPart(before: match.range.location, in: nsContext),
                  let index = bounds.firstIndex(where: { NSLocationInRange(match.range.location, $0) })
            else { continue }
            let key = Self.soundKey(for: written[..<atIndex])
            let alike = matcher.addresses.filter { $0.key == key }
            let localRange = NSRange(location: match.range.location - bounds[index].location, length: match.range.length)
            guard alike.count == 1, alike[0].isEligible,
                  let range = Range(localRange, in: segments[index]) else { continue }
            segments[index].replaceSubrange(range, with: alike[0].address)
        }
    }

    /// Writes the stored address for a spoken `at` and domain whose preceding words sound like
    /// the local part of exactly one stored address of that domain.
    private func rewriteSoundAlikes(of matcher: SoundAlikeMatcher, in segments: inout [String]) {
        let context = segments.joined(separator: " ")
        let contextRange = NSRange(context.startIndex..., in: context)
        let anchors = matcher.expression.matches(in: context, range: contextRange)
        guard !anchors.isEmpty, let wordExpression = Self.wordExpression else { return }

        let nsContext = context as NSString
        let bounds = Self.segmentBounds(of: segments)
        let writtenAddresses = Self.writtenAddressExpression?.matches(in: context, range: contextRange) ?? []
        let words = wordExpression.matches(in: context, range: contextRange).map(\.range)
        // Matches in reverse order, so replacing one keeps the ranges of the earlier ones valid.
        for (anchorIndex, anchor) in anchors.enumerated().reversed() {
            guard let index = bounds.firstIndex(where: {
                anchor.range.location >= $0.location && NSMaxRange(anchor.range) <= NSMaxRange($0)
            }) else { continue }
            // The local part lies in the same segment, after an earlier address of this domain
            // and after any written address.
            var floor = bounds[index].location
            if anchorIndex > 0 {
                floor = max(floor, NSMaxRange(anchors[anchorIndex - 1].range))
            }
            for written in writtenAddresses where NSMaxRange(written.range) <= anchor.range.location {
                floor = max(floor, NSMaxRange(written.range))
            }
            guard let (start, address) = soundAlike(
                in: matcher, before: anchor.range.location, after: floor, words: words, context: nsContext
            ) else { continue }

            let range = NSRange(location: start, length: NSMaxRange(anchor.range) - start)
            guard !writtenAddresses.contains(where: { NSIntersectionRange($0.range, range).length > 0 }),
                  let localRange = Range(
                      NSRange(location: start - bounds[index].location, length: range.length),
                      in: segments[index]
                  ) else { continue }
            segments[index].replaceSubrange(localRange, with: address)
        }
    }

    /// The start of the words before `anchorStart` that sound like the local part of exactly one
    /// stored address, and that address. The shortest such run of words counts, so `My email is
    /// Annalise Vandenberg` keeps `My email is`.
    private func soundAlike(
        in matcher: SoundAlikeMatcher,
        before anchorStart: Int,
        after floor: Int,
        words: [NSRange],
        context: NSString
    ) -> (start: Int, address: String)? {
        // The last word has to end where the `at` begins, not run into it (`karney@outlook dot com`).
        guard let last = words.lastIndex(where: { NSMaxRange($0) <= anchorStart }),
              NSMaxRange(words[last]) == anchorStart else { return nil }

        var starts: [String: Int] = [:]
        var spoken: [String] = []
        for index in stride(from: last, through: 0, by: -1) {
            guard last - index < Self.maximumLocalPartWords, words[index].location >= floor else { break }
            let word = context.substring(with: words[index])
            let isSeparator = Self.isSeparatorWord(word)
            guard isSeparator || Self.isLocalPartWord(word) else { break }
            spoken.insert(word, at: 0)
            guard !isSeparator else { continue }
            // Not the tail of a longer spoken or written local part (`bob dot anna`, `bob_ anna`).
            if index > 0, Self.continuesLocalPart(context.substring(with: words[index - 1])) { continue }

            let key = Self.soundKey(for: spoken.filter { !Self.spokenSeparators.contains($0.lowercased()) }.joined())
            let leading = (word as NSString).rangeOfCharacter(from: .alphanumerics).location
            for entry in matcher.addresses where entry.key == key && starts[entry.address] == nil {
                starts[entry.address] = words[index].location + leading
            }
        }
        guard starts.count == 1, let match = starts.first,
              matcher.addresses.contains(where: { $0.address == match.key && $0.isEligible }) else { return nil }
        return (match.value, match.key)
    }

    private static func segmentBounds(of segments: [String]) -> [NSRange] {
        var bounds: [NSRange] = []
        var offset = 0
        for segment in segments {
            let length = segment.utf16.count
            bounds.append(NSRange(location: offset, length: length))
            offset += length + 1
        }
        return bounds
    }

    /// A local part spoken in more than eight words is not looked for.
    private static let maximumLocalPartWords = 8

    /// Shorter local parts are usually common names or words that engines spell right, and a
    /// changed vowel in them more likely means a different person.
    private static let minimumSoundAlikeLength = 6

    private static let wordExpression = try? NSRegularExpression(pattern: #"\S+"#)

    private static let spokenSeparators: Set<String> = [
        "dot", "punkt", "plus", "dash", "hyphen", "bindestrich", "underscore", "unterstrich",
    ]

    /// A spoken separator (`dot`) or one written on its own (`.`, `_`).
    private static func isSeparatorWord(_ word: String) -> Bool {
        spokenSeparators.contains(word.lowercased()) || word.allSatisfy { "._%+-".contains($0) }
    }

    /// A word that can be part of a spoken local part: letters and digits, with `.`, `_`, `%`,
    /// `+`, `-` or an apostrophe between them, and at most an opening bracket or quote before it.
    /// A word with other punctuation (`address.`, `Anna,`, `Anna,Lee`) or with a separator in front
    /// (`_anna`, the tail of a longer local part) ends the search.
    private static func isLocalPartWord(_ word: String) -> Bool {
        let body = word.drop(while: openingMarks.contains)
        guard let first = body.first, let last = body.last,
              first.isLetter || first.isNumber, last.isLetter || last.isNumber else { return false }
        return body.allSatisfy { $0.isLetter || $0.isNumber || "._%+-'’".contains($0) }
    }

    private static let openingMarks: Set<Character> = ["(", "[", "{", "<", "\"", "'", "“", "‘", "«"]

    /// Whether a written address at `location` holds the whole local part: after the last space,
    /// comma or semicolon, nothing but opening brackets or quotes, or a label ending in `:`
    /// (`mailto:`), is attached in front of it (`o'annalee@…` is a different address), and the
    /// word before is no separator (`bob dot annalee@…`, `bob_ annalee@…`).
    private static func startsLocalPart(before location: Int, in text: NSString) -> Bool {
        let before = text.substring(to: location)
        let attached = before.reversed().prefix(while: { !$0.isWhitespace && $0 != "," && $0 != ";" })
        let label = attached.drop(while: openingMarks.contains)
        guard label.isEmpty || label.first == ":" else { return false }
        let rest = before.dropLast(attached.count).reversed().drop(while: \.isWhitespace)
        let previous = String(rest.prefix(while: { !$0.isWhitespace && $0 != "," && $0 != ";" }).reversed())
        return previous.isEmpty || !continuesLocalPart(previous)
    }

    private static func continuesLocalPart(_ word: String) -> Bool {
        isSeparatorWord(word) || word.last.map { "_%+-@".contains($0) } == true
    }

    /// The letters and digits of `text` in lowercase ASCII: `ä` becomes `ae`, `ß` becomes `ss`,
    /// other accents are dropped, and every other character is left out.
    private static func foldedLettersAndDigits(of text: some StringProtocol) -> String {
        var result = ""
        for character in text.lowercased() {
            switch character {
            case "ä": result += "ae"
            case "ö": result += "oe"
            case "ü": result += "ue"
            case "ß": result += "ss"
            default:
                let folded = String(character).folding(options: .diacriticInsensitive, locale: nil)
                for scalar in folded.unicodeScalars where ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    /// A rough key for how a local part sounds, so spellings by ear match: `Annalise Vandenberg`,
    /// `annalisevandenberg` and `anneliese.vandenberg` all give `analasafantanbark`.
    ///
    /// On the folded letters and digits, in this order: `qu` becomes `k`; a leading `x` becomes
    /// `s` and any other `x` becomes `ks`; `c` before `e`, `i` or `y` becomes `s`; `sch`, `ph`,
    /// `ck`, `dt`, `th`, `sh`, `ch`, `gh` and `wh` become `s`, `f`, `k`, `t`, `t`, `s`, `k`, `g`
    /// and `w`; a `w` after `c`, `k` or `q`, or with no vowel or `y` after it, is dropped.
    /// Then letter by letter: an `h` is dropped unless it comes first; vowels, `y` and `j` become
    /// `a`; `c`, `g` and `q` become `k`, `d` becomes `t`, `p` becomes `b`, `v` and `w` become `f`,
    /// and `z` becomes `s`; a letter that repeats the one before is dropped (digits are kept).
    /// Last, when the key is longer than three characters, a final `ar` loses its `r`.
    static func soundKey(for text: some StringProtocol) -> String {
        var spelled = foldedLettersAndDigits(of: text)
        spelled = spelled.replacingOccurrences(of: "qu", with: "k")
        if spelled.hasPrefix("x") {
            spelled = "s" + spelled.dropFirst()
        }
        spelled = spelled.replacingOccurrences(of: "x", with: "ks")
        spelled = spelled.replacingOccurrences(of: "c(?=[eiy])", with: "s", options: .regularExpression)
        for (spelling, sound) in soundSpellings {
            spelled = spelled.replacingOccurrences(of: spelling, with: sound)
        }
        spelled = spelled.replacingOccurrences(of: "(?<=[ckq])w|w(?![aeiouy])", with: "", options: .regularExpression)

        var key = ""
        for (offset, character) in spelled.enumerated() {
            if character == "h", offset > 0 { continue }
            let sound = soundClasses[character] ?? character
            if sound.isLetter, key.last == sound { continue }
            key.append(sound)
        }
        if key.count > 3, key.hasSuffix("ar") {
            key.removeLast()
        }
        return key
    }

    private static let soundSpellings = [
        ("sch", "s"), ("ph", "f"), ("ck", "k"), ("dt", "t"), ("th", "t"),
        ("sh", "s"), ("ch", "k"), ("gh", "g"), ("wh", "w"),
    ]

    private static let soundClasses: [Character: Character] = [
        "a": "a", "e": "a", "i": "a", "o": "a", "u": "a", "y": "a", "j": "a",
        "c": "k", "g": "k", "q": "k", "d": "t", "p": "b", "v": "f", "w": "f", "z": "s",
    ]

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
        pattern += spokenDomainPattern(for: domain)
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// The spoken `at` and domain alone, for local parts that only sound like a stored one.
    private static func domainExpression(for domain: Substring) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: spokenDomainPattern(for: domain), options: [.caseInsensitive])
    }

    private static func spokenDomainPattern(for domain: Substring) -> String {
        var pattern = #"(?:\h*@\h*|\h+(?:at|ät)\h+)"#
        pattern += spokenPattern(for: domain, isDomain: true)
        pattern += "(?!" + domainContinuationPattern + ")"
        return pattern
    }

    /// The start of a longer address after a domain, written (`.com.au`, ` . au`, `-labs`) or
    /// spoken (`dot com dot au`, `dash labs`, `Punkt com Punkt au`). A sentence period does not
    /// count as a continuation, and neither does a dictated `Punkt` that ends the sentence: after
    /// `Punkt`, only a top-level domain at the end of the text, before punctuation or before
    /// another dot continues the address. A top-level domain is spelled in lowercase or all
    /// capitals, unlike the capitalized word that starts a new sentence (`Punkt Danke`). Spoken
    /// words may also be split across lines (`dot` / `au`); a written `-` or `.` at the start of a
    /// line starts a list item.
    private static let domainContinuationPattern =
        #"[\p{L}\p{N}_@]|\h*-\h*[\p{L}\p{N}]|\.[\p{L}\p{N}]|\h+\.\h*[\p{L}\p{N}]"#
        + #"|\s+(?:dot|dash|hyphen|bindestrich)\s+[\p{L}\p{N}]"#
        + #"|\s+punkt\s+(?-i:[a-z]{2,}|[A-Z]{2,})(?:\h*(?:[.,;:!?)]|(?m:$))|\s+(?:dot|punkt)\s)"#

    private static let domainContinuationExpression = try? NSRegularExpression(
        pattern: domainContinuationPattern, options: [.caseInsensitive]
    )

    private static func continuesDomain(in text: String, at location: Int) -> Bool {
        guard let domainContinuationExpression else { return false }
        let range = NSRange(location: location, length: (text as NSString).length - location)
        return domainContinuationExpression.firstMatch(in: text, options: [.anchored], range: range) != nil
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
