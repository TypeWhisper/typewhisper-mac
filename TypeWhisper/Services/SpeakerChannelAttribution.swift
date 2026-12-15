import Accelerate
import Foundation
import TypeWhisperPluginSDK

/// Uses the Recorder's separate microphone and system-audio capture to tell
/// the user's own speech from everyone else's in a call.
///
/// The microphone carries the user; the system audio carries the other
/// participants. Where the microphone is active, the speech belongs to the
/// user, whatever the diarizer heard in the mixed recording. This removes the
/// most common error in call recordings: the user's voice split in two or
/// merged with a remote voice.
enum SpeakerChannelAttribution {
    /// Provider-style label of the user's own speech before speakers are numbered.
    static let ownSpeakerLabel = "typewhisper.own-microphone"

    static let frameDuration: TimeInterval = 0.03
    /// Microphone level below this is noise, whatever the recording's levels are.
    static let minimumLevel: Float = 0.003
    /// Pauses shorter than this stay inside one stretch of own speech.
    static let maximumPause: TimeInterval = 0.4
    static let minimumDuration: TimeInterval = 0.3
    static let padding: TimeInterval = 0.1

    /// Longest delay searched between a sound on the system audio and its
    /// echo on the microphone. The system capture starts after the
    /// microphone, and the output device and the room add their latency.
    static let maximumEchoDelay: TimeInterval = 2
    /// Own speech is at least this much louder than the echo the system
    /// audio is expected to leave on the microphone.
    static let echoMargin: Float = 2.5
    /// Share of the expected echo left after each frame once the system
    /// audio stops, for the room's reverberation (about 3 dB per frame).
    static let echoDecay: Float = 0.7
    /// Below this correlation the microphone doesn't follow the system
    /// audio at any delay, and there is no echo to measure.
    static let minimumEchoCorrelation = 0.05

    /// Where the microphone carried the user's own speech, and where the
    /// system audio carried the others'.
    struct ChannelSpeech: Equatable {
        var own: [ClosedRange<TimeInterval>]
        var others: [ClosedRange<TimeInterval>]
    }

    /// Stretches where the microphone carries the user's own speech, and
    /// those where the system audio carries the others' speech.
    ///
    /// A frame counts as own speech when the microphone is clearly above its
    /// noise floor and clearly above the echo the system audio leaves on it.
    /// Calls on loudspeakers reach the microphone as loud as the user, and a
    /// few hundred milliseconds after the system audio has them, so the echo
    /// is measured from the recording itself: its delay, and how loud the
    /// system audio comes back on the microphone.
    ///
    /// The microphone also has to be at least as present as the system
    /// audio, relative to each track's own loudness. That rule alone applies
    /// without a measurable echo, and it keeps an echo measured at the wrong
    /// delay from adding own speech.
    ///
    /// With `microphoneSpeech`, where the microphone holds speech at all
    /// (see `microphoneSpeech(in:sampleRate:)`), only frames inside it count
    /// as own speech. By level alone, typing, clicks or a chair counted as
    /// the user talking and took those moments from the others.
    ///
    /// The same rules with the tracks swapped tell where the others talk.
    /// Without own speech there is nothing to tell apart, and both are empty.
    static func channelSpeech(
        microphone: [Float],
        system: [Float],
        sampleRate: Double = 16_000,
        microphoneSpeech: [ClosedRange<TimeInterval>]? = nil
    ) -> ChannelSpeech {
        let own = speechRanges(on: microphone, besides: system, sampleRate: sampleRate, onlyIn: microphoneSpeech)
        guard !own.isEmpty else { return ChannelSpeech(own: [], others: []) }
        // The user's voice coming back on the system audio, as the far end's
        // echo, stays out of the others' speech like the loudspeakers' echo
        // stays out of the user's. Only the user's own speech can come back
        // that way: the remote voice the loudspeakers leave on the microphone
        // lines up with the system audio too, and as an echo source it would
        // hide the others.
        let others = speechRanges(
            on: system,
            besides: microphone,
            sampleRate: sampleRate,
            earliestEcho: -maximumEchoLead,
            echoSourceOnlyIn: own
        )
        return ChannelSpeech(own: own, others: others)
    }

    /// A classifier window holds the user's speech from this confidence of
    /// talking on, when no sound a person makes without talking, such as a
    /// cough, is more likely. A cough alone reached 0.52 of talking, with
    /// 1.0 of a cough. With `minimumSpeechWindows`, 238 of 240 recorded
    /// clips of typing, mouse clicks, coughs, sneezes, breathing and sips
    /// stayed out, while spoken words mostly reach 0.5 and more. A word half
    /// covered by a breath or a laugh can stay below; there the diarizer's
    /// turns stay as they are.
    static let minimumSpeechConfidence = 0.1

