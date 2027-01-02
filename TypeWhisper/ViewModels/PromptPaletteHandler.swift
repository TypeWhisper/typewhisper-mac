import AppKit
import ApplicationServices
import Foundation
import os
import TypeWhisperPluginSDK

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "PromptPaletteHandler")

/// Clipboard content that the app it came from marked as confidential, for example a password.
enum ConfidentialClipboard {
    /// The nspasteboard.org marker, and the one 1Password used before it. Transient and
    /// auto-generated content is not confidential: text expanders and TypeWhisper itself
    /// set those markers on ordinary text.
    static let markerTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"),
        .init("com.agilebits.onepassword")
    ]

    static func isMarked(_ pasteboard: NSPasteboard) -> Bool {
        let itemTypes = (pasteboard.pasteboardItems ?? []).flatMap(\.types)
        return !markerTypes.isDisjoint(with: itemTypes + (pasteboard.types ?? []))
    }

    /// Shown in the palette above the recent transcriptions.
    static var recentTranscriptionsMessage: String {
#if APPSTORE
        localizedAppText(
            "The clipboard content is private and is not used. Copy other text, or choose a recent transcription to insert.",
            de: "Der Inhalt der Zwischenablage ist vertraulich und wird nicht verwendet. Kopiere anderen Text oder wähle eine letzte Transkription zum Einfügen."
        )
#else
        localizedAppText(
            "The clipboard content is private and is not used. Select some text, or choose a recent transcription to insert.",
            de: "Der Inhalt der Zwischenablage ist vertraulich und wird nicht verwendet. Markiere Text oder wähle eine letzte Transkription zum Einfügen."
        )
#endif
    }

    /// Shown as feedback when there is nothing else to choose. Workflows in the App Store
    /// edition work on copied text only, so selecting text would not help there.
    static var missingTextMessage: String {
#if APPSTORE
        localizedAppText(
            "The clipboard content is private and is not used. Copy other text first.",
            de: "Der Inhalt der Zwischenablage ist vertraulich und wird nicht verwendet. Kopiere zuerst anderen Text."
        )
#else
        localizedAppText(
            "The clipboard content is private and is not used. Select some text first.",
            de: "Der Inhalt der Zwischenablage ist vertraulich und wird nicht verwendet. Markiere zuerst etwas Text."
        )
#endif
    }
}

@MainActor
final class PromptPaletteHandler {
    private enum UnavailableReason {
        case noText
        case confidentialClipboard
    }

    private enum InsertionOutcome {
        case failed
        case insertedViaAccessibility
        case insertedViaPaste
        case copiedToClipboard
    }

    private struct PaletteContext {
        let text: String
        let selection: TextInsertionService.TextSelection?
        let focusedElement: AXUIElement?
        let activeApp: (name: String?, bundleId: String?, url: String?)
        let browserInfoTask: Task<(url: String?, title: String?), Never>?
        let selectionViaCopy: Bool
        let deferredClipboardRestore: TextInsertionService.DeferredClipboardRestore?
        /// Nothing was selected, so `text` is whatever was already on the clipboard.
        var isFromClipboard = false
    }
    private var paletteContext: PaletteContext?

    private let promptPaletteController: any PromptPaletteControlling
    private let textInsertionService: TextInsertionService
    private let workflowService: WorkflowService
    private let historyService: HistoryService
    private let recentTranscriptionStore: RecentTranscriptionStore
    private let workflowTextProcessingService: WorkflowTextProcessingService
    private let soundService: SoundService
    private let accessibilityAnnouncementService: AccessibilityAnnouncementService
    private let activateAppForInsertionOverride: (@MainActor (String?) async -> Bool)?

