import AppKit
import SwiftUI
import Combine
import AVFoundation
import CoreGraphics
import TypeWhisperPluginSDK

private let pluginID = "com.llenn.balanced-rim"
private let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TypeWhisper")
private func note(_ message: String) {
    NSLog("[BalancedRim] %@", message)
    let url = support.appendingPathComponent("PluginData/\(pluginID)/status.log")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? "\(Date()) \(message)\n".write(to: url, atomically: true, encoding: .utf8)
}

// A level-only meter. Audio buffers are never saved, copied, or sent anywhere.
// Open only while TypeWhisper is recording. Fail closed if input is unavailable.
final class LocalMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0
    private var engine: AVAudioEngine?
    private let queue = DispatchQueue(label: "com.llenn.balancedrim.level")
    func level() -> Float { lock.withLock { value } }
    func start() {
        queue.async { [self] in
            guard engine == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            let e = AVAudioEngine()
            let input = e.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self, let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { let sample = data[0][i]; sum += sample * sample }
                let rms = sqrt(sum / Float(n))
                let magnitude = max(0, min(1, (20 * log10(max(0.000001, rms)) + 55) / 45))
                self.lock.withLock { self.value = magnitude }
            }
            do { try e.start(); engine = e }
            catch { input.removeTap(onBus: 0); e.stop() }
        }
    }
    func stop() {
        queue.async { [self] in
            if let e = engine { e.inputNode.removeTap(onBus: 0); e.stop(); engine = nil }
            lock.withLock { value = 0 }
        }
    }
}

@MainActor final class RimPanel: NSPanel {
    let rim = BalancedRimRenderingView(frame: .zero)
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = rim
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    func place(thickness: Double, radius: Double) {
        let mode = UserDefaults.standard.string(forKey: "notchIndicatorDisplay") ?? "activeScreen"
        let screen: NSScreen?
        if mode == "builtInScreen" {
            screen = NSScreen.screens.first { s in
                guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                return CGDisplayIsBuiltin(n.uint32Value) != 0
            } ?? NSScreen.main
        } else if mode == "primaryScreen" { screen = NSScreen.screens.first }
        else { screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main }
        guard let screen else { return }
        if frame != screen.frame { setFrame(screen.frame, display: true) }
        rim.frame = NSRect(origin: .zero, size: screen.frame.size)
        rim.layoutSubtreeIfNeeded()
        rim.configure(thickness: thickness, radius: radius, scale: screen.backingScaleFactor)
        sharingType = (UserDefaults.standard.object(forKey: "indicatorVisibleInScreenCaptures") as? Bool ?? true) ? .readOnly : .none
        if !isVisible { orderFrontRegardless() }
    }
}

@MainActor final class RimController: ObservableObject {
    @Published var thickness: Double = 9 { didSet { host?.setUserDefault(thickness, forKey: "thickness"); refreshGeometry() } }
    @Published var radius: Double = 18 { didSet { host?.setUserDefault(radius, forKey: "radius"); refreshGeometry() } }
    @Published var liveMeter = true { didSet { host?.setUserDefault(liveMeter, forKey: "liveMeter"); if !liveMeter { meter.stop() } } }
    @Published private(set) var status = "Ready"
    private var host: HostServices?
    private var subscription: UUID?
    private var panel: RimPanel?
    private var timer: Timer?
    private let meter = LocalMeter()
    private var gate = BalancedRimSpeechGate()
    private var phase = BalancedRimPhase.silent
    private var recording = false
    private var processing = false
    private var started = Date.distantPast
    private var deadline: TimeInterval?
    private var fadeDeadline: TimeInterval?
    private var previewStart: TimeInterval?
    private var cue: (BalancedRimCue, TimeInterval)?
    private var cueCache: [String: BalancedRimCue] = [:]
    private var partialUntil: TimeInterval = 0
    private var lastTick: TimeInterval?
    private var smoothed = 0.0
    private var lastPoll: TimeInterval = 0
    private var lastPollSuccess: TimeInterval = 0
    private var pollTask: Task<Void, Never>?
    private var sessionGeneration = 0
    private var active = false
    private var previewError = false
    private var previousAPIState = "idle"
    private var idlePolls = 0
    private var statusSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 0.8
        c.timeoutIntervalForResource = 1.2
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()

