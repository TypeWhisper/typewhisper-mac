import Foundation
import SwiftData
import Combine
import os.log

private let workflowLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper",
    category: "WorkflowService"
)

enum WorkflowMatchKind: String, Sendable {
    case appAndWebsite
    case website
    case app
    case globalFallback
    case manualOverride

    var label: String {
        switch self {
        case .appAndWebsite:
            localizedAppText("App + Website", de: "App + Website")
        case .website:
            localizedAppText("Website", de: "Website")
        case .app:
            localizedAppText("App", de: "App")
        case .globalFallback:
            localizedAppText("Always", de: "Immer")
        case .manualOverride:
            localizedAppText("Manually triggered", de: "Manuell ausgelöst")
        }
    }
}

struct WorkflowMatchResult {
    let workflow: Workflow
    let kind: WorkflowMatchKind
    let matchedDomain: String?
    let competingWorkflowCount: Int
    let wonBySortOrder: Bool
}

@MainActor
final class WorkflowService: ObservableObject {
    static let defaultShortTranscriptionMinimumWords = 0
    /// Up to 50 words: a short sentence in a language other than English can take more than 10 (#1784).
    static let shortTranscriptionMinimumWordsRange = 0...50

    @Published private(set) var workflows: [Workflow] = []
    @Published var shortTranscriptionMinimumWords: Int {
        didSet {
            let clamped = Self.clampedShortTranscriptionMinimumWords(shortTranscriptionMinimumWords)
            guard clamped == shortTranscriptionMinimumWords else {
                shortTranscriptionMinimumWords = clamped
                return
            }
            userDefaults.set(clamped, forKey: UserDefaultsKeys.workflowShortTranscriptionMinimumWords)
        }
    }

    /// Called when the workflows include an enabled workflow that reads the screen,
    /// at startup and after every change. Only the app sets it, so tests never
    /// show the macOS Screen Recording prompt.
    var onScreenContextWorkflowsAvailable: (() -> Void)? {
        didSet { notifyScreenContextWorkflowsIfNeeded() }
    }

    private let modelContainer: ModelContainer
    private let modelContext: ModelContext
    private let userDefaults: UserDefaults

    init(
        appSupportDirectory: URL = AppConstants.appSupportDirectory,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        self.shortTranscriptionMinimumWords = Self.clampedShortTranscriptionMinimumWords(
            userDefaults.object(forKey: UserDefaultsKeys.workflowShortTranscriptionMinimumWords) as? Int
                ?? Self.defaultShortTranscriptionMinimumWords
        )


        do {
            let (container, context) = try SwiftDataStoreFactory.create(
                for: [Workflow.self],
                storeName: "workflows",
                in: appSupportDirectory
            )
            modelContainer = container
            modelContext = context
        } catch {
            fatalError("Failed to initialize workflows store: \(error)")
        }

        fetchWorkflows()
        migrateLegacyTranslationSetting()
    }

    /// Replaces the retired "Enable translation" setting with an equivalent workflow.
    /// The setting translated every dictation with Apple Translate unless a workflow
    /// matched. An Always Translation workflow sorted after all others does the same:
    /// app, website, and earlier Always workflows still win. Runs at launch and after
    /// a backup import, and clears the setting so it runs only once.
    func migrateLegacyTranslationSetting() {
        let migratedWorkflow = userDefaults.string(forKey: UserDefaultsKeys.migratedTranslationWorkflowId)
            .flatMap(UUID.init(uuidString:))
            .flatMap(workflow(id:))
        guard userDefaults.bool(forKey: UserDefaultsKeys.translationEnabled) else {
            // An older backup that has the setting off turns the migrated workflow off. An
            // absent key is the normal state after the migration and changes nothing.
            if userDefaults.object(forKey: UserDefaultsKeys.translationEnabled) != nil,
               let migratedWorkflow {
                // Saving again also retries a disable whose earlier save failed.
                migratedWorkflow.isEnabled = false
                updateWorkflow(migratedWorkflow)
                guard !modelContext.hasChanges else { return }
            }
            userDefaults.removeObject(forKey: UserDefaultsKeys.translationEnabled)
            userDefaults.removeObject(forKey: UserDefaultsKeys.translationTargetLanguage)
            return
        }

        let storedTarget = userDefaults.string(forKey: UserDefaultsKeys.translationTargetLanguage)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The setting defaulted to English when no target was stored.
        let targetLanguage = storedTarget?.isEmpty == false ? storedTarget ?? "en" : "en"
        // Importing an older backup again restores the setting. Update the workflow an
        // earlier migration created instead of adding another one. Workflows the user
        // created stay untouched, even when they look the same.
        if let migrated = migratedWorkflow {
            var behavior = migrated.behavior
            behavior.settings[WorkflowBehavior.targetLanguageSettingKey] = targetLanguage
            migrated.behavior = behavior
            migrated.isEnabled = true
            updateWorkflow(migrated)
        } else if let added = addWorkflow(
            name: WorkflowTemplate.translation.definition.name,
            template: .translation,
            trigger: .global(),
            behavior: WorkflowBehavior(settings: [
                WorkflowBehavior.translationProcessorSettingKey: WorkflowTranslationProcessor.appleTranslate.rawValue,
                WorkflowBehavior.targetLanguageSettingKey: targetLanguage,
            ])
        ) {
            userDefaults.set(added.id.uuidString, forKey: UserDefaultsKeys.migratedTranslationWorkflowId)
        }
        // Keep the setting when the workflow could not be saved, so the next launch retries.
        guard !modelContext.hasChanges else { return }
        userDefaults.removeObject(forKey: UserDefaultsKeys.translationEnabled)
        userDefaults.removeObject(forKey: UserDefaultsKeys.translationTargetLanguage)
    }