    var onShowNotchFeedback: ((String, String, TimeInterval, Bool, String?) -> Void)?
    var onWorkflowProcessingChanged: ((Bool) -> Void)?
    var onShowError: ((String) -> Void)?
    var executeActionPlugin: ((any ActionPlugin, String, String,
        (name: String?, bundleId: String?, url: String?), String?, String?) async throws -> Void)?
    var getActionFeedback: (() -> (message: String?, icon: String?, duration: TimeInterval))?
    var getPreserveClipboard: (() -> Bool)?

#if !APPSTORE
    private var pendingFocusTasks = 0
    var ownsKeyboardFocus: Bool { isVisible || pendingFocusTasks > 0 }
#endif
    var isVisible: Bool { promptPaletteController.isVisible }

    init(
        textInsertionService: TextInsertionService,
        workflowService: WorkflowService,
        historyService: HistoryService,
        recentTranscriptionStore: RecentTranscriptionStore,
        promptProcessingService: PromptProcessingService,
        workflowTextProcessingService: WorkflowTextProcessingService? = nil,
        soundService: SoundService,
        accessibilityAnnouncementService: AccessibilityAnnouncementService,
        promptPaletteController: any PromptPaletteControlling = PromptPaletteController(),
        activateAppForInsertionOverride: (@MainActor (String?) async -> Bool)? = nil
    ) {
        self.promptPaletteController = promptPaletteController
        self.textInsertionService = textInsertionService
        self.workflowService = workflowService
        self.historyService = historyService
        self.recentTranscriptionStore = recentTranscriptionStore
        self.workflowTextProcessingService = workflowTextProcessingService
            ?? WorkflowTextProcessingService(
                promptProcessingService: promptProcessingService,
                translationService: nil,
                workflowService: workflowService
            )
        self.soundService = soundService
        self.accessibilityAnnouncementService = accessibilityAnnouncementService
        self.activateAppForInsertionOverride = activateAppForInsertionOverride
    }

    func hide() {
        promptPaletteController.hide()
    }

    func triggerSelection(currentState: DictationViewModel.State, soundFeedbackEnabled: Bool) {
        // Toggle behavior
        if promptPaletteController.isVisible {
            promptPaletteController.hide()
            return
        }
        guard currentState == .idle else { return }

        let workflows = workflowService.workflows.filter { $0.isEnabled && $0.isManuallyRunnable }
        let recentEntries = recentTranscriptionStore.mergedEntries(historyRecords: historyService.recentRecords)
        guard !workflows.isEmpty || !recentEntries.isEmpty else { return }

        if workflows.isEmpty {
            showPalette(
                context: nil,
                workflows: [],
                recentEntries: recentEntries,
                soundFeedbackEnabled: soundFeedbackEnabled
            )
            return
        }

        let activeApp = textInsertionService.captureActiveApp()
        let browserInfoTask = makeBrowserInfoTask(activeApp: activeApp)

        resolveTextContext(
            activeApp: activeApp,
            browserInfoTask: browserInfoTask,
            deferClipboardRestoreForCopyFallback: false,
            onUnavailable: { [weak self] reason in
                guard let self else { return }
                guard !recentEntries.isEmpty else {
                    self.showMissingTextFeedback(reason: reason, soundFeedbackEnabled: soundFeedbackEnabled)
                    return
                }
                self.showPalette(
                    context: nil,
                    workflows: [],
                    recentEntries: recentEntries,
                    notice: reason == .confidentialClipboard
                        ? ConfidentialClipboard.recentTranscriptionsMessage
                        : nil,
                    soundFeedbackEnabled: soundFeedbackEnabled
                )
            }
        ) { [weak self] context in
            self?.showPalette(
                context: context,
                workflows: workflows,
                recentEntries: recentEntries,
                soundFeedbackEnabled: soundFeedbackEnabled
            )
        }
    }

