import AppKit
import AVFoundation
import CoreAudio
import UniformTypeIdentifiers

enum SoundChoice: Hashable, Sendable {
    case bundled(String)
    case system(String)
    case custom(String)
    case none

    var storageKey: String {
        switch self {
        case .bundled(let name): return "bundled:\(name)"
        case .system(let name): return "system:\(name)"
        case .custom(let name): return "custom:\(name)"
        case .none: return "none"
        }
    }

    init(storageKey: String) {
        if storageKey == "none" {
            self = .none
        } else if storageKey.hasPrefix("bundled:") {
            self = .bundled(String(storageKey.dropFirst(8)))
        } else if storageKey.hasPrefix("system:") {
            self = .system(String(storageKey.dropFirst(7)))
        } else if storageKey.hasPrefix("custom:") {
            self = .custom(String(storageKey.dropFirst(7)))
        } else {
            self = .none
        }
    }

    var displayName: String {
        switch self {
        case .bundled(let name):
            return Self.bundledSounds.first(where: { $0.name == name })?.displayName ?? name
        case .system(let name):
            return name
        case .custom(let name):
            return name
        case .none:
            return String(localized: "None")
        }
    }

    static let systemSounds: [String] = [
        "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass",
        "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"
    ]

    static let bundledSounds: [(name: String, displayName: String)] = [
        ("recording_start", String(localized: "Recording Start")),
        ("transcription_success", String(localized: "Transcription Success")),
        ("error", String(localized: "Error"))
    ]

    static var customSoundsDirectory: URL {
        AppConstants.appSupportDirectory.appendingPathComponent("Sounds", isDirectory: true)
    }

    static func installedCustomSounds() -> [String] {
        let dir = customSoundsDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        let audioExtensions: Set<String> = ["wav", "aiff", "aif", "mp3", "m4a", "caf"]
        return contents
            .filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .map { $0.lastPathComponent }
            .sorted()
    }

    static let allowedContentTypes: [UTType] = [
        .wav, .aiff, .mp3, .mpeg4Audio,
        UTType(filenameExtension: "caf") ?? .audio
    ]
}

enum SoundEvent: CaseIterable {
    case recordingStarted
    case transcriptionSuccess
    case error

    var fileName: String {
        switch self {
        case .recordingStarted: return "recording_start"
        case .transcriptionSuccess: return "transcription_success"
        case .error: return "error"
        }
    }

    var defaultChoice: SoundChoice {
        .bundled(fileName)
    }

    var userDefaultsKey: String {
        switch self {
        case .recordingStarted: return UserDefaultsKeys.soundRecordingStarted
        case .transcriptionSuccess: return UserDefaultsKeys.soundTranscriptionSuccess
        case .error: return UserDefaultsKeys.soundError
        }
    }

    var displayName: String {
        switch self {
        case .recordingStarted: return String(localized: "Recording started")
        case .transcriptionSuccess: return String(localized: "Transcription success")
        case .error: return String(localized: "Error")
        }
    }
}

/// The part of `AVAudioPlayer` used for sound cues, so tests can observe player creation.
protocol SoundCuePlayback: AnyObject {
    var duration: TimeInterval { get }
    var volume: Float { get set }
    @discardableResult
    func prepareToPlay() -> Bool
    @discardableResult
    func play() -> Bool
}

extension AVAudioPlayer: SoundCuePlayback {}

@MainActor
protocol OneShotSoundPlaying: AnyObject {
    @discardableResult
    func play(url: URL, volume: Float) -> Bool
    func duration(for url: URL) -> TimeInterval?
    /// Keeps a prepared player ready for each URL and releases players for URLs no longer listed.
    func preparePlayback(for urls: Set<URL>)
    /// Drops cached state for a file whose contents changed or were removed.
    func invalidate(url: URL)
}

/// Hands a player created on the preparation queue over to the main actor.
/// The preparation queue does not touch the player after handing it over.
private final class PreparedSoundCue: @unchecked Sendable {
    let player: any SoundCuePlayback

    init(player: any SoundCuePlayback) {
        self.player = player
    }
}