    static func clampedShortTranscriptionMinimumWords(_ value: Int) -> Int {
        min(max(value, shortTranscriptionMinimumWordsRange.lowerBound), shortTranscriptionMinimumWordsRange.upperBound)
    }

    func shouldSkipAIProcessingForShortDictation(text: String, workflow: Workflow? = nil) -> Bool {
        // Apple Translate is on-device translation, not an AI enhancement step, so short
        // dictations are still translated, as the retired translation setting did.
        guard workflow?.usesAppleTranslate != true,
              shortTranscriptionMinimumWords > 0,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        // Punctuation-only text counts as zero words and stays short.
        return WordCount.count(in: text) < shortTranscriptionMinimumWords
    }

    @discardableResult
    func addWorkflow(
        name: String,
        template: WorkflowTemplate,
        trigger: WorkflowTrigger,
        behavior: WorkflowBehavior = WorkflowBehavior(),
        output: WorkflowOutput = WorkflowOutput(),
        isEnabled: Bool = true,
        sortOrder: Int? = nil
    ) -> Workflow? {
        let workflow = Workflow(
            name: name,
            isEnabled: isEnabled,
            sortOrder: sortOrder ?? nextSortOrder(),
            template: template,
            trigger: trigger,
            behavior: behavior,
            output: output
        )

        modelContext.insert(workflow)
        save()
        fetchWorkflows()
        return workflow
    }

    func nextSortOrder() -> Int {
        (workflows.map(\.sortOrder).max() ?? -1) + 1
    }

    var availableRuleNames: [String] {
        var names: [String] = []
        for workflow in workflows where !names.contains(workflow.name) {
            names.append(workflow.name)
        }
        return names
    }

    func updateWorkflow(_ workflow: Workflow) {
        workflow.updatedAt = Date()
        save()
        fetchWorkflows()
    }

    func deleteWorkflow(_ workflow: Workflow) {
        modelContext.delete(workflow)
        save()
        fetchWorkflows()
    }

    func toggleWorkflow(_ workflow: Workflow) {
        workflow.isEnabled.toggle()
        workflow.updatedAt = Date()
        save()
        fetchWorkflows()
    }

    func reorderWorkflows(_ orderedWorkflows: [Workflow]) {
        for (index, workflow) in orderedWorkflows.enumerated() {
            workflow.sortOrder = index
            workflow.updatedAt = Date()
        }

        save()
        fetchWorkflows()
    }

    @discardableResult
    func moveWorkflow(draggedWorkflowId: UUID, droppedOn targetWorkflowId: UUID) -> Bool {
        guard draggedWorkflowId != targetWorkflowId,
              let fromIndex = workflows.firstIndex(where: { $0.id == draggedWorkflowId }),
              let toIndex = workflows.firstIndex(where: { $0.id == targetWorkflowId }) else {
            return false
        }

        var reordered = workflows
        let movedWorkflow = reordered.remove(at: fromIndex)
        // The original target index inserts before the target when moving up and
        // after the shifted target when moving down.
        let insertionIndex = toIndex
        guard insertionIndex >= reordered.startIndex, insertionIndex <= reordered.endIndex else {
            return false
        }

        reordered.insert(movedWorkflow, at: insertionIndex)
        reorderWorkflows(reordered)
        return true
    }

    func workflow(id: UUID) -> Workflow? {
        workflows.first(where: { $0.id == id })
    }

    func forcedWorkflowMatch(for workflow: Workflow) -> WorkflowMatchResult {
        WorkflowMatchResult(
            workflow: workflow,
            kind: .manualOverride,
            matchedDomain: nil,
            competingWorkflowCount: 0,
            wonBySortOrder: false
        )
    }