    func processWorkflowDirectly(
        workflow: Workflow,
        currentState: DictationViewModel.State,
        soundFeedbackEnabled: Bool
    ) {
        guard currentState == .idle,
              workflow.isEnabled,
              workflow.isManuallyRunnable else {
            return
        }

        let activeApp = textInsertionService.captureActiveApp()
        let browserInfoTask = makeBrowserInfoTask(activeApp: activeApp)

        resolveTextContext(
            activeApp: activeApp,
            browserInfoTask: browserInfoTask,
            deferClipboardRestoreForCopyFallback: getPreserveClipboard?() ?? false,
            onUnavailable: { [weak self] reason in
                self?.showMissingTextFeedback(reason: reason, soundFeedbackEnabled: soundFeedbackEnabled)
            }
        ) { [weak self] context in
            guard let self else { return }
            guard !context.isFromClipboard else {
                // The clipboard may hold something the user did not mean to send to
                // the workflow's provider, so the palette shows it and waits for Return.
                self.showPalette(
                    context: context,
                    workflows: [workflow],
                    recentEntries: [],
                    soundFeedbackEnabled: soundFeedbackEnabled
                )
                return
            }
            self.processStandaloneWorkflow(
                workflow: workflow,
                context: context,
                soundFeedbackEnabled: soundFeedbackEnabled
            )
        }
    }

    private func makeBrowserInfoTask(
        activeApp: (name: String?, bundleId: String?, url: String?)
    ) -> Task<(url: String?, title: String?), Never>? {
        guard let bundleId = activeApp.bundleId else { return nil }
        let tis = textInsertionService
        return Task {
            await tis.resolveBrowserInfo(bundleId: bundleId)
        }
    }

    private func resolveTextContext(
        activeApp: (name: String?, bundleId: String?, url: String?),
        browserInfoTask: Task<(url: String?, title: String?), Never>?,
        deferClipboardRestoreForCopyFallback: Bool,
        onUnavailable: @escaping (UnavailableReason) -> Void,
        completion: @escaping (PaletteContext) -> Void
    ) {
        if let sel = textInsertionService.getTextSelection() {
            logger.info("[PromptPalette] Got selected text via AX, length=\(sel.text.count, privacy: .public)")
            completion(PaletteContext(
                text: sel.text,
                selection: sel,
                focusedElement: nil,
                activeApp: activeApp,
                browserInfoTask: browserInfoTask,
                selectionViaCopy: false,
                deferredClipboardRestore: nil
            ))
        } else {
            let tis = textInsertionService
#if !APPSTORE
            pendingFocusTasks += 1
#endif
            Task {
#if !APPSTORE
                defer { pendingFocusTasks -= 1 }
#endif
                if deferClipboardRestoreForCopyFallback,
                   let copied = await tis.getTextSelectionViaCopyPreservingClipboardForInsertion() {
                    logger.info("[PromptPalette] Got selected text via Cmd+C, length=\(copied.text.count, privacy: .public)")
                    completion(PaletteContext(
                        text: copied.text,
                        selection: nil,
                        focusedElement: nil,
                        activeApp: activeApp,
                        browserInfoTask: browserInfoTask,
                        selectionViaCopy: true,
                        deferredClipboardRestore: copied.deferredClipboardRestore
                    ))
                } else if !deferClipboardRestoreForCopyFallback,
                          let copied = await tis.getTextSelectionViaCopy() {
                    logger.info("[PromptPalette] Got selected text via Cmd+C, length=\(copied.count, privacy: .public)")
                    completion(PaletteContext(
                        text: copied,
                        selection: nil,
                        focusedElement: nil,
                        activeApp: activeApp,
                        browserInfoTask: browserInfoTask,
                        selectionViaCopy: true,
                        deferredClipboardRestore: nil
                    ))
                } else if ConfidentialClipboard.isMarked(tis.pasteboardProvider()) {
                    logger.info("[PromptPalette] No selection, clipboard is marked as confidential")
                    onUnavailable(.confidentialClipboard)
                } else if let clipboard = tis.pasteboardProvider().string(forType: .string), !clipboard.isEmpty {
                    let focusedElement = tis.getFocusedTextElement()
                    logger.info("[PromptPalette] No selection, using clipboard, length=\(clipboard.count, privacy: .public)")
                    completion(PaletteContext(
                        text: clipboard,
                        selection: nil,
                        focusedElement: focusedElement,
                        activeApp: activeApp,
                        browserInfoTask: browserInfoTask,
                        selectionViaCopy: false,
                        deferredClipboardRestore: nil,
                        isFromClipboard: true
                    ))
                } else {
                    logger.info("[PromptPalette] No text available")
                    onUnavailable(.noText)
                }
            }
        }
    }