    /// Where `microphone` holds the user's speech at all, by the sound
    /// classifier built into macOS, whatever its level. Nil when the
    /// classifier gives no verdict, such as for audio shorter than one
    /// window; own speech then comes from the levels alone.
    ///
    /// When the microphone picks up the call from loudspeakers, the
    /// classifier would hear the others' speech on it, so it listens to the
    /// microphone with that echo taken out, see `withoutEcho`.
    static func microphoneSpeech(
        in microphone: [Float],
        system: [Float] = [],
        sampleRate: Double = 16_000
    ) async -> [ClosedRange<TimeInterval>]? {
        let heard = withoutEcho(of: system, on: microphone, sampleRate: sampleRate) ?? microphone
        do {
            let windows = try await SoundAnalysisSpeechRegionDetector.windows(in: heard, sampleRate: sampleRate)
            guard !windows.isEmpty else { return nil }
            return speechStretches(of: windows)
        } catch {
            return nil
        }
    }

    /// Speech on the microphone spans at least this many overlapping
    /// classifier windows. Typing or a cough now and then reached the
    /// confidence of talking in a single window, between windows without.
    static let minimumSpeechWindows = 2

    /// The stretches of at least `minimumSpeechWindows` overlapping windows
    /// with the user's speech, see `minimumSpeechConfidence`. Windows that
    /// only touch don't overlap. A window counts once: the classifier's parts
    /// of a long recording overlap by one window, so the window at a part
    /// boundary comes twice.
    static func speechStretches(of windows: [SpeechActivityWindow]) -> [ClosedRange<TimeInterval>] {
        let sameStart = SoundAnalysisSpeechRegionDetector.windowDuration
            * (1 - SoundAnalysisSpeechRegionDetector.overlapFactor) / 2
        var stretches: [(range: ClosedRange<TimeInterval>, windows: Int, lastStart: TimeInterval)] = []
        for window in windows.sorted(by: { $0.start < $1.start }) where window.end > window.start
            && window.talkingConfidence >= minimumSpeechConfidence
            && window.talkingConfidence >= window.bodySoundConfidence {
            if let last = stretches.last, window.start < last.range.upperBound {
                let isNew = window.start - last.lastStart >= sameStart
                stretches[stretches.count - 1] = (
                    last.range.lowerBound...max(last.range.upperBound, window.end),
                    last.windows + (isNew ? 1 : 0),
                    isNew ? window.start : last.lastStart
                )
            } else {
                stretches.append((window.start...window.end, 1, window.start))
            }
        }
        return stretches.filter { $0.windows >= minimumSpeechWindows }.map(\.range)
    }

    /// From this share of the system audio's level coming back on the
    /// microphone, `withoutEcho` takes the echo out. On headphones the echo
    /// search measured 0.01 at most, with loudspeakers 0.1 and more.
    static let minimumSuppressedEchoGain: Float = 0.03

    /// `microphone` with the echo of `system` taken out, or nil when the
    /// microphone picks up less of the system audio than
    /// `minimumSuppressedEchoGain`.
    ///
    /// The echo is taken out of the microphone's spectrum, in bands of
    /// 250 Hz at 16 kHz: the system audio's spectrum, shifted by the echo's delay,
    /// widened by two steps either way and held while the room reverberates,
    /// times how loud each band comes back, times `echoMargin`. That gain is
    /// read like the level of the echo in `echo(microphone:system:)`, per
    /// band, as the room and the loudspeakers color the echo. What stays is
    /// what the user's side adds: their voice, typing, a cough.
    static func withoutEcho(of system: [Float], on microphone: [Float], sampleRate: Double) -> [Float]? {
        let frameLength = max(1, Int(frameDuration * sampleRate))
        let microphoneLevels = levels(of: microphone, frameLength: frameLength)
        let systemLevels = levels(of: system, frameLength: frameLength)
        guard case let .measured(_, _, systemThreshold, delay) = echo(microphone: microphoneLevels, system: systemLevels),
              let echo = alignedEcho(
                  microphone: microphoneLevels,
                  system: systemLevels,
                  systemThreshold: systemThreshold,
                  delay: delay
              ),
              echo.gain >= minimumSuppressedEchoGain else { return nil }
        return EchoSuppression.removing(
            system,
            delayedBy: delay * frameLength,
            from: microphone,
            margin: echoMargin,
            decayPerStep: pow(echoDecay, Float(EchoSuppression.hop) / Float(frameLength))
        )
    }

    /// How much earlier than the microphone the system audio may carry the
    /// user's voice. An app that plays sound into a virtual microphone is
    /// recorded by the system capture on the way there, a little before the
    /// microphone has it.
    static let maximumEchoLead: TimeInterval = 0.3

    /// Own speech that overlaps the others' speech for less than this is a
    /// listener's "yes" or "mm-hmm" under someone else's sentence.
    static let maximumBackchannel: TimeInterval = 1.5
    /// Share of the others' speech on the system audio the diarizer has to
    /// hear as other speakers for that audio to be taken as speech.
    static let minimumHeardShare = 0.85
    /// Share of an overlap with another speaker's turn the system audio has
    /// to sound for, when it carries more than speech.
    static let minimumSystemShare = 0.5

