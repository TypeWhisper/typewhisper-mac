import Foundation
import Combine

@MainActor
final class RemoteLinkViewModel: ObservableObject {
    nonisolated(unsafe) static var _shared: RemoteLinkViewModel?
    static var shared: RemoteLinkViewModel {
        guard let instance = _shared else {
            fatalError("RemoteLinkViewModel not initialized")
        }
        return instance
    }

    enum PairingState: Equatable {
        case closed
        case waiting
        case confirming(RemoteLinkPairingRequest)
        case finishing(RemoteLinkPairingRequest)
        case paired(String)
        case failed
    }

    @Published private(set) var isEnabled: Bool
    @Published var isWritingAllowed: Bool {
        didSet { defaults.set(isWritingAllowed, forKey: UserDefaultsKeys.remoteLinkWritingAllowed) }
    }
    @Published private(set) var isRunning = false
    @Published private(set) var isAdvertised = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var devices: [RemoteLinkDevice] = []
    @Published private(set) var pairingState: PairingState = .closed
    /// The QR code the pairing sheet shows. Its secret stays in memory.
    @Published private(set) var pairingInvitation: RemoteLinkPairingInvitation?
    /// Wrong codes entered for the current code request.
    @Published private(set) var pairingCodeMismatches = 0

    /// A typo is forgiven; after this many wrong codes the request is declined.
    static let maxPairingCodeMismatches = 3

    let computerName = RemoteLinkServer.computerName()

    /// Paired devices are a Premium feature; without access the listener does not start.
    var hasPremiumAccess: Bool { premiumAccess() }

    private let server: RemoteLinkServer
    private let defaults: UserDefaults
    private let premiumAccess: @MainActor () -> Bool
    private var premiumObservation: AnyCancellable?
    private var approval: (request: RemoteLinkPairingRequest, continuation: CheckedContinuation<Bool, Never>)?

    init(
        server: RemoteLinkServer,
        defaults: UserDefaults = .standard,
        premiumAccess: @escaping @MainActor () -> Bool = { true }
    ) {
        self.server = server
        self.defaults = defaults
        self.premiumAccess = premiumAccess
        isEnabled = defaults.bool(forKey: UserDefaultsKeys.remoteLinkEnabled)
        isWritingAllowed = defaults.bool(forKey: UserDefaultsKeys.remoteLinkWritingAllowed)
        devices = server.store.devices()

        server.onStateChange = { [weak self] state, generation in
            Task { @MainActor in self?.apply(state, generation: generation) }
        }
        server.onAdvertisingChange = { [weak self] advertised, generation in
            Task { @MainActor in self?.applyAdvertising(advertised, generation: generation) }
        }
        server.onDevicesChange = { [weak self] in
            Task { @MainActor in self?.reloadDevices() }
        }
        server.onPairingFinished = { [weak self] device in
            Task { @MainActor in self?.pairingFinished(device) }
        }
        server.onPairingInvitationChange = { [weak self] in
            Task { @MainActor in self?.reloadPairingInvitation() }
        }
    }

    func startIfEnabled() {
        guard isEnabled, premiumAccess() else { return }
        start()
    }