    func activate(_ host: HostServices) {
        if active { return }
        self.host = host
        active = true
        thickness = BalancedRimGeometry.thickness(host.userDefault(forKey: "thickness") as? Double ?? 9)
        radius = BalancedRimGeometry.radius(host.userDefault(forKey: "radius") as? Double ?? 18)
        liveMeter = host.userDefault(forKey: "liveMeter") as? Bool ?? true
        prepareCues()
        subscription = host.eventBus.subscribe { [weak self] event in await self?.handle(event) }
        // Start a low-frequency status watchdog. The authenticated loopback API
        // catches cancellation and no-speech paths absent from the event bus.
        note("Activated in TypeWhisper \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "")")
    }
    func deactivate() {
        active = false
        if let subscription { host?.eventBus.unsubscribe(id: subscription) }
        subscription = nil
        host = nil
        meter.stop()
        timer?.invalidate(); timer = nil
        pollTask?.cancel(); pollTask = nil
        panel?.orderOut(nil); panel = nil
        recording = false; processing = false; previewStart = nil
    }

    private func prepareCues() {
        let d = UserDefaults.standard
        for (name, key, fallback, kind) in [
            ("start", "soundRecordingStarted", "recording_start", BalancedRimCue.Kind.start),
            ("success", "soundTranscriptionSuccess", "transcription_success", .success),
            ("error", "soundError", "error", .error)
        ] {
            let choice = d.string(forKey: key) ?? "bundled:\(fallback)"
            let volume = d.object(forKey: "soundFeedbackVolume") as? Double ?? 1
            let url: URL?
            if choice.hasPrefix("system:") {
                url = URL(fileURLWithPath: "/System/Library/Sounds").appendingPathComponent(String(choice.dropFirst(7))).appendingPathExtension("aiff")
            } else if choice.hasPrefix("bundled:") {
                url = Bundle.main.url(forResource: String(choice.dropFirst(8)), withExtension: "wav")
            } else if choice.hasPrefix("custom:") {
                url = support.appendingPathComponent("Sounds").appendingPathComponent(String(choice.dropFirst(7)))
            } else { url = nil }
            var values: [Double] = []
            var duration: Double?
            if let url, let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) {
                let f = file.processingFormat
                if f.sampleRate > 0, f.channelCount > 0 {
                    duration = Double(file.length) / f.sampleRate
                    let frames = AVAudioFrameCount(max(1, min(3840, (f.sampleRate * 0.02).rounded())))
                    if let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: frames) {
                        for _ in 0..<1500 {
                            do { try file.read(into: b, frameCount: frames) } catch { break }
                            guard b.frameLength > 0, let ch = b.floatChannelData else { break }
                            let n = Int(b.frameLength)
                            var sum = 0.0
                            for i in 0..<n { let x = Double(ch[0][i]); sum += x*x }
                            values.append(sqrt(sum / Double(n)))
                        }
                    }
                    let peak = max(values.max() ?? 0, 0.00001)
                    values = values.map { min(1, sqrt($0 / peak)) }
                }
            }
            cueCache[name] = BalancedRimCue(kind: kind, duration: duration, envelope: values, volume: max(0,min(1,volume)))
        }
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private func show(_ target: BalancedRimPhase) {
        startTimer()
        if panel == nil { panel = RimPanel() }
        if panel?.isVisible != true { panel?.place(thickness: thickness, radius: radius) }
        phase = target
        fadeDeadline = nil
        panel?.rim.show(target, reducedMotion: reduced)
    }
    private func refreshGeometry() {
        if panel?.isVisible == true { panel?.place(thickness: thickness, radius: radius) }
    }
    private func animateCue(_ key: String) {
        let enabled = UserDefaults.standard.object(forKey: "soundFeedbackEnabled") as? Bool ?? true
        if enabled, let c = cueCache[key] { cue = (c, now) }
        else { cue = nil }
    }
    private func begin(_ date: Date) {
        sessionGeneration += 1
        previewStart = nil
        started = date
        lastPollSuccess = now
        recording = true; processing = false; deadline = nil; idlePolls = 0
        gate.reset(); smoothed = 0; partialUntil = 0
        show(.silent); animateCue("start")
        status = "Listening"
        if liveMeter { meter.start() }
        note("Recording started")
    }
    private func endRecording() {
        guard recording else { return }
        recording = false; meter.stop(); processing = true
        deadline = now + 120
        status = "Transcribing"
        note("Recording stopped")
    }
    private func outcome(_ next: BalancedRimPhase) {
        guard recording || processing || previewStart != nil || (panel?.isVisible == true && deadline == nil) else { return }
        recording = false; processing = false; meter.stop()
        let key = next == .error ? "error" : "success"
        animateCue(key); show(next)
        deadline = now + BalancedRimMotion.feedbackDwell(for: next, soundDuration: cue?.0.duration)
        status = next == .error ? "Error" : "Text inserted"
        note(next == .error ? "Error feedback" : "Insertion feedback")
    }
    private func fade() {
        recording = false; processing = false; meter.stop()
        previewStart = nil; deadline = nil; cue = nil
        if fadeDeadline == nil, panel?.isVisible == true {
            panel?.rim.hide(reducedMotion: reduced)
            fadeDeadline = now + (reduced ? 0 : BalancedRimMotion.exit)
        }
        status = "Ready"
    }
    private func handle(_ event: TypeWhisperEvent) {
        guard active else { return }
        switch event {
        case .recordingStarted(let p):
            begin(p.timestamp)
        case .recordingStopped(let p):
            if p.timestamp >= started { endRecording() }
        case .textInserted(let p):
            if p.timestamp >= started && (recording || processing) { outcome(.inputted) }
        case .transcriptionFailed(let p):
            if p.timestamp >= started && (recording || processing) { outcome(.error) }
        case .partialTranscriptionUpdate(let p):
            if recording && p.timestamp >= started && !p.text.isEmpty { partialUntil = now + 0.22 }
        case .transcriptionCompleted:
            // This is not necessarily insertion (clipboard/action workflows).
            if processing { deadline = min(deadline ?? now + 1.5, now + 1.5) }
        default: break
        }
    }
    func preview(error: Bool) {
        guard !recording && !processing else { return }
        prepareCues()
        previewError = error
        previewStart = now; deadline = nil; gate.reset()
        show(.silent); animateCue("start"); status = "Preview"
        note("Native preview started")
    }
    func stopPreview() { if previewStart != nil { fade() } }
    func reset() { thickness = 9; radius = 18 }
    func openSettings() { host?.openSettingsSidebarItem("balanced-rim") }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0/30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    private struct Discovery: Decodable { let port: UInt16; let token: String }
    private struct DictationStatus: Decodable { let state: String }
    private func poll() {
        guard pollTask == nil, previewStart == nil, now-lastPoll > ((recording || processing) ? 0.25 : 1.0) else { return }
        lastPoll = now
        guard let data = try? Data(contentsOf: support.appendingPathComponent("api-discovery.json")),
              let config = try? JSONDecoder().decode(Discovery.self, from: data),
              let url = URL(string: "http://127.0.0.1:\(config.port)/v1/dictation/status") else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let generation = sessionGeneration
        pollTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pollTask = nil }
            guard let (data,response) = try? await self.statusSession.data(for: request),
                  let response = response as? HTTPURLResponse, response.statusCode == 200,
                  let s = try? JSONDecoder().decode(DictationStatus.self, from: data),
                  self.active, self.previewStart == nil, generation == self.sessionGeneration else { return }
            self.lastPollSuccess = self.now
            self.applyAPIState(s.state)
        }
    }
    private func applyAPIState(_ state: String) {
        let previous = previousAPIState; previousAPIState = state
        if recording {
            if state == "recording" { idlePolls = 0 }
            else if state == "processing" { endRecording() }
            else if state == "idle" || state == "inserting" || state == "error" {
                idlePolls += 1
                if idlePolls >= 2 {
                    if state == "error" { outcome(.error) } else { fade() }
                }
            }
        } else if processing {
            if state == "error" { outcome(.error) }
            else if state == "idle" {
                // Let insertion event arrive first; if there is none, fade.
                deadline = min(deadline ?? now + 0.5, now + 0.5)
            } else if previous == "recording" && state == "inserting" {
                deadline = min(deadline ?? now + 1.5, now + 1.5)
            }
        }
    }
    private func tick() {
        guard active else { return }
        let t = now
        if recording || processing { poll() }
        if recording && t-lastPollSuccess > 4 { fade(); note("Meter stopped: host status unavailable") }
        var level = 0.0
        if let p = previewStart {
            let elapsed = t-p
            if elapsed < 0.55 { show(.silent) }
            else if elapsed < 2.3 || (elapsed > 3.3 && elapsed < 4.8) {
                show(.speaking)
                level = 0.35 + 0.65 * abs(sin(elapsed*7.6)*cos(elapsed*2.9))
            } else if elapsed < 3.3 { show(.silent) }
            else if elapsed < 4.8 { show(.speaking) }
            else if deadline == nil && fadeDeadline == nil {
                outcome(previewError ? .error : .inputted)
            }
        } else if recording {
            level = Double(meter.level())
            if t < partialUntil { level = max(level, 0.18) }
            show(gate.update(level: Float(level), now: t))
        }
        if let deadline, t >= deadline { fade() }
        if let f = fadeDeadline, t >= f {
            panel?.orderOut(nil); fadeDeadline = nil; lastTick = nil
            timer?.invalidate(); timer = nil
            note("Rim hidden; cycle completed")
        }
        guard panel?.isVisible == true, fadeDeadline == nil else { return }
        let dt = min(0.08,max(0.001,t-(lastTick ?? t-0.033))); lastTick=t
        smoothed = BalancedRimMotion.smoothedLevel(current: smoothed, target: phase == .speaking ? level : 0, dt: dt)
        panel?.rim.updateLight(phase: phase, level: smoothed, cue: cue.map { $0.0.energy(at: t-$0.1) } ?? 0, reducedMotion: reduced)
    }
}