    /// `own` without the short stretches where the others talk as well.
    ///
    /// Listeners say "yes" or "right" while someone else talks. The engine
    /// usually writes the sentence that goes on and leaves the short reply
    /// out, so the stretch holds the other person's words. As own speech it
    /// would give them to the user: the next speaker's first words stayed
    /// with the user, and pieces of their sentences showed up under the
    /// user's name. Overlaps from `maximumBackchannel` on, where both really
    /// talk, stay own speech.
    ///
    /// Where the others talk comes from the system audio when the diarizer
    /// hears other speakers in nearly all of it. Otherwise the system audio
    /// also carries sound that isn't speech, such as music, which would take
    /// the user's own short sentences away. Then a stretch is left out only
    /// where the diarizer hears another speaker and the system audio sounds
    /// as well.
    static func withoutBackchannels(
        _ own: [ClosedRange<TimeInterval>],
        others: [ClosedRange<TimeInterval>],
        turns: [PluginSpeakerTurn]
    ) -> [ClosedRange<TimeInterval>] {
        guard !own.isEmpty, !others.isEmpty else { return own }
        let ownLabels = userLabels(turns, ownSpeech: own, othersSpeech: others)
        let otherTurns = merged(turns.filter { !ownLabels.contains($0.speakerLabel) && $0.end > $0.start }
            .map { $0.start...$0.end })
        let othersLength = others.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        let heard = others.reduce(0) { $0 + covered($1, by: otherTurns) }
        if othersLength > 0, heard >= minimumHeardShare * othersLength {
            return cuttingShortOverlaps(from: own, with: others) { _ in true }
        }
        return cuttingShortOverlaps(from: own, with: otherTurns) { overlap in
            covered(overlap, by: others) >= minimumSystemShare * (overlap.upperBound - overlap.lowerBound)
        }
    }

    /// The diarizer speakers `withoutBackchannels` takes as the user.
    ///
    /// A reply under another speaker's short turn can cover most of it, and
    /// that speaker would then count as the user, with the reply kept. So a
    /// speaker counts by own speech beyond its short overlaps with the
    /// others' speech. When no speaker counts that way and the others' speech
    /// lies under most of own speech, as music on the system audio does under
    /// the user's short sentences, the one with the most own speech of the
    /// speakers mostly on the microphone counts by all of it.
    private static func userLabels(
        _ turns: [PluginSpeakerTurn],
        ownSpeech: [ClosedRange<TimeInterval>],
        othersSpeech: [ClosedRange<TimeInterval>]
    ) -> Set<String> {
        let beyondShortOverlaps = cuttingShortOverlaps(from: ownSpeech, with: othersSpeech) { _ in true }
        let labels = labelsMostlyOnMicrophone(turns, ownSpeech: beyondShortOverlaps)
        guard labels.isEmpty, othersLieUnderMost(of: ownSpeech, others: othersSpeech) else { return labels }
        let (spoken, onMicrophone) = microphoneTimes(turns, ownSpeech: ownSpeech)
        let mostlyOnMicrophone = onMicrophone.filter { $0.value >= spoken[$0.key, default: 0] / 2 }
        return Set(mostlyOnMicrophone.max(by: { $0.value < $1.value }).map { [$0.key] } ?? [])
    }

    /// `own` without its overlaps with `ranges` that are shorter than
    /// `maximumBackchannel` and that `cuts` accepts.
    private static func cuttingShortOverlaps(
        from own: [ClosedRange<TimeInterval>],
        with ranges: [ClosedRange<TimeInterval>],
        where cuts: (ClosedRange<TimeInterval>) -> Bool
    ) -> [ClosedRange<TimeInterval>] {
        let ranges = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var result: [ClosedRange<TimeInterval>] = []
        for range in own {
            var start = range.lowerBound
            for other in ranges where other.upperBound > range.lowerBound && other.lowerBound < range.upperBound {
                let overlap = max(range.lowerBound, other.lowerBound)...min(range.upperBound, other.upperBound)
                guard overlap.upperBound - overlap.lowerBound < maximumBackchannel, cuts(overlap) else { continue }
                if overlap.lowerBound - start >= minimumDuration {
                    result.append(start...overlap.lowerBound)
                }
                start = max(start, overlap.upperBound)
            }
            if range.upperBound - start >= minimumDuration {
                result.append(start...range.upperBound)
            }
        }
        return result
    }

    /// How long `ranges`, sorted and apart, cover of `range`.
    private static func covered(_ range: ClosedRange<TimeInterval>, by ranges: [ClosedRange<TimeInterval>]) -> TimeInterval {
        ranges.reduce(0) { $0 + max(0, min(range.upperBound, $1.upperBound) - max(range.lowerBound, $1.lowerBound)) }
    }