    private func showPalette(
        context: PaletteContext?,
        workflows: [Workflow],
        recentEntries: [RecentTranscriptionStore.Entry],
        notice: String? = nil,
        soundFeedbackEnabled: Bool
    ) {
        paletteContext = context

        var entries: [PromptPaletteEntry] = []
        if context != nil {
            entries.append(contentsOf: workflows.map { .workflow($0) })
        }
        entries.append(contentsOf: recentEntries.map { .recentTranscription($0) })
        guard !entries.isEmpty else { return }

        let clipboardText = context?.isFromClipboard == true ? context?.text : nil
        if clipboardText != nil {
            accessibilityAnnouncementService.announce(PromptPaletteController.clipboardPreviewTitle)
        } else if let notice {
            accessibilityAnnouncementService.announce(notice)
        }
        promptPaletteController.show(entries: entries, clipboardText: clipboardText, notice: notice) { [weak self] entry in
            guard let self else { return }
            switch entry {
            case .workflow(let workflow):
                self.processStandaloneWorkflow(workflow: workflow, soundFeedbackEnabled: soundFeedbackEnabled)
            case .recentTranscription(let recentEntry):
                self.paletteContext = nil
#if !APPSTORE
                self.pendingFocusTasks += 1
#endif
                Task { @MainActor in
#if !APPSTORE
                    defer { self.pendingFocusTasks -= 1 }
#endif
                    await self.insertRecentTranscription(recentEntry)
                }
            }
        }
    }

    private func showMissingTextFeedback(reason: UnavailableReason, soundFeedbackEnabled: Bool) {
        let message = switch reason {
        case .noText: "Please select or copy some text first."
        case .confidentialClipboard: ConfidentialClipboard.missingTextMessage
        }
        soundService.play(.error, enabled: soundFeedbackEnabled)
        // The feedback banner announces itself to VoiceOver.
        onShowNotchFeedback?(message, "xmark.circle.fill", 2.5, true, "workflow")
        onShowError?(message)
    }

    private func processStandaloneWorkflow(workflow: Workflow, soundFeedbackEnabled: Bool) {
        guard let ctx = paletteContext else { return }
        paletteContext = nil

        processStandaloneWorkflow(
            workflow: workflow,
            context: ctx,
            soundFeedbackEnabled: soundFeedbackEnabled
        )
    }

    private func insertRecentTranscription(_ entry: RecentTranscriptionStore.Entry) async {
        do {
            let result = try await textInsertionService.insertText(
                entry.finalText,
                preserveClipboard: getPreserveClipboard?() ?? false,
                autoEnter: false,
                awaitPasteVerification: true
            )
            if result == .copiedToClipboard {
                onShowNotchFeedback?(TextInsertionService.manualPasteMessage, "doc.on.clipboard.fill", 4, false, nil)
                return
            }
            if result.leftFocusedTextUnchanged {
                onShowNotchFeedback?(
                    String(localized: "Text may not have been inserted"),
                    "exclamationmark.circle.fill",
                    2.5,
                    false,
                    nil
                )
            } else if result.hasUnverifiableUnchangedField {
                onShowNotchFeedback?(String(localized: "Paste requested"), "arrow.right", 2.5, false, nil)
            } else {
                onShowNotchFeedback?(String(localized: "Text inserted"), "checkmark.circle.fill", 2.5, false, nil)
            }
        } catch {
            onShowNotchFeedback?(error.localizedDescription, "xmark.circle.fill", 2.5, true, "recentTranscriptions")
        }
    }