    func matchWorkflow(bundleIdentifier: String?, url: String? = nil) -> WorkflowMatchResult? {
        let bundleId = bundleIdentifier ?? ""
        let domain = extractDomain(from: url)
        let enabled = workflows.filter(\.isEnabled)

        if !bundleId.isEmpty, let domain {
            let matches = enabled.filter { workflow in
                guard let trigger = workflow.trigger,
                      !trigger.appBundleIdentifiers.isEmpty,
                      !trigger.websitePatterns.isEmpty,
                      trigger.appBundleIdentifiers.contains(bundleId) else {
                    return false
                }
                return trigger.websitePatterns.contains { pattern in
                    !pattern.isEmpty && domainMatches(domain, pattern: pattern)
                }
            }
            if let result = bestMatch(from: matches, kind: .appAndWebsite, matchedDomain: domain) {
                return result
            }
        }

        if let domain {
            let matches = enabled.filter { workflow in
                guard let trigger = workflow.trigger,
                      trigger.appBundleIdentifiers.isEmpty,
                      !trigger.websitePatterns.isEmpty else {
                    return false
                }
                return trigger.websitePatterns.contains { pattern in
                    !pattern.isEmpty && domainMatches(domain, pattern: pattern)
                }
            }
            if let result = bestMatch(from: matches, kind: .website, matchedDomain: domain) {
                return result
            }
        }

        if !bundleId.isEmpty {
            let matches = enabled.filter { workflow in
                guard let trigger = workflow.trigger,
                      trigger.websitePatterns.isEmpty else {
                    return false
                }
                return trigger.appBundleIdentifiers.contains(bundleId)
            }
            if let result = bestMatch(from: matches, kind: .app, matchedDomain: nil) {
                return result
            }
        }

        // Exclusions only remove an Always workflow from the fallback; the specific
        // matches above win before they are checked.
        let globalMatches = enabled.filter { workflow in
            guard let trigger = workflow.trigger, trigger.kind == .global else { return false }
            return !excludes(trigger, bundleIdentifier: bundleId, domain: domain)
        }
        if let result = bestMatch(from: globalMatches, kind: .globalFallback, matchedDomain: nil) {
            return result
        }

        return nil
    }

    /// Whether the active app or website is excluded from an Always trigger. Websites use
    /// the same domain rules as website triggers, so a domain also excludes its subdomains.
    private func excludes(_ trigger: WorkflowTrigger, bundleIdentifier: String, domain: String?) -> Bool {
        if !bundleIdentifier.isEmpty, trigger.excludedAppBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }
        guard let domain else { return false }
        return trigger.excludedWebsitePatterns.contains { pattern in
            !pattern.isEmpty && domainMatches(domain, pattern: pattern)
        }
    }

    private func fetchWorkflows() {
        let descriptor = FetchDescriptor<Workflow>(
            sortBy: [SortDescriptor(\.sortOrder, order: .forward), SortDescriptor(\.name)]
        )

        do {
            workflows = try modelContext.fetch(descriptor)
        } catch {
            workflows = []
        }
        notifyScreenContextWorkflowsIfNeeded()
    }

    private func notifyScreenContextWorkflowsIfNeeded() {
        guard let onScreenContextWorkflowsAvailable,
              workflows.contains(where: { $0.isEnabled && $0.usesScreenContext }) else { return }
        onScreenContextWorkflowsAvailable()
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
            workflowLogger.error("Save failed: \(error.localizedDescription)")
        }
    }

    private func extractDomain(from urlString: String?) -> String? {
        guard let urlString,
              !urlString.isEmpty,
              let url = URL(string: urlString),
              let host = url.host() else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func domainMatches(_ domain: String, pattern: String) -> Bool {
        let normalizedDomain = domain.lowercased()
        let normalizedPattern = pattern.lowercased()
        return normalizedDomain == normalizedPattern || normalizedDomain.hasSuffix("." + normalizedPattern)
    }

    private func bestMatch(
        from matches: [Workflow],
        kind: WorkflowMatchKind,
        matchedDomain: String?
    ) -> WorkflowMatchResult? {
        let sorted = matches.sorted {
            if $0.sortOrder != $1.sortOrder {
                return $0.sortOrder < $1.sortOrder
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        guard let best = sorted.first else { return nil }
        let secondSortOrder = sorted.dropFirst().first?.sortOrder

        return WorkflowMatchResult(
            workflow: best,
            kind: kind,
            matchedDomain: matchedDomain,
            competingWorkflowCount: max(sorted.count - 1, 0),
            wonBySortOrder: secondSortOrder.map { best.sortOrder < $0 } ?? false
        )
    }
}