    /// `ranges` sorted, with overlapping ones joined.
    private static func merged(_ ranges: [ClosedRange<TimeInterval>]) -> [ClosedRange<TimeInterval>] {
        var result: [ClosedRange<TimeInterval>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Stretches where `microphone` carries speech of its own, besides what
    /// `system` leaves on it. With the tracks swapped, where the others talk.
    /// With `echoSourceOnlyIn`, only `system` in those stretches can leave
    /// an echo on `microphone`. With `onlyIn`, only frames of `microphone`
    /// in those stretches count.
    private static func speechRanges(
        on microphone: [Float],
        besides system: [Float],
        sampleRate: Double,
        earliestEcho: TimeInterval = 0,
        echoSourceOnlyIn echoSourceRanges: [ClosedRange<TimeInterval>]? = nil,
        onlyIn allowedRanges: [ClosedRange<TimeInterval>]? = nil
    ) -> [ClosedRange<TimeInterval>] {
        let frameLength = max(1, Int(frameDuration * sampleRate))
        let microphoneLevels = levels(of: microphone, frameLength: frameLength)
        guard !microphoneLevels.isEmpty else { return [] }
        let systemLevels = levels(of: system, frameLength: frameLength)

        let microphoneReference = percentile(microphoneLevels, 0.95)
        let threshold = activityThreshold(microphoneLevels)
        guard microphoneReference > threshold else { return [] }
        let echoSource = echoSourceRanges.map { silenced(systemLevels, outside: $0) } ?? systemLevels
        let echo = expectedEcho(microphone: microphoneLevels, system: echoSource, earliest: earliestEcho)
        let systemReference = max(percentile(systemLevels, 0.95), minimumLevel)
        func standsOutFromSystemAudio(_ index: Int, _ level: Float) -> Bool {
            let systemLevel = index < systemLevels.count ? systemLevels[index] : 0
            guard level / microphoneReference >= 0.8 * systemLevel / systemReference else { return false }
            return echo.map { level >= echoMargin * $0[index] } ?? true
        }

        // The noise floor and the echo come from all frames, sound or not.
        let candidates = allowedRanges.map { silenced(microphoneLevels, outside: $0) } ?? microphoneLevels
        var ranges: [(start: TimeInterval, end: TimeInterval)] = []
        for (index, level) in candidates.enumerated() {
            guard level > threshold, standsOutFromSystemAudio(index, level) else { continue }
            let start = Double(index) * frameDuration
            let end = start + frameDuration
            if let last = ranges.last, start - last.end <= maximumPause {
                ranges[ranges.count - 1].end = end
            } else {
                ranges.append((start, end))
            }
        }

        let duration = Double(microphone.count) / sampleRate
        return ranges
            .filter { $0.end - $0.start >= minimumDuration }
            .map { max(0, $0.start - padding)...min(duration, $0.end + padding) }
    }

    /// `levels` with every frame outside `ranges` set to silence.
    private static func silenced(_ levels: [Float], outside ranges: [ClosedRange<TimeInterval>]) -> [Float] {
        let ranges = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var result = levels
        var next = 0
        for index in result.indices {
            let time = (Double(index) + 0.5) * frameDuration
            while next < ranges.count, ranges[next].upperBound < time { next += 1 }
            if next == ranges.count || !ranges[next].contains(time) {
                result[index] = 0
            }
        }
        return result
    }

    /// An echo this much quieter than the system audio isn't heard twice in a mix.
    static let audibleEchoGain: Float = 0.1

    /// Whether the microphone picks up the system audio, as on a call on
    /// loudspeakers: the echo measured from the recording comes back at least
    /// `audibleEchoGain` as loud as the system audio and above the level
    /// that counts as microphone activity. On headphones there is no such
    /// echo. Nil when there is nothing to measure: less than a second of
    /// system audio, or system audio too steady for the echo search.
    static func microphoneHearsSystemAudio(
        microphone: [Float],
        system: [Float],
        sampleRate: Double = 16_000
    ) -> Bool? {
        let frameLength = max(1, Int(frameDuration * sampleRate))
        let microphoneLevels = levels(of: microphone, frameLength: frameLength)
        let systemLevels = levels(of: system, frameLength: frameLength)
        guard !microphoneLevels.isEmpty, !systemLevels.isEmpty else { return nil }
        // Any sound counts, playback without a pause too.
        guard Double(systemLevels.filter { $0 > minimumLevel }.count) * frameDuration >= 1 else { return nil }
        switch echo(microphone: microphoneLevels, system: systemLevels) {
        case .unmeasurable:
            return nil
        case .absent:
            return false
        case let .measured(_, _, systemThreshold, delay):
            guard let echo = alignedEcho(
                microphone: microphoneLevels,
                system: systemLevels,
                systemThreshold: systemThreshold,
                delay: delay
            ) else { return nil }
            guard echo.gain >= audibleEchoGain else { return false }
            return percentile(echo.pairs.map { $0.system * echo.gain }, 0.5) > activityThreshold(microphoneLevels)
        }
    }

    /// The levels of the frames in which the system audio sounds, each with
    /// the system level at the echo's delay, and how loud the system audio
    /// comes back on the microphone. Against that level, not the widened one
    /// own speech uses: that overstates the system audio where its level
    /// changes quickly, so an audible echo would look faint. Nil with under
    /// a second of such frames.
    private static func alignedEcho(
        microphone: [Float],
        system: [Float],
        systemThreshold: Float,
        delay: Int
    ) -> (gain: Float, pairs: [(microphone: Float, system: Float)])? {
        let pairs = microphone.indices.compactMap { index -> (microphone: Float, system: Float)? in
            let systemIndex = index - delay
            guard system.indices.contains(systemIndex), system[systemIndex] > systemThreshold else { return nil }
            return (microphone[index], system[systemIndex])
        }
        guard Double(pairs.count) * frameDuration >= 1 else { return nil }
        let loudest = pairs.sorted { $0.system > $1.system }.prefix(max(1, pairs.count / 4))
        return (percentile(loudest.map { $0.microphone / $0.system }, 0.25), pairs)
    }

    /// Share of the transcribed speech outside the user's own speech from
    /// which others are taken to speak in the recording as well.
    static let otherSpeechShare = 0.2

    /// Share of own speech the others' speech may lie under for it to count as
    /// speech without the diarizer's turns. Music on the system audio usually
    /// lies under more than half of it, the others' speech under less.
    static let maximumOwnSpeechUnderOthers = 0.5

    /// Whether `others` lies under at least `maximumOwnSpeechUnderOthers` of
    /// `own`, as music on the system audio does.
    private static func othersLieUnderMost(
        of own: [ClosedRange<TimeInterval>],
        others: [ClosedRange<TimeInterval>]
    ) -> Bool {
        let others = merged(others)
        let ownLength = own.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        let underOthers = own.reduce(0) { $0 + covered($1, by: others) }
        return !others.isEmpty && ownLength > 0 && underOthers >= maximumOwnSpeechUnderOthers * ownLength
    }

    /// Whether people other than the user speak in the recording: at least
    /// `otherSpeechShare` of `speech`, the transcribed words, lies outside
    /// `ownSpeech`. A recording of the user alone leaves only what the
    /// microphone missed of them outside it. False without own speech.
    ///
    /// The user's short replies under the others' sentences count as the
    /// others' speech, as in `withoutBackchannels`: the engine writes the
    /// sentence that goes on there. Without diarizer turns yet, `othersSpeech`
    /// counts as speech only while it lies under less than
    /// `maximumOwnSpeechUnderOthers` of own speech.
    static func othersSpeak(
        in speech: [ClosedRange<TimeInterval>],
        besides ownSpeech: [ClosedRange<TimeInterval>],
        othersSpeech: [ClosedRange<TimeInterval>] = []
    ) -> Bool {
        guard !ownSpeech.isEmpty else { return false }
        var own = ownSpeech.sorted { $0.lowerBound < $1.lowerBound }
        if !othersSpeech.isEmpty, !othersLieUnderMost(of: own, others: othersSpeech) {
            own = cuttingShortOverlaps(from: own, with: othersSpeech) { _ in true }
        }
        var total: TimeInterval = 0
        var outside: TimeInterval = 0
        for range in speech {
            let length = range.upperBound - range.lowerBound
            guard length > 0 else { continue }
            total += length
            var covered: TimeInterval = 0
            for ownRange in own {
                guard ownRange.lowerBound < range.upperBound else { break }
                covered += max(0, min(range.upperBound, ownRange.upperBound) - max(range.lowerBound, ownRange.lowerBound))
            }
            outside += max(0, length - covered)
        }
        return total > 0 && outside >= otherSpeechShare * total
    }

    /// Diarizer turns with the user's own speech cut out of them and added
    /// as turns of `ownSpeakerLabel`.
    ///
    /// A diarizer speaker who mostly talks where the microphone carries the
    /// user is the user too. What the microphone missed of them (soft words,
    /// overlap) goes to `ownSpeakerLabel` as well, so the user doesn't show
    /// up a second time, or under the name of their own voice profile.
    ///
    /// `othersSpeech`, where the system audio carried the others, leaves the
    /// user's short replies under their sentences out of own speech, see
    /// `withoutBackchannels`. Recordings from before it was kept have none.
    static func combining(
        _ turns: [PluginSpeakerTurn],
        ownSpeech: [ClosedRange<TimeInterval>],
        othersSpeech: [ClosedRange<TimeInterval>] = []
    ) -> [PluginSpeakerTurn] {
        let own = withoutBackchannels(
            ownSpeech.sorted { $0.lowerBound < $1.lowerBound },
            others: othersSpeech,
            turns: turns
        )
        guard !own.isEmpty else { return turns }
        let ownLabels = labelsMostlyOnMicrophone(turns, ownSpeech: own)
        var combined: [PluginSpeakerTurn] = []
        for turn in turns {
            let label = ownLabels.contains(turn.speakerLabel) ? ownSpeakerLabel : turn.speakerLabel
            var start = turn.start
            for range in own where range.upperBound > start && range.lowerBound < turn.end {
                if range.lowerBound - start >= minimumRemainder {
                    combined.append(PluginSpeakerTurn(speakerLabel: label, start: start, end: range.lowerBound))
                }
                start = max(start, range.upperBound)
            }
            if turn.end - start >= minimumRemainder {
                combined.append(PluginSpeakerTurn(speakerLabel: label, start: start, end: turn.end))
            }
        }
        combined.append(contentsOf: own.map {
            PluginSpeakerTurn(speakerLabel: ownSpeakerLabel, start: $0.lowerBound, end: $0.upperBound)
        })
        return combined.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    /// Diarizer speakers with at least half of their speech inside own speech,
    /// the same rule `SpeakerWorkspaceModel.microphoneSpeaker` uses.
    private static func labelsMostlyOnMicrophone(
        _ turns: [PluginSpeakerTurn],
        ownSpeech: [ClosedRange<TimeInterval>]
    ) -> Set<String> {
        let (spoken, onMicrophone) = microphoneTimes(turns, ownSpeech: ownSpeech)
        return Set(onMicrophone.filter { $0.value >= spoken[$0.key, default: 0] / 2 }.keys)
    }

    /// How long each diarizer speaker talks, and how much of it lies inside own speech.
    private static func microphoneTimes(
        _ turns: [PluginSpeakerTurn],
        ownSpeech: [ClosedRange<TimeInterval>]
    ) -> (spoken: [String: TimeInterval], onMicrophone: [String: TimeInterval]) {
        var spoken: [String: TimeInterval] = [:]
        var onMicrophone: [String: TimeInterval] = [:]
        for turn in turns {
            spoken[turn.speakerLabel, default: 0] += max(0, turn.end - turn.start)
            for range in ownSpeech where range.upperBound > turn.start && range.lowerBound < turn.end {
                onMicrophone[turn.speakerLabel, default: 0] += min(turn.end, range.upperBound) - max(turn.start, range.lowerBound)
            }
        }
        return (spoken, onMicrophone)
    }

    /// What is left of a diarizer turn around own speech only counts from this length.
    static let minimumRemainder: TimeInterval = 0.2

    /// The level the system audio's echo is expected to reach in each
    /// microphone frame, or nil when the recording shows no echo.
    ///
    /// The system level is shifted by the echo's delay, widened by a frame
    /// on either side for jitter, held while the room still reverberates,
    /// and scaled by how loud the system audio comes back on the microphone.
    /// That ratio is read over the loudest quarter of the system audio, from
    /// its lower quarter: the echo is there whenever the system audio is
    /// loud, the user's voice only now and then.
    private static func expectedEcho(
        microphone: [Float],
        system: [Float],
        earliest: TimeInterval = 0
    ) -> [Float]? {
        guard case let .measured(source, gain, _, _) = echo(
            microphone: microphone,
            system: system,
            earliest: earliest
        ) else { return nil }
        return source.map { $0 * gain }
    }

    /// What the recording tells about the echo.
    private enum EchoMeasurement {
        /// The system level held over the echo's delay and reverberation,
        /// how loud it comes back on the microphone, the level from which
        /// the system audio counts as sound, and the delay in frames; see
        /// `expectedEcho`.
        case measured(source: [Float], gain: Float, systemThreshold: Float, delay: Int)
        /// The microphone doesn't follow the system audio at any delay.
        case absent
        /// The system audio doesn't vary, or has too little loud sound, to tell.
        case unmeasurable
    }

    private static func echo(
        microphone: [Float],
        system: [Float],
        earliest: TimeInterval = 0
    ) -> EchoMeasurement {
        let delay: Int
        switch echoDelay(microphone: microphone, system: system, earliest: earliest) {
        case .found(let found): delay = found
        case .absent: return .absent
        case .unmeasurable: return .unmeasurable
        }
        var source = [Float](repeating: 0, count: microphone.count)
        var held: Float = 0
        for index in microphone.indices {
            let center = index - delay
            var level: Float = 0
            for systemIndex in (center - 1)...(center + 1) where system.indices.contains(systemIndex) {
                level = max(level, system[systemIndex])
            }
            held = max(level, held * echoDecay)
            source[index] = held
        }

        let systemThreshold = activityThreshold(system)
        let loudest = source.indices
            .filter { source[$0] > systemThreshold }
            .sorted { (source[$0], -$0) > (source[$1], -$1) }
        // Under a second of system audio says nothing about the echo.
        guard Double(loudest.count) * frameDuration >= 1 else { return .unmeasurable }
        let sampled = loudest.prefix(max(1, loudest.count / 4))
        let gain = percentile(sampled.map { microphone[$0] / source[$0] }, 0.25)
        return .measured(source: source, gain: gain, systemThreshold: systemThreshold, delay: delay)
    }

    /// The level above which a track's frame counts as sound, relative to
    /// the track's own noise floor and loudness.
    private static func activityThreshold(_ levels: [Float]) -> Float {
        max(minimumLevel, percentile(levels, 0.10) * 3, percentile(levels, 0.95) * 0.12)
    }

    private enum EchoDelay {
        case found(Int)
        /// No shift reaches `minimumEchoCorrelation`.
        case absent
        /// The system audio's loudness doesn't vary, so no shift can correlate.
        case unmeasurable
    }

    /// Frames by which the microphone trails the system audio: the shift
    /// with the strongest correlation between the two tracks' loudness,
    /// from `earliest` seconds (negative when the microphone may lead) to
    /// `maximumEchoDelay`.
    ///
    /// Only frames with system audio count. Over a whole conversation the
    /// tracks take turns, which correlates them negatively at every shift
    /// and would let the search settle on any delay.
    private static func echoDelay(
        microphone: [Float],
        system: [Float],
        earliest: TimeInterval = 0
    ) -> EchoDelay {
        let floor = Double(minimumLevel)
        let x = microphone.map { log(max(Double($0), floor)) }
        let y = system.map { log(max(Double($0), floor)) }
        let active = system.indices.filter { system[$0] > minimumLevel }

        var best: (delay: Int, correlation: Double)?
        var systemVaries = false
        let minimumDelay = Int((earliest / frameDuration).rounded())
        let maximumDelay = Int((maximumEchoDelay / frameDuration).rounded())
        for delay in minimumDelay...maximumDelay {
            var n = 0.0, sumX = 0.0, sumY = 0.0, sumXX = 0.0, sumYY = 0.0, sumXY = 0.0
            for systemIndex in active {
                let microphoneIndex = systemIndex + delay
                guard microphoneIndex >= 0 else { continue }
                guard microphoneIndex < x.count else { break }
                let (a, b) = (x[microphoneIndex], y[systemIndex])
                n += 1
                sumX += a; sumY += b
                sumXX += a * a; sumYY += b * b; sumXY += a * b
            }
            guard n > 1 else { continue }
            let meanX = sumX / n, meanY = sumY / n
            let varianceX = sumXX / n - meanX * meanX
            let varianceY = sumYY / n - meanY * meanY
            guard varianceY > 1e-9 else { continue }
            systemVaries = true
            // A steady microphone follows nothing.
            guard varianceX > 1e-9 else { continue }
            let correlation = (sumXY / n - meanX * meanY) / (varianceX * varianceY).squareRoot()
            if correlation > (best?.correlation ?? minimumEchoCorrelation) {
                best = (delay, correlation)
            }
        }
        if let best { return .found(best.delay) }
        return systemVaries ? .absent : .unmeasurable
    }

    private static func levels(of samples: [Float], frameLength: Int) -> [Float] {
        guard samples.count >= frameLength else { return [] }
        return samples.withUnsafeBufferPointer { buffer in
            stride(from: 0, to: samples.count - frameLength + 1, by: frameLength).map { offset in
                var sum: Float = 0
                for index in offset..<(offset + frameLength) {
                    sum += buffer[index] * buffer[index]
                }
                return (sum / Float(frameLength)).squareRoot()
            }
        }
    }

    private static func percentile(_ values: [Float], _ fraction: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))]
    }
}

