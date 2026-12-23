import Foundation
import TypeWhisperPluginSDK
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "PostProcessingPipeline")

func isPostProcessingCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let urlError = error as? URLError, urlError.code == .cancelled { return true }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
}

struct PostProcessingResult {
    let text: String
    let appliedSteps: [String]
    let fallback: PostProcessingFallback?
}

struct PostProcessingFallback: Equatable, Sendable {
    let failedStep: String
    let reason: String
}

@MainActor
final class PostProcessingPipeline {
    private let snippetService: SnippetService
    private let dictionaryService: DictionaryService
    private let appFormatterService: AppFormatterService?
    private let speechPunctuationService: SpeechPunctuationService
    private let punctuationStrategyResolver: PunctuationStrategyResolver
    /// Terminals added in Settings, which keep greetings on one line like the built-in ones.
    var terminalBundleIdentifiersProvider: () -> [String] = {
        UserDefaults.standard.stringArray(forKey: UserDefaultsKeys.terminalAppBundleIdentifiers) ?? []
    }

    init(
        snippetService: SnippetService,
        dictionaryService: DictionaryService,
        appFormatterService: AppFormatterService? = nil,
        speechPunctuationService: SpeechPunctuationService = SpeechPunctuationService(),
        punctuationStrategyResolver: PunctuationStrategyResolver
    ) {
        self.snippetService = snippetService
        self.dictionaryService = dictionaryService
        self.appFormatterService = appFormatterService
        self.speechPunctuationService = speechPunctuationService
        self.punctuationStrategyResolver = punctuationStrategyResolver
    }

    func process(
        text: String,
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext? = nil,
        llmHandler: ((String) async throws -> String)? = nil,
        outputFormat: String? = nil,
        llmStepName: String? = nil,
        normalizeNumbers: Bool? = nil,
        llmFailureFallbackText: String? = nil,
        deferUsageCountSaves: Bool = false,
        pendingBrowserURL: (() async -> String?)? = nil,
        llmOutputLanguage: String? = nil
    ) async throws -> PostProcessingResult {
        // Collect plugin processors with their priorities
        let plugins = PluginManager.shared.postProcessors
        let steps = orderedSteps(
            includesLLMStep: llmHandler != nil,
            outputFormat: outputFormat,
            plugins: plugins,
            // An engine that writes line breaks lays out the text itself.
            breaksParagraphs: ParagraphBreaker.isEnabled()
                && !text.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isNewline)
        )

        var result = text
        var appliedSteps: [String] = []
        // Tracks correction usage across the pre- and post-LLM passes so each correction is
        // counted at most once per dictation, and the pre-LLM pass counts only if processing
        // succeeds (a fallback or cancellation inserts text without its corrections).
        var correctionUsage = CorrectionUsageLedger()
        // The language of the text once the LLM step changed it, such as a translation's
        // target; the final correction pass reads Han text by it.
        var languageAfterLLM: String?

        func stepName(for id: Int) -> String {
            switch id {
            case -6: return "Number Normalization"
            case -7: return "Time Notation"
            case -9: return "Email Addresses"
            case -10: return "Greeting Comma"
            case -11: return "Greeting Lines"
            case -12: return "Paragraphs"
            case -4: return "Formatting"
            case -5: return "Speech Punctuation"
            case -1: return llmStepName ?? "Prompt"
            case -2: return "Snippets"
            case -3, -8: return "Corrections"
            default: return plugins[id].processorName
            }
        }