    private func processStandaloneWorkflow(
        workflow: Workflow,
        context ctx: PaletteContext,
        soundFeedbackEnabled: Bool
    ) {
#if !APPSTORE
        pendingFocusTasks += 1
#endif
        onWorkflowProcessingChanged?(true)
        // Feedback banners announce themselves to VoiceOver, so the progress and
        // the result below need no separate announcement.
        onShowNotchFeedback?(workflow.name + "...", "ellipsis.circle", 30, false, nil)

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.textInsertionService.restoreClipboardIfNeeded(ctx.deferredClipboardRestore)
                self.onWorkflowProcessingChanged?(false)
#if !APPSTORE
                self.pendingFocusTasks -= 1
#endif
            }
            do {
                let browserInfo = await ctx.browserInfoTask?.value
                let resolvedUrl = browserInfo?.url ?? ctx.activeApp.url
                let resolvedApp = (
                    name: browserInfo?.title ?? ctx.activeApp.name,
                    bundleId: ctx.activeApp.bundleId,
                    url: resolvedUrl
                )
                let resolvedOutputFormat = WorkflowOutputFormatResolver.resolvedFormat(
                    storedFormat: workflow.output.format,
                    bundleIdentifier: ctx.activeApp.bundleId,
                    url: resolvedUrl
                )
                if workflow.output.format != nil {
                    logger.info(
                        "[PromptPalette] Workflow output format resolved: stored=\(workflow.output.format ?? "nil", privacy: .public), resolved=\(resolvedOutputFormat ?? "nil", privacy: .public), bundle=\(ctx.activeApp.bundleId ?? "nil", privacy: .public), url=\(resolvedUrl ?? "nil", privacy: .public)"
                    )
                }

                let result = try await workflowTextProcessingService.process(
                    workflow: workflow,
                    text: ctx.text,
                    resolvedOutputFormat: resolvedOutputFormat
                )
                guard !Task.isCancelled else { return }

                // Route to action plugin if configured
                if let actionPluginId = workflow.output.targetActionPluginId,
                   let actionPlugin = PluginManager.shared.actionPlugin(for: actionPluginId) {
                    try await executeActionPlugin?(
                        actionPlugin, actionPluginId, result,
                        resolvedApp, ctx.text, nil
                    )
                    soundService.play(.transcriptionSuccess, enabled: soundFeedbackEnabled)
                    let feedback = getActionFeedback?() ?? (message: nil, icon: nil, duration: 3.5)
                    onShowNotchFeedback?(
                        feedback.0 ?? "Done",
                        feedback.1 ?? "checkmark.circle.fill",
                        feedback.2,
                        false,
                        nil
                    )
                    return
                }

                let preserveClipboard = getPreserveClipboard?() ?? false
                let requiresPasteboardInsertion = ClipboardContentFormatter.requiresPasteboardInsertion(
                    outputFormat: resolvedOutputFormat
                )

                let insertionOutcome: InsertionOutcome
                if requiresPasteboardInsertion {
                    insertionOutcome = try await activateAndInsertText(
                        result,
                        bundleId: ctx.activeApp.bundleId,
                        preserveClipboard: preserveClipboard,
                        autoEnter: workflow.output.autoEnter,
                        outputFormat: resolvedOutputFormat,
                        deferredClipboardRestore: ctx.deferredClipboardRestore
                    )
                } else if let selection = ctx.selection {
                    insertionOutcome = await insertViaAXWithPasteFallback(
                        selection: selection,
                        result: result,
                        originalText: ctx.text,
                        bundleId: ctx.activeApp.bundleId,
                        preserveClipboard: preserveClipboard,
                        autoEnter: workflow.output.autoEnter,
                        outputFormat: resolvedOutputFormat,
                        deferredClipboardRestore: ctx.deferredClipboardRestore
                    )
                } else if ctx.selectionViaCopy {
                    insertionOutcome = try await activateAndInsertText(
                        result,
                        bundleId: ctx.activeApp.bundleId,
                        preserveClipboard: preserveClipboard,
                        autoEnter: workflow.output.autoEnter,
                        outputFormat: resolvedOutputFormat,
                        deferredClipboardRestore: ctx.deferredClipboardRestore
                    )
                } else if let element = ctx.focusedElement,
                          textInsertionService.isHiddenTextInputProxy(element) {
                    // Flutter's hidden input view refuses AX writes; only a paste reaches the field.
                    insertionOutcome = try await activateAndInsertText(
                        result,
                        bundleId: ctx.activeApp.bundleId,
                        preserveClipboard: preserveClipboard,
                        autoEnter: workflow.output.autoEnter,
                        outputFormat: resolvedOutputFormat,
                        deferredClipboardRestore: ctx.deferredClipboardRestore
                    )
                } else if let element = ctx.focusedElement {
                    insertionOutcome = textInsertionService.insertTextAt(element: element, text: result)
                        ? .insertedViaAccessibility
                        : .failed
                } else if Self.pastesWithoutFocusedElement || !textInsertionService.isAccessibilityGranted {
                    // The sandbox cannot reach the focused element, so paste at the caret instead.
                    // Without Accessibility, this leaves the text on the clipboard.
                    insertionOutcome = try await activateAndInsertText(
                        result,
                        bundleId: ctx.activeApp.bundleId,
                        preserveClipboard: preserveClipboard,
                        autoEnter: workflow.output.autoEnter,
                        outputFormat: resolvedOutputFormat,
                        deferredClipboardRestore: ctx.deferredClipboardRestore
                    )
                } else {
                    insertionOutcome = .failed
                }

                if workflow.output.autoEnter, insertionOutcome == .insertedViaAccessibility {
                    try? await Task.sleep(for: .milliseconds(50))
                    textInsertionService.simulateReturn()
                }

                if insertionOutcome == .copiedToClipboard {
                    soundService.play(.transcriptionSuccess, enabled: soundFeedbackEnabled)
                    onShowNotchFeedback?(TextInsertionService.manualPasteMessage, "doc.on.clipboard.fill", 4, false, nil)
                    return
                }

                if insertionOutcome == .failed && !preserveClipboard {
                    copyWorkflowResultToClipboard(result, outputFormat: resolvedOutputFormat)
                }

                soundService.play(.transcriptionSuccess, enabled: soundFeedbackEnabled)
                let feedbackMessage: String
                let feedbackIcon: String
                if insertionOutcome == .failed && preserveClipboard {
                    feedbackMessage = String(localized: "Insertion failed")
                    feedbackIcon = "xmark.circle"
                } else if insertionOutcome == .failed {
                    feedbackMessage = String(localized: "Copied to clipboard")
                    feedbackIcon = "doc.on.clipboard.fill"
                } else {
                    feedbackMessage = String(localized: "Text replaced")
                    feedbackIcon = "checkmark.circle.fill"
                }
                onShowNotchFeedback?(feedbackMessage, feedbackIcon, 2.5, false, nil)
            } catch {
                guard !Task.isCancelled else { return }
                soundService.play(.error, enabled: soundFeedbackEnabled)
                onShowNotchFeedback?(error.localizedDescription, "xmark.circle.fill", 2.5, true, "workflow")
            }
        }
    }

    private func copyWorkflowResultToClipboard(_ result: String, outputFormat: String?) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let formattedClipboardPayload = ClipboardContentFormatter.payload(
            for: result,
            outputFormat: outputFormat
        ) {
            formattedClipboardPayload.write(to: pasteboard)
        } else {
            pasteboard.setString(result, forType: .string)
        }
    }

    /// Try AX replace, verify it worked, fall back to activate+paste if silently ignored (Electron apps).
    private func insertViaAXWithPasteFallback(
        selection: TextInsertionService.TextSelection,
        result: String,
        originalText: String,
        bundleId: String?,
        preserveClipboard: Bool,
        autoEnter: Bool,
        outputFormat: String?,
        deferredClipboardRestore: TextInsertionService.DeferredClipboardRestore? = nil
    ) async -> InsertionOutcome {
        let replaced = textInsertionService.replaceSelectedText(in: selection, with: result)
        logger.info("[PromptPalette] replaceSelectedText reported: \(replaced)")

        // Verify AX replace actually worked (Electron apps report success but silently ignore it)
        if replaced {
            var currentText: AnyObject?
            AXUIElementCopyAttributeValue(selection.element, kAXSelectedTextAttribute as CFString, &currentText)
            if let text = currentText as? String, text == originalText {
                logger.warning("[PromptPalette] AX replace silently ignored, falling back to paste")
            } else {
                return .insertedViaAccessibility
            }
        }

        do {
            return try await activateAndInsertText(
                result,
                bundleId: bundleId,
                preserveClipboard: preserveClipboard,
                autoEnter: autoEnter,
                outputFormat: outputFormat,
                deferredClipboardRestore: deferredClipboardRestore
            )
        } catch {
            logger.error("[PromptPalette] Paste fallback failed: \(error.localizedDescription)")
            return .failed
        }
    }

    /// Activate the source app before delegating to the shared insertion service.
    private func activateAndInsertText(
        _ text: String,
        bundleId: String?,
        preserveClipboard: Bool,
        autoEnter: Bool,
        outputFormat: String?,
        deferredClipboardRestore: TextInsertionService.DeferredClipboardRestore? = nil
    ) async throws -> InsertionOutcome {
        if let activateAppForInsertionOverride {
            guard await activateAppForInsertionOverride(bundleId) else {
                return .failed
            }
            let result = try await textInsertionService.insertText(
                text,
                preserveClipboard: preserveClipboard,
                autoEnter: autoEnter,
                outputFormat: outputFormat,
                deferredClipboardRestore: deferredClipboardRestore
            )
            return Self.insertionOutcome(forPasteResult: result)
        }

        guard let bundleId,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            logger.warning("[PromptPalette] No running app for bundleId: \(bundleId ?? "nil")")
            return .failed
        }

        let initialFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if initialFrontmost == bundleId {
            logger.info("[PromptPalette] Source app already frontmost for insertion: \(bundleId)")
        } else {
            let activated = app.activate(from: NSRunningApplication.current)
            logger.info("[PromptPalette] activate(from:) for \(bundleId): \(activated)")
            try? await Task.sleep(for: .milliseconds(200))

            let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            guard frontmost == bundleId else {
                logger.warning("[PromptPalette] Could not activate \(bundleId), frontmost: \(frontmost ?? "nil")")
                return .failed
            }
        }

        let result = try await textInsertionService.insertText(
            text,
            preserveClipboard: preserveClipboard,
            autoEnter: autoEnter,
            outputFormat: outputFormat,
            deferredClipboardRestore: deferredClipboardRestore
        )
        return Self.insertionOutcome(forPasteResult: result)
    }

    /// The App Store edition cannot read the focused element of other apps, so finding none
    /// does not mean that no text field is focused.
#if APPSTORE
    private static let pastesWithoutFocusedElement = true
#else
    private static let pastesWithoutFocusedElement = false
#endif

    private static func insertionOutcome(
        forPasteResult result: TextInsertionService.InsertionResult
    ) -> InsertionOutcome {
        if result == .copiedToClipboard {
            return .copiedToClipboard
        }
        return .insertedViaPaste
    }
}