/// Spectral suppression of a known echo, for `SpeakerChannelAttribution.withoutEcho`.
private enum EchoSuppression {
    static let length = 512
    static let hop = length / 2
    static let bandWidth = 8
    static let bandCount = length / 2 / bandWidth
    /// Steps either side of the echo's delay its source may lie at: the
    /// delay is measured in 30 ms frames.
    static let jitter = 2

    static func removing(
        _ system: [Float],
        delayedBy delay: Int,
        from microphone: [Float],
        margin: Float,
        decayPerStep: Float
    ) -> [Float] {
        // Step `n` is the frame from `(n - 1) * hop`, so two frames cover every sample.
        let stepCount = microphone.count / hop + 2
        guard microphone.count >= length, let transform = Transform() else { return microphone }
        let microphoneBands = transform.bands(of: microphone, steps: stepCount)
        let systemBands = transform.bands(of: system, steps: stepCount + jitter)

        // The system audio's bands that reach each step of the microphone.
        let delaySteps = Int((Double(delay) / Double(hop)).rounded())
        var source = [Float](repeating: 0, count: stepCount * bandCount)
        var held = [Float](repeating: 0, count: bandCount)
        for step in 0..<stepCount {
            let center = step - delaySteps
            for band in 0..<bandCount {
                var level: Float = 0
                for systemStep in (center - jitter)...(center + jitter) where systemStep >= 0 && systemStep < stepCount + jitter {
                    level = max(level, systemBands[systemStep * bandCount + band])
                }
                held[band] = max(level, held[band] * decayPerStep)
                source[step * bandCount + band] = held[band]
            }
        }

        // How loud each band comes back, read where the system audio is loudest.
        let loudness = (0..<stepCount).map { step in
            (0..<bandCount).reduce(Float(0)) { $0 + source[step * bandCount + $1] }
        }
        let loud = loudness.indices.filter { loudness[$0] > 0 }.sorted { loudness[$0] > loudness[$1] }
        let sampled = loud.prefix(max(1, loud.count / 4))
        let gains = (0..<bandCount).map { band -> Float in
            let ratios = sampled.compactMap { step -> Float? in
                let level = source[step * bandCount + band]
                return level > 0 ? microphoneBands[step * bandCount + band] / level : nil
            }.sorted()
            return ratios.isEmpty ? 0 : ratios[Int(Double(ratios.count - 1) * 0.25)]
        }

        var masks = [Float](repeating: 1, count: stepCount * bandCount)
        for step in 0..<stepCount {
            for band in 0..<bandCount {
                let index = step * bandCount + band
                let level = microphoneBands[index]
                guard level > 0 else { continue }
                masks[index] = max(0, level - margin * gains[band] * source[index]) / level
            }
        }
        return transform.applying(masks, to: microphone, steps: stepCount)
    }