        for step in steps {
            let before = result
            let name = stepName(for: step.id)
            let stepStart = ContinuousClock.now
            do {
                switch step.id {
                case -1:
                    // A cancel while an earlier step waited (the browser URL for Greeting
                    // Lines) must not start the model.
                    if Task.isCancelled { throw CancellationError() }
                    result = try await llmHandler!(result)
                    if result != before, let llmOutputLanguage {
                        languageAfterLLM = llmOutputLanguage
                    }
                case -11, -12:
                    let stepContext = await lineLayoutContext(
                        step: step.id,
                        for: result,
                        context: context,
                        dictationContext: dictationContext,
                        outputFormat: outputFormat,
                        pendingBrowserURL: pendingBrowserURL
                    )
                    result = applyBuiltInStep(
                        step.id,
                        to: result,
                        context: stepContext,
                        dictationContext: dictationContext,
                        outputFormat: outputFormat,
                        normalizeNumbers: normalizeNumbers,
                        deferUsageCountSave: deferUsageCountSaves,
                        correctionUsage: &correctionUsage
                    )
                case let id where id < 0:
                    result = applyBuiltInStep(
                        id,
                        to: result,
                        context: context,
                        dictationContext: dictationContext,
                        outputFormat: outputFormat,
                        normalizeNumbers: normalizeNumbers,
                        deferUsageCountSave: deferUsageCountSaves,
                        languageAfterLLM: languageAfterLLM,
                        correctionUsage: &correctionUsage
                    )
                default:
                    result = try await plugins[step.id].process(text: result, context: context)
                }
                let changed = result != before
                logger.info("Post-processing step '\(name)' finished in \(ContinuousClock.now - stepStart), changed: \(changed)")
                if changed, !appliedSteps.contains(name) {
                    appliedSteps.append(name)
                }
            } catch {
                logger.error("Post-processing step '\(name)' failed after \(ContinuousClock.now - stepStart): \(error.localizedDescription)")
                if step.id == -1 {
                    if Task.isCancelled || isPostProcessingCancellation(error) {
                        throw CancellationError()
                    }

                    if let llmFailureFallbackText {
                        logger.warning("Using raw transcription fallback after post-processing step '\(name)' failed")
                        return PostProcessingResult(
                            text: llmFailureFallbackText,
                            appliedSteps: [],
                            fallback: PostProcessingFallback(
                                failedStep: name,
                                reason: error.localizedDescription
                            )
                        )
                    }

                    throw error
                }
            }
        }

        // Final time-notation pass: a post-processor plugin with a priority above
        // the built-in steps can still introduce a `20.45 Uhr` after the late
        // Time Notation step ran.
        let finalText = TranscriptionNormalizationService.normalizeTimeNotation(
            result,
            languages: normalizationLanguages(context: context, dictationContext: dictationContext)
        )
        if finalText != result {
            result = finalText
            if !appliedSteps.contains("Time Notation") {
                appliedSteps.append("Time Notation")
            }
        }