    /// Paired devices are a Premium feature: losing access stops the listener,
    /// regaining it starts the listener again if the user had it on.
    func observePremiumChanges(_ changes: [AnyPublisher<Void, Never>]) {
        premiumObservation = Publishers.MergeMany(changes)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.premiumAccessChanged() }
    }

    func premiumAccessChanged() {
        if premiumAccess() {
            // `isRunning` turns true only once the listener is ready; a
            // listener that is still starting must not be replaced.
            if isEnabled && !server.isListening { start() }
        } else {
            // A listener that is still starting or waiting for Local Network
            // permission has not reported `isRunning` yet; stop it anyway.
            endPairing()
            stop()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: UserDefaultsKeys.remoteLinkEnabled)
        if enabled {
            start()
        } else {
            endPairing()
            stop()
        }
    }

    func stop() {
        server.stop()
        isRunning = false
        isAdvertised = false
    }

    func beginPairing() {
        pairingState = .waiting
        server.openPairing { [weak self] request in
            await self?.requestApproval(request) ?? false
        }
        reloadPairingInvitation()
    }

    func endPairing() {
        server.closePairing()
        resolveApproval(false)
        pairingState = .closed
        pairingInvitation = nil
    }

    /// Approves the request if `enteredCode` is the code the device shows.
    /// The Mac does not display the code, so approving takes a look at the
    /// device that is being paired; a device that only claims its name
    /// cannot be approved by mistake.
    func approvePairing(enteredCode: String) {
        guard case .confirming(let request) = pairingState else { return }
        guard enteredCode.filter(\.isNumber) == request.code else {
            pairingCodeMismatches += 1
            if pairingCodeMismatches >= Self.maxPairingCodeMismatches {
                resolveApproval(false)
                pairingState = .failed
            }
            return
        }
        pairingState = .finishing(request)
        resolveApproval(true)
    }

    /// After a failed code request the QR code is still valid, so the sheet
    /// waits again without replacing it. Without one it opens pairing anew.
    /// Either way a device whose code request was declined may send another.
    func retryPairing() {
        if pairingInvitation != nil, server.pairingInvitation == pairingInvitation {
            server.liftPairingDenials()
            pairingState = .waiting
        } else {
            beginPairing()
        }
    }

    func denyPairing() {
        resolveApproval(false)
        pairingState = .waiting
    }

    func removeDevice(_ device: RemoteLinkDevice) {
        devices.removeAll { $0.id == device.id }
        let server = server
        Task.detached {
            server.removeDevice(id: device.id)
        }
    }

    private func start() {
        guard premiumAccess() else { return }
        errorMessage = nil
        do {
            try server.start()
        } catch {
            errorMessage = error.localizedDescription
            isRunning = false
        }
    }

    /// The listener can be stopped or replaced while an update waits for the
    /// main actor: "ready" and "visible" only count for a listener that still
    /// runs, failures and stops only for the current one.
    private func apply(_ state: RemoteLinkServer.State, generation: Int) {
        if case .ready = state {
            guard server.isActiveListener(generation) else { return }
        } else {
            guard server.isCurrentListener(generation) else { return }
        }
        switch state {
        case .ready:
            isRunning = true
            errorMessage = nil
        case .stopped:
            isRunning = false
            isAdvertised = false
        case .failed(let message):
            isRunning = false
            isAdvertised = false
            errorMessage = message
        }
    }

    private func applyAdvertising(_ advertised: Bool, generation: Int) {
        let applies = advertised ? server.isActiveListener(generation) : server.isCurrentListener(generation)
        guard applies else { return }
        isAdvertised = advertised
    }

    private func reloadDevices() {
        devices = server.store.devices()
    }

    /// The server renews the secret while the sheet stays open and burns it
    /// once a device used it; the current one is always read from there.
    private func reloadPairingInvitation() {
        pairingInvitation = pairingState == .closed ? nil : server.pairingInvitation
    }

    private func requestApproval(_ request: RemoteLinkPairingRequest) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                resolveApproval(false)
                guard !Task.isCancelled, pairingState != .closed else {
                    continuation.resume(returning: false)
                    return
                }
                approval = (request, continuation)
                pairingCodeMismatches = 0
                pairingState = .confirming(request)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelApproval(for: request)
            }
        }
    }

    private func cancelApproval(for request: RemoteLinkPairingRequest) {
        guard approval?.request == request else { return }
        resolveApproval(false)
        if pairingState == .confirming(request) {
            pairingState = .failed
        }
    }

    private func resolveApproval(_ decision: Bool) {
        guard let pending = approval else { return }
        approval = nil
        pending.continuation.resume(returning: decision)
    }

    private func pairingFinished(_ device: RemoteLinkDevice?) {
        guard pairingState != .closed else { return }
        if let device {
            // A device that scanned the QR code pairs without a decision
            // here; a code request still waiting for one is declined.
            resolveApproval(false)
            pairingState = .paired(device.name)
        } else if case .waiting = pairingState {
            return
        } else if case .paired = pairingState {
            // The declined code request ends after the pairing that succeeded.
            return
        } else {
            pairingState = .failed
        }
    }
}