    /// Short-time Fourier transform with a square-root Hann window, whose
    /// frames at half overlap add up to the signal again.
    private final class Transform {
        private let setup: FFTSetup
        private let log2Length = vDSP_Length(log2(Double(length)))
        private let window: [Float] = (0..<length).map { sin(Float.pi * Float($0) / Float(length)) }
        private var real = [Float](repeating: 0, count: length / 2)
        private var imaginary = [Float](repeating: 0, count: length / 2)
        private var frame = [Float](repeating: 0, count: length)

        init?() {
            guard let setup = vDSP_create_fftsetup(vDSP_Length(log2(Double(length))), FFTRadix(kFFTRadix2)) else {
                return nil
            }
            self.setup = setup
        }

        deinit { vDSP_destroy_fftsetup(setup) }

        /// The magnitude of each band at each step, step by step.
        func bands(of samples: [Float], steps: Int) -> [Float] {
            var result = [Float](repeating: 0, count: steps * bandCount)
            for step in 0..<steps {
                forward(samples, at: step * hop - hop)
                for bin in 0...(length / 2) {
                    let power: Float
                    switch bin {
                    case 0: power = real[0] * real[0]
                    case length / 2: power = imaginary[0] * imaginary[0]
                    default: power = real[bin] * real[bin] + imaginary[bin] * imaginary[bin]
                    }
                    result[step * bandCount + Self.band(of: bin)] += power
                }
            }
            return result.map { $0.squareRoot() }
        }