        dictionaryService.recordUsage(
            ofCorrectionIDs: correctionUsage.uncountedProvisionalIDs,
            deferUsageCountSave: deferUsageCountSaves
        )
        return PostProcessingResult(text: result, appliedSteps: appliedSteps, fallback: nil)
    }

    /// In a browser only the URL tells a web chat from webmail. While the URL lookup is still
    /// running, Greeting Lines and Paragraphs wait for it, but only when the step would change
    /// the text.
    private func lineLayoutContext(
        step: Int,
        for text: String,
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?,
        outputFormat: String?,
        pendingBrowserURL: (() async -> String?)?
    ) async -> PostProcessingContext {
        guard context.url == nil,
              let pendingBrowserURL,
              GreetingLineBreaker.needsBrowserURL(bundleIdentifier: context.bundleIdentifier),
              layingOutLines(
                  step: step,
                  in: text,
                  context: context,
                  dictationContext: dictationContext,
                  outputFormat: outputFormat
              ) != text,
              let url = await pendingBrowserURL() else {
            return context
        }
        return PostProcessingContext(
            appName: context.appName,
            bundleIdentifier: context.bundleIdentifier,
            url: url,
            language: context.language,
            ruleName: context.ruleName,
            selectedText: context.selectedText
        )
    }

    /// The dictation's language for Greeting Lines and the dictionary corrections.
    private func dictationLanguage(
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?
    ) -> String? {
        dictationContext?.detectedLanguage ?? dictationContext?.configuredLanguage ?? context.language
    }

    /// Greeting Lines (-11) or Paragraphs (-12) on `text`. With HTML output the formatter ran
    /// before this step, so the text of its `<p>` paragraphs is laid out and formatted again.
    /// Other HTML, such as a list, stays as it is.
    private func layingOutLines(
        step: Int,
        in text: String,
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?,
        outputFormat: String?
    ) -> String {
        let language = dictationLanguage(context: context, dictationContext: dictationContext)
        let breakLines = { (text: String) in
            step == -12
                ? ParagraphBreaker.rewrite(text)
                : self.dictionaryService.breakGreetingLines(in: text, language: language)
        }
        if let appFormatterService,
           UserDefaults.standard.bool(forKey: UserDefaultsKeys.appFormattingEnabled),
           WorkflowOutputFormatResolver.normalized(
               WorkflowOutputFormatResolver.resolvedFormat(
                   storedFormat: outputFormat,
                   bundleIdentifier: context.bundleIdentifier,
                   url: context.url
               )
           ) == "html" {
            if let html = appFormatterService.rewritingHTMLParagraphs(text, breakLines) { return html }
            // A greeting only matches text, but sentences are also found between tags.
            if step == -12 { return text }
        }
        return breakLines(text)
    }

    /// Whether an installed post-processor plugin can run before the LLM step. Its
    /// output for a partial transcript can't be reproduced ahead of the final pass.
    var hasPluginStepsBeforeLLMStep: Bool {
        PluginManager.shared.postProcessors.contains { $0.priority <= Self.llmStepPriority }
    }

    /// Applies the built-in steps that `process` runs before the LLM step, so text
    /// confirmed during recording can be prepared exactly like the final LLM input.
    /// Plugin post-processors are not applied; see `hasPluginStepsBeforeLLMStep`.
    func textBeforeLLMStep(
        _ text: String,
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?,
        outputFormat: String?,
        normalizeNumbers: Bool?
    ) -> String {
        // Ordered as for an LLM run so the pre-LLM correction pass is included; the LLM
        // step itself is excluded by the priority filter.
        let steps = orderedSteps(includesLLMStep: true, outputFormat: outputFormat, plugins: [])
        var result = text
        // Preparation never commits usage; the final `process` run counts the corrections.
        var correctionUsage = CorrectionUsageLedger()
        for step in steps where step.priority < Self.llmStepPriority {
            result = applyBuiltInStep(
                step.id,
                to: result,
                context: context,
                dictationContext: dictationContext,
                outputFormat: outputFormat,
                normalizeNumbers: normalizeNumbers,
                correctionUsage: &correctionUsage
            )
        }
        return result
    }

    private static let llmStepPriority = 300

    /// Builds the priority-ordered step list: (priority, id).
    /// IDs: -1 = LLM, -2 = snippets, -3 = dictionary, -4 = app formatter, -5 = punctuation, -6 = normalization, -7 = time notation (late),
    /// -8 = dictionary (pre-LLM pass), -9 = email addresses from the dictionary,
    /// -10 = comma between a greeting and a name, -11 = greeting and sign-off on their own lines,
    /// -12 = paragraphs in a long text,
    /// 0+ = plugin index
    private func orderedSteps(
        includesLLMStep: Bool,
        outputFormat: String?,
        plugins: [PostProcessorPlugin],
        breaksParagraphs: Bool = false
    ) -> [(priority: Int, id: Int)] {
        var steps: [(priority: Int, id: Int)] = []

        steps.append((100, -6))

        // Dictated addresses from the dictionary go into written form before spoken
        // punctuation turns a German `Punkt` into a sentence period and before the LLM
        // or the app formatter sees the text.
        steps.append((120, -9))

        // The comma between a greeting and a name goes before app formatting wraps lines
        // in markup and before spoken punctuation, so a comma dictated as a word stays. The
        // LLM step only sees the result and writes its own greeting.
        if GreetingCommaRewriter.isEnabled() {
            steps.append((140, -10))
        }

        // App formatter at priority 150 (before LLM at 300)
        let formattingEnabled = UserDefaults.standard.bool(forKey: UserDefaultsKeys.appFormattingEnabled)
        if formattingEnabled, outputFormat != nil, appFormatterService != nil {
            steps.append((150, -4))
        }

        steps.append((200, -5))

        // Greeting and sign-off lines come after spoken punctuation, which joins every line into
        // one when it applies and writes a dictated "comma" first. The LLM sees the result. With
        // HTML output the formatter has already made paragraphs; the step lays out their text.
        if GreetingLineBreaker.isEnabled() {
            steps.append((210, -11))
        }

        // After Greeting Lines, so a greeting does not count as part of the first paragraph. A
        // workflow's model lays out the text itself and would work against breaks set here.
        if breaksParagraphs, !includesLLMStep {
            steps.append((220, -12))
        }

        if includesLLMStep {
            // Apply dictionary corrections before the LLM sees the text as well as after it.
            // The LLM otherwise rewrites the raw misrecognition (re-punctuates it, swaps a
            // hyphen, drops a word) and the exact-match correction at 600 no longer fires.
            steps.append((250, -8))
            steps.append((Self.llmStepPriority, -1))
        }
        for (index, plugin) in plugins.enumerated() {
            steps.append((plugin.priority, index))
        }
        steps.append((500, -2))
        steps.append((600, -3))
        // Time rewrite runs once more at the very end: the LLM step, plugins,
        // snippets and corrections can all introduce a `20.45 Uhr` that the
        // early normalization step never saw.
        steps.append((700, -7))
        steps.sort { $0.priority < $1.priority }
        return steps
    }

    private func normalizationLanguages(
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?
    ) -> [String] {
        TranscriptionNormalizationService.normalizationLanguages(
            task: .transcribe,
            detectedLanguage: dictationContext?.detectedLanguage ?? context.language,
            configuredLanguage: dictationContext?.configuredLanguage ?? context.language,
            configuredLanguageCandidates: dictationContext?.configuredLanguageCandidates ?? []
        )
    }

    private func applyBuiltInStep(
        _ id: Int,
        to text: String,
        context: PostProcessingContext,
        dictationContext: DictationRuntimeContext?,
        outputFormat: String?,
        normalizeNumbers: Bool?,
        deferUsageCountSave: Bool = false,
        languageAfterLLM: String? = nil,
        correctionUsage: inout CorrectionUsageLedger
    ) -> String {
        switch id {
        case -6:
            return TranscriptionNormalizationService.normalizeText(
                text,
                languages: normalizationLanguages(context: context, dictationContext: dictationContext),
                normalizeNumbers: normalizeNumbers
            )
        case -7:
            return TranscriptionNormalizationService.normalizeTimeNotation(
                text,
                languages: normalizationLanguages(context: context, dictationContext: dictationContext)
            )
        case -4:
            return appFormatterService!.format(
                text: text,
                bundleId: context.bundleIdentifier,
                url: context.url,
                outputFormat: outputFormat
            )
        case -5:
            let text = speechPunctuationService.removeSpacesBeforeFullWidthPunctuation(in: text)
            guard let resolvedStrategy = punctuationStrategyResolver.resolve(
                engineId: dictationContext?.engineId,
                modelId: dictationContext?.modelId,
                configuredLanguage: dictationContext?.configuredLanguage,
                detectedLanguage: dictationContext?.detectedLanguage ?? context.language
            ) else {
                return text
            }
            switch resolvedStrategy.strategy {
            case .nativeOnly:
                return text
            case .automatic:
                return speechPunctuationService.normalize(
                    text: text,
                    language: resolvedStrategy.languageCode,
                    mode: .selectiveFallback
                )
            case .fallbackOnly:
                return speechPunctuationService.normalize(
                    text: text,
                    language: resolvedStrategy.languageCode,
                    mode: .fullFallback
                )
            }
        case -9:
            return dictionaryService.rewriteSpokenEmailAddresses(in: text)
        case -10:
            return dictionaryService.removeGreetingCommas(in: text)
        case -11, -12:
            guard GreetingLineBreaker.applies(
                bundleIdentifier: context.bundleIdentifier,
                url: context.url,
                terminalBundleIdentifiers: terminalBundleIdentifiersProvider()
            ) else {
                return text
            }
            return layingOutLines(
                step: id,
                in: text,
                context: context,
                dictationContext: dictationContext,
                outputFormat: outputFormat
            )
        case -2:
            return snippetService.applySnippets(to: text, deferUsageCountSave: deferUsageCountSave)
        case -8:
            // Regex replacements can match their own output (including zero-width matches).
            // Apply them only in the final correction pass, also for segmented workflows.
            return dictionaryService.previewCorrections(
                to: text,
                appliedCorrectionIDs: &correctionUsage.provisionalIDs,
                includeRegex: false,
                language: dictationLanguage(context: context, dictationContext: dictationContext)
            )
        case -3:
            return dictionaryService.applyCorrections(
                to: text,
                deferUsageCountSave: deferUsageCountSave,
                countedCorrectionIDs: &correctionUsage.countedIDs,
                language: languageAfterLLM ?? dictationLanguage(context: context, dictationContext: dictationContext)
            )
        default:
            return text
        }
    }
}

/// Correction usage for one post-processing run. The post-LLM pass counts immediately
/// (`countedIDs`); the pre-LLM pass only records what it applied (`provisionalIDs`), which is
/// counted once the run completes, minus anything the post-LLM pass already counted.
struct CorrectionUsageLedger {
    var countedIDs = Set<UUID>()
    var provisionalIDs = Set<UUID>()

    var uncountedProvisionalIDs: Set<UUID> {
        provisionalIDs.subtracting(countedIDs)
    }
}