struct RimSettings: View {
    @ObservedObject var model: RimController
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Balanced Rim").font(.title2.bold())
            Text("Screen-edge illumination with TypeWhisper’s recording and insertion events.").foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Rim thickness")
                        Slider(value: $model.thickness, in: 1...18, step: 1).accessibilityLabel("Rim thickness")
                        Text("\(Int(model.thickness)) pt").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    HStack {
                        Text("Corner radius")
                        Slider(value: $model.radius, in: 0...40, step: 1).accessibilityLabel("Corner radius")
                        Text("\(Int(model.radius)) pt").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    Toggle("Live microphone level (only during dictation)", isOn: $model.liveMeter)
                    Text("The level meter does not save or transmit audio. Disable it if your audio device conflicts with the meter.").font(.caption).foregroundStyle(.secondary)
                    Button("Reset geometry") { model.reset() }
                }.padding(6)
            }
            HStack(spacing: 12) {
                Button("Preview success") { model.preview(error: false) }.buttonStyle(.borderedProminent)
                Button("Preview error") { model.preview(error: true) }
                Button("Stop preview") { model.stopPreview() }
            }
            Text(model.status).font(.caption).foregroundStyle(.secondary)
            Text("Blue = speaking · Yellow = silent · Green = inserted · Red = error").font(.caption)
            Text("The original indicator is managed in Appearance. This plugin does not modify the signed TypeWhisper application.").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }.padding(20).frame(minWidth: 440, minHeight: 320)
    }
}