        /// `samples` with each band at each step scaled by its mask.
        func applying(_ masks: [Float], to samples: [Float], steps: Int) -> [Float] {
            var output = [Float](repeating: 0, count: samples.count + 2 * length)
            let scale = 1 / Float(2 * length)
            for step in 0..<steps {
                forward(samples, at: step * hop - hop)
                real[0] *= masks[step * bandCount]
                imaginary[0] *= masks[step * bandCount + bandCount - 1]
                for bin in 1..<(length / 2) {
                    let mask = masks[step * bandCount + Self.band(of: bin)]
                    real[bin] *= mask
                    imaginary[bin] *= mask
                }
                inverse()
                let start = step * hop - hop
                for index in 0..<length where start + index >= 0 && start + index < samples.count {
                    output[start + index] += frame[index] * window[index] * scale
                }
            }
            return Array(output.prefix(samples.count))
        }

        private static func band(of bin: Int) -> Int {
            min(bandCount - 1, max(0, bin - 1) / bandWidth)
        }

        /// The windowed frame of `samples` from `start` into `real` and `imaginary`.
        private func forward(_ samples: [Float], at start: Int) {
            for index in 0..<length {
                let sampleIndex = start + index
                frame[index] = sampleIndex >= 0 && sampleIndex < samples.count ? samples[sampleIndex] * window[index] : 0
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    frame.withUnsafeBufferPointer { frameBuffer in
                        frameBuffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: length / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(length / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2Length, FFTDirection(FFT_FORWARD))
                }
            }
        }

        /// `real` and `imaginary` back into `frame`, scaled by twice the length.
        private func inverse() {
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, log2Length, FFTDirection(FFT_INVERSE))
                    frame.withUnsafeMutableBufferPointer { frameBuffer in
                        frameBuffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: length / 2) {
                            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(length / 2))
                        }
                    }
                }
            }
        }
    }
}