/// Calls `onChange` on the main queue when the default output device changes, or when the
/// current default output device changes its sample rate or output channel configuration.
/// The latter covers devices that keep their ID while reconfiguring, such as a Bluetooth
/// headset switching from A2DP to HFP when its microphone starts.
private final class OutputDeviceConfigurationObserver: @unchecked Sendable {
    // Mutable state is only touched from init, deinit and listener callbacks, which CoreAudio
    // delivers on the main queue.
    private static let systemObjectID = AudioObjectID(kAudioObjectSystemObject)
    private static let defaultOutputDeviceAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private static let deviceConfigurationAddresses = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    ]

    private let onChange: @MainActor @Sendable () -> Void
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var deviceConfigurationListener: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioObjectID?

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange
        let defaultDeviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.defaultOutputDeviceChanged()
        }
        self.defaultDeviceListener = defaultDeviceListener
        deviceConfigurationListener = { [weak self] _, _ in
            self?.notifyChange()
        }

        var address = Self.defaultOutputDeviceAddress
        AudioObjectAddPropertyListenerBlock(Self.systemObjectID, &address, DispatchQueue.main, defaultDeviceListener)
        observeConfiguration(of: Self.defaultOutputDeviceID())
    }

    deinit {
        observeConfiguration(of: nil)
        if let defaultDeviceListener {
            var address = Self.defaultOutputDeviceAddress
            AudioObjectRemovePropertyListenerBlock(Self.systemObjectID, &address, DispatchQueue.main, defaultDeviceListener)
        }
    }

    private func defaultOutputDeviceChanged() {
        observeConfiguration(of: Self.defaultOutputDeviceID())
        notifyChange()
    }

    private func notifyChange() {
        MainActor.assumeIsolated {
            onChange()
        }
    }

    private func observeConfiguration(of deviceID: AudioObjectID?) {
        guard deviceID != observedDeviceID, let listener = deviceConfigurationListener else { return }
        if let observedDeviceID {
            for initialAddress in Self.deviceConfigurationAddresses {
                var address = initialAddress
                AudioObjectRemovePropertyListenerBlock(observedDeviceID, &address, DispatchQueue.main, listener)
            }
        }
        observedDeviceID = deviceID
        guard let deviceID else { return }
        for initialAddress in Self.deviceConfigurationAddresses {
            var address = initialAddress
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, listener)
        }
    }

    private static func defaultOutputDeviceID() -> AudioObjectID? {
        var deviceID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = defaultOutputDeviceAddress
        let status = AudioObjectGetPropertyData(systemObjectID, &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }
}

/// Plays sound cues from prepared players.
///
/// Creating and priming an `AVAudioPlayer` blocks for file I/O, decoder setup and
/// AudioQueue priming. Each tracked cue therefore keeps one player that was created and
/// primed on a background queue, so `play(url:)` only starts playback. A played player
/// is not reused: after playback it would be primed again on the calling thread. Instead,
/// a replacement is prepared in the background after every play.
@MainActor
final class AVAudioOneShotSoundPlayer: OneShotSoundPlaying {
    typealias PlayerFactory = @Sendable (URL) throws -> any SoundCuePlayback

    private struct CachedPlayer {
        let player: any SoundCuePlayback
        let isPrepared: Bool
    }

    private let makePlayer: PlayerFactory
    private let preparationQueue: DispatchQueue
    private var outputDeviceObserver: OutputDeviceConfigurationObserver?
    private var playbackURLs: Set<URL> = []
    private var cachedPlayers: [URL: CachedPlayer] = [:]
    private var durations: [URL: TimeInterval] = [:]
    private var preparations: [URL: Task<Void, Never>] = [:]
    private var preparationGenerations: [URL: Int] = [:]
    private var activePlayers: [any SoundCuePlayback] = []

    init(
        makePlayer: @escaping PlayerFactory = { try AVAudioPlayer(contentsOf: $0) },
        preparationQueue: DispatchQueue = DispatchQueue(label: "com.typewhisper.sound-cue-preparation", qos: .utility),
        observesOutputDeviceChanges: Bool = true
    ) {
        self.makePlayer = makePlayer
        self.preparationQueue = preparationQueue
        if observesOutputDeviceChanges {
            outputDeviceObserver = OutputDeviceConfigurationObserver { [weak self] in
                self?.handleOutputDeviceConfigurationChange()
            }
        }
    }

