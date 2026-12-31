import Accessibility
import AppKit
import SwiftUI

/// Shows the notice in a small window of its own. It takes the keyboard without bringing
/// TypeWhisper to the front, so the call or its browser window stays where it is.
@MainActor
final class MeetingRecordingNoticePanelController: MeetingRecordingNoticePresenting {
    private var panel: MeetingRecordingNoticePanel?
    private var presentation = 0

    func present(
        _ action: MeetingRecordingNoticeAction,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        dismiss()
        let presentation = presentation
        // A panel cannot become key while the menu bar menu is still open.
        MenuBarActionDispatcher.performAfterMenuDismissal { [weak self] in
            guard let self, self.presentation == presentation else { return }
            self.show(action) { [weak self] confirmed in
                self?.dismiss()
                completion(confirmed)
            }
        }
    }

    func dismiss() {
        presentation += 1
        panel?.orderOut(nil)
        panel = nil
    }

    private func show(_ action: MeetingRecordingNoticeAction, answer: @escaping @MainActor (Bool) -> Void) {
        let panel = MeetingRecordingNoticePanel()
        // The window has no visible title. VoiceOver names it by this.
        panel.title = action.title
        panel.onCancel = { answer(false) }
        let hosting = NSHostingView(rootView: MeetingRecordingNoticeView(action: action, answer: answer))
        let size = hosting.fittingSize
        panel.contentView = hosting
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            panel.setFrame(NSRect(
                x: (visible.midX - size.width / 2).rounded(),
                y: (visible.midY - size.height / 2 + visible.height * 0.12).rounded(),
                width: size.width,
                height: size.height
            ), display: true)
        }
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        if NSWorkspace.shared.isVoiceOverEnabled {
            AccessibilityNotification.Announcement(
                AccessibilityAnnouncementService.announcement("\(action.title) \(action.message)", isUrgent: true)
            ).post()
        }
    }
}

private final class MeetingRecordingNoticePanel: NSPanel {
    var onCancel: (() -> Void)?

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = FloatingPanelSpacePolicy.selectionPaletteCollectionBehavior
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        setAccessibilitySubrole(.dialog)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

extension MeetingRecordingNoticeAction {
    var title: String {
        switch notice {
        case .recording: String(localized: "recordingNotice.title")
        case .automaticRecording: String(localized: "recordingNotice.automatic.title")
        }
    }

    var message: String {
        switch notice {
        case .recording: String(localized: "recordingNotice.message")
        case .automaticRecording: String(localized: "recordingNotice.automatic.message")
        }
    }

    /// The button is named after what the user chose.
    var confirmTitle: String {
        switch self {
        case .record: String(localized: "recordingNotice.record")
        case .joinAndRecord: String(localized: "calendarMeeting.menu.joinAndRecord")
        case .turnOnAutomaticRecording: String(localized: "recordingNotice.automatic.turnOn")
        }
    }

    fileprivate var systemImage: String {
        switch notice {
        case .recording: "person.2.wave.2"
        case .automaticRecording: "calendar.badge.clock"
        }
    }
}

struct MeetingRecordingNoticeView: View {
    let action: MeetingRecordingNoticeAction
    let answer: @MainActor (_ confirmed: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: action.systemImage)
                .font(.system(size: 26))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(verbatim: action.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: action.message)
                .font(.callout)
            Text(String(localized: "recordingNotice.once"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(String(localized: "Cancel")) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("recordingNotice.cancel")
                Button(action.confirmTitle) { answer(true) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("recordingNotice.confirm")
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(18)
        .frame(width: 390)
        .background(
            Color(nsColor: .windowBackgroundColor),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12))
        )
    }
}

/// For who already used automatic recording before the notice existed. It stops nothing
/// and stays in the meeting settings until it was read.
struct AutomaticRecordingNoticeCard: View {
    @ObservedObject var notices: MeetingRecordingNotices

    var body: some View {
        if !notices.isConfirmed(.automaticRecording) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        String(localized: "recordingNotice.automatic.existing.title"),
                        systemImage: "person.2.wave.2"
                    )
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    Text(String(localized: "recordingNotice.automatic.existing.message"))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(String(localized: "recordingNotice.gotIt")) {
                        notices.confirm(.automaticRecording)
                    }
                    .accessibilityIdentifier("recordingNotice.gotIt")
                }
            }
        }
    }
}