@objc(BalancedRimPlugin)
final class BalancedRimPlugin: NSObject, PluginUserInterfaceProviding, @unchecked Sendable {
    static let pluginId = pluginID
    static let pluginName = "Balanced Rim"
    @MainActor private lazy var controller = RimController()
    required override init() { super.init() }
    func activate(host: HostServices) { Task { @MainActor in controller.activate(host) } }
    func deactivate() { Task { @MainActor in controller.deactivate() } }
    @MainActor var settingsView: AnyView? { AnyView(RimSettings(model: controller)) }
    @MainActor var settingsSidebarItems: [PluginSettingsSidebarItemDescriptor] {
        [.init(id: "balanced-rim", title: "Balanced Rim", systemImageName: "rectangle.dashed")]
    }
    @MainActor func settingsSidebarView(for itemId: String) -> AnyView? { itemId == "balanced-rim" ? settingsView : nil }
    @MainActor var appMenuCommands: [PluginCommandDescriptor] { primaryMenuBarCommands }
    @MainActor var primaryMenuBarCommands: [PluginCommandDescriptor] {
        [.init(id: "preview", title: "Preview Balanced Rim", systemImageName: "rectangle.dashed"), .init(id: "settings", title: "Balanced Rim Settings", systemImageName: "slider.horizontal.3")]
    }
    @MainActor func performPluginCommand(_ commandId: String) {
        if commandId == "preview" { controller.preview(error: false) }
        else if commandId == "settings" { controller.openSettings() }
    }
}