    @discardableResult
    func play(url: URL, volume: Float) -> Bool {
        defer { preparePlayer(for: url) }
        if let cached = cachedPlayers.removeValue(forKey: url),
           start(cached.player, volume: volume, needsPreparation: !cached.isPrepared) {
            return true
        }

        guard let player = try? makePlayer(url) else { return false }
        durations[url] = player.duration
        return start(player, volume: volume, needsPreparation: true)
    }

    func duration(for url: URL) -> TimeInterval? {
        if let duration = durations[url] {
            return duration
        }
        guard let player = try? makePlayer(url) else { return nil }
        durations[url] = player.duration
        if cachedPlayers[url] == nil {
            // Keep the player so the next play(url:) does not create another one.
            cachedPlayers[url] = CachedPlayer(player: player, isPrepared: false)
        }
        return player.duration
    }

    func preparePlayback(for urls: Set<URL>) {
        for url in playbackURLs.subtracting(urls) {
            discardCachedPlayer(for: url)
        }
        playbackURLs = urls
        for url in urls {
            preparePlayer(for: url)
        }
    }

    func invalidate(url: URL) {
        discardCachedPlayer(for: url)
        durations[url] = nil
        preparePlayer(for: url)
    }

    /// Prepared players are primed for the output format at preparation time, so they are
    /// replaced whenever the output device or its format changes.
    func handleOutputDeviceConfigurationChange() {
        let urls = playbackURLs.union(cachedPlayers.keys)
        for url in urls {
            discardCachedPlayer(for: url)
            preparePlayer(for: url)
        }
    }

    func waitForPendingPreparationsForTesting() async {
        while let preparation = preparations.values.first {
            await preparation.value
        }
    }

    private func start(_ player: any SoundCuePlayback, volume: Float, needsPreparation: Bool) -> Bool {
        if needsPreparation {
            player.prepareToPlay()
        }
        player.volume = volume
        guard player.play() else { return false }
        activePlayers.append(player)
        release(player, after: player.duration)
        return true
    }

    private func preparePlayer(for url: URL) {
        guard playbackURLs.contains(url),
              cachedPlayers[url] == nil,
              preparations[url] == nil else {
            return
        }

        let generation = preparationGenerations[url, default: 0]
        let makePlayer = makePlayer
        let preparationQueue = preparationQueue
        preparations[url] = Task { [weak self] in
            let cue = await withCheckedContinuation { (continuation: CheckedContinuation<PreparedSoundCue?, Never>) in
                preparationQueue.async {
                    continuation.resume(returning: AVAudioOneShotSoundPlayer.makePreparedCue(for: url, using: makePlayer))
                }
            }
            self?.finishPreparation(for: url, generation: generation, cue: cue)
        }
    }

    private func finishPreparation(for url: URL, generation: Int, cue: PreparedSoundCue?) {
        guard preparationGenerations[url, default: 0] == generation else { return }
        preparations[url] = nil
        guard let cue else { return }
        durations[url] = cue.player.duration
        if cachedPlayers[url]?.isPrepared != true {
            cachedPlayers[url] = CachedPlayer(player: cue.player, isPrepared: true)
        }
    }

    private func discardCachedPlayer(for url: URL) {
        preparationGenerations[url, default: 0] += 1
        preparations.removeValue(forKey: url)?.cancel()
        cachedPlayers[url] = nil
    }

    private nonisolated static func makePreparedCue(for url: URL, using makePlayer: PlayerFactory) -> PreparedSoundCue? {
        guard let player = try? makePlayer(url) else { return nil }
        player.prepareToPlay()
        return PreparedSoundCue(player: player)
    }

    private func release(_ player: any SoundCuePlayback, after duration: TimeInterval) {
        let nanoseconds = UInt64(max(duration + 0.5, 0.5) * 1_000_000_000)
        Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let player else { return }
            self?.activePlayers.removeAll { $0 === player }
        }
    }
}

@MainActor
class SoundService {
    private var sounds: [SoundEvent: NSSound] = [:]
    private var choices: [SoundEvent: SoundChoice] = [:]
    private var resolvedSounds: [SoundChoice: NSSound] = [:]
    private var previewSound: NSSound?
    private let oneShotPlayer: OneShotSoundPlaying
    private var rimEnvelopes: [URL: [Double]] = [:]
    private var rimEnvelopeTask: Task<Void, Never>?
    private var rimEnvelopeGeneration = 0

    /// Decode the configured cue files away from the main thread. These samples
    /// are visual metadata only; the normal player remains the sole audio output.
    func prepareBalancedRimSoundEnvelopes() {
        rimEnvelopeGeneration += 1
        let generation = rimEnvelopeGeneration
        rimEnvelopeTask?.cancel()
        let urls = Set(SoundEvent.allCases.compactMap { filePlaybackURL(for: choice(for: $0)) })
        rimEnvelopes = rimEnvelopes.filter { urls.contains($0.key) }
        let missing = urls.filter { rimEnvelopes[$0] == nil }
        guard !missing.isEmpty else { return }
        rimEnvelopeTask = Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                var results: [URL: [Double]] = [:]
                for url in missing { results[url] = Self.readRimEnvelope(url) }
                return results
            }.value
            guard let self, !Task.isCancelled, self.rimEnvelopeGeneration == generation else { return }
            self.rimEnvelopes.merge(results) { _, new in new }
        }
    }

    func balancedRimCue(kind: BalancedRimCue.Kind, event: SoundEvent, duration: TimeInterval?) -> BalancedRimCue {
        let envelope = filePlaybackURL(for: choice(for: event)).flatMap { rimEnvelopes[$0] } ?? []
        return BalancedRimCue(kind: kind, duration: duration, envelope: duration == nil ? [] : envelope, volume: Double(volume))
    }

    nonisolated static func readRimEnvelope(_ url: URL) -> [Double] {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) else { return [] }
        let format = file.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0 else { return [] }
        let frames = AVAudioFrameCount(max(1, min(3840, (format.sampleRate * 0.02).rounded())))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return [] }
        var samples: [Double] = []
        // Custom sound files may be long; never decode unbounded data for an
        // optional effect. Beyond the first 30 seconds, the glow simply rests.
        for _ in 0..<1500 {
            do { try file.read(into: buffer, frameCount: frames) } catch { break }
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let count = Int(buffer.frameLength)
            var sum = 0.0
            for channel in 0..<Int(format.channelCount) {
                for index in 0..<count {
                    let sample = Double(channels[channel][index])
                    sum += sample * sample
                }
            }
            samples.append(sqrt(sum / Double(count * Int(format.channelCount))))
        }
        let peak = samples.max() ?? 0
        guard peak > 0.00001 else { return samples.map { _ in 0 } }
        return samples.map { min(1, sqrt($0 / peak)) }
    }

    init(oneShotPlayer: OneShotSoundPlaying = AVAudioOneShotSoundPlayer()) {
        self.oneShotPlayer = oneShotPlayer
        preloadSounds()
        loadChoices()
        prepareFilePlayback()
    }

    /// The volume of every cue, built-in and custom, from Settings › Sound (#1999).
    var volume: Float {
        Self.volume(fromStoredValue: UserDefaults.standard.object(forKey: UserDefaultsKeys.soundFeedbackVolume))
    }

    nonisolated static func volume(fromStoredValue value: Any?) -> Float {
        guard let value = value as? Double, value.isFinite else { return 1 }
        return Float(min(max(value, 0), 1))
    }

    @discardableResult
    func play(_ event: SoundEvent, enabled: Bool) -> Bool {
        guard enabled else { return false }
        let choice = choices[event] ?? event.defaultChoice
        let volume = volume
        if let playbackURL = filePlaybackURL(for: choice),
           oneShotPlayer.play(url: playbackURL, volume: volume) {
            return true
        }
        guard let sound = sound(for: choice) else { return false }
        sound.stop()
        sound.volume = volume
        return sound.play()
    }

    func playbackDuration(for event: SoundEvent, enabled: Bool) -> TimeInterval? {
        guard enabled else { return nil }
        let choice = choices[event] ?? event.defaultChoice
        if let playbackURL = filePlaybackURL(for: choice),
           let duration = oneShotPlayer.duration(for: playbackURL) {
            return duration
        }
        return sound(for: choice)?.duration
    }

    func choice(for event: SoundEvent) -> SoundChoice {
        choices[event] ?? event.defaultChoice
    }

    func updateChoice(for event: SoundEvent, choice: SoundChoice) {
        choices[event] = choice
        UserDefaults.standard.set(choice.storageKey, forKey: event.userDefaultsKey)
        prepareFilePlayback()
    }

    func preview(_ choice: SoundChoice) {
        previewSound?.stop()
        guard let sound = sound(for: choice) else { return }
        previewSound = sound
        sound.volume = volume
        sound.play()
    }

    func importCustomSound(from sourceURL: URL) throws -> String {
        let dir = SoundChoice.customSoundsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = sourceURL.lastPathComponent
        let destination = dir.appendingPathComponent(filename)
        resolvedSounds[.custom(filename)] = nil
        defer {
            oneShotPlayer.invalidate(url: destination)
            rimEnvelopes[destination] = nil
            if UserDefaults.standard.string(forKey: UserDefaultsKeys.indicatorStyle) == IndicatorStyle.balancedRim.rawValue {
                prepareBalancedRimSoundEnvelopes()
            }
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        return filename
    }

    func deleteCustomSound(_ filename: String) {
        let path = SoundChoice.customSoundsDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: path)
        resolvedSounds[.custom(filename)] = nil
        for event in SoundEvent.allCases {
            if choices[event] == .custom(filename) {
                updateChoice(for: event, choice: event.defaultChoice)
            }
        }
        oneShotPlayer.invalidate(url: path)
    }

    func sound(for choice: SoundChoice) -> NSSound? {
        if let sound = resolvedSounds[choice] {
            return sound
        }

        let sound: NSSound?
        switch choice {
        case .bundled(let name):
            if let event = SoundEvent.allCases.first(where: { $0.fileName == name }) {
                sound = sounds[event]
            } else {
                guard let url = Bundle.main.url(forResource: name, withExtension: "wav") else { return nil }
                sound = NSSound(contentsOf: url, byReference: true)
            }
        case .system(let name):
            sound = NSSound(named: NSSound.Name(name))
        case .custom(let filename):
            let url = SoundChoice.customSoundsDirectory.appendingPathComponent(filename)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            sound = NSSound(contentsOf: url, byReference: true)
        case .none:
            return nil
        }

        guard let sound else { return nil }
        resolvedSounds[choice] = sound
        return sound
    }

    private func filePlaybackURL(for choice: SoundChoice) -> URL? {
        switch choice {
        case .bundled(let name):
            return Bundle.main.url(forResource: name, withExtension: "wav")
        case .system(let name):
            let url = URL(fileURLWithPath: "/System/Library/Sounds")
                .appendingPathComponent(name)
                .appendingPathExtension("aiff")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .custom(let filename):
            let url = SoundChoice.customSoundsDirectory.appendingPathComponent(filename)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .none:
            return nil
        }
    }

    private func prepareFilePlayback() {
        let urls = SoundEvent.allCases.compactMap { filePlaybackURL(for: choice(for: $0)) }
        oneShotPlayer.preparePlayback(for: Set(urls))
        if UserDefaults.standard.string(forKey: UserDefaultsKeys.indicatorStyle) == IndicatorStyle.balancedRim.rawValue {
            prepareBalancedRimSoundEnvelopes()
        }
    }

    private func preloadSounds() {
        for event in SoundEvent.allCases {
            if let url = Bundle.main.url(forResource: event.fileName, withExtension: "wav") {
                sounds[event] = NSSound(contentsOf: url, byReference: true)
            }
        }
    }

    private func loadChoices() {
        for event in SoundEvent.allCases {
            if let key = UserDefaults.standard.string(forKey: event.userDefaultsKey) {
                choices[event] = SoundChoice(storageKey: key)
            }
        }
    }
}
