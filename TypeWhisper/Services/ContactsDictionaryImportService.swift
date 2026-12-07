import AppKit
@preconcurrency import Contacts
import CryptoKit
import Foundation
import os

/// Whether TypeWhisper may read the user's contacts.
enum ContactsAccess: Equatable, Sendable {
    case notDetermined
    case granted
    case denied
    /// Blocked by a device management profile or parental controls.
    case restricted
}

/// Reads name fields from the user's contacts. Nothing else is ever requested.
protocol ContactNameReading: Sendable {
    func access() -> ContactsAccess
    /// Shows the system prompt while access is undetermined.
    func requestAccess() async throws -> Bool
    /// The raw values of the name fields of every contact, unfiltered.
    func readNames(includeCompanies: Bool) throws -> [String]
}

struct SystemContactNameReader: ContactNameReading {
    func access() -> ContactsAccess {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined: .notDetermined
        case .authorized: .granted
        case .restricted: .restricted
        case .denied: .denied
        @unknown default: .denied
        }
    }

    func requestAccess() async throws -> Bool {
        try await CNContactStore().requestAccess(for: .contacts)
    }

    func readNames(includeCompanies: Bool) throws -> [String] {
        // Only these keys are fetched, so phone numbers, email addresses, notes and
        // every other field never leave the Contacts database.
        var keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey]
        if includeCompanies {
            keys.append(CNContactOrganizationNameKey)
        }
        let request = CNContactFetchRequest(keysToFetch: keys as [CNKeyDescriptor])
        request.unifyResults = true
        var names: [String] = []
        try CNContactStore().enumerateContacts(with: request) { contact, _ in
            names.append(contact.givenName)
            names.append(contact.familyName)
            names.append(contact.nickname)
            if includeCompanies {
                names.append(contact.organizationName)
            }
        }
        return names
    }
}

struct ContactsDictionaryImportResult: Equatable, Sendable {
    let added: Int
    let removed: Int
    let alreadyInDictionary: Int
}

/// What one import or update does to the dictionary.
struct ContactsDictionaryUpdatePlan: Equatable {
    struct Term: Equatable {
        let id: UUID
        let original: String
        let isFromContacts: Bool
    }

    var namesToAdd: [String] = []
    var entryIDsToRemove: Set<UUID> = []
    var alreadyInDictionary = 0
    var seenNameDigests: Set<String> = []
}

/// Adds the names from the user's contacts to the dictionary as terms.
///
/// Every field becomes its own term: first name, last name, nickname and, if chosen,
/// company name. Names that already are terms stay as they are. An update removes only
/// names that this Mac read from its contacts before and that are gone now; the digests
/// of those names are kept on this Mac only.
@MainActor
final class ContactsDictionaryImportService: ObservableObject {
    nonisolated static let maximumNameLength = 100

    @Published private(set) var access: ContactsAccess
    @Published private(set) var isImporting = false
    @Published private(set) var lastResult: ContactsDictionaryImportResult?
    @Published private(set) var errorMessage: String?
    @Published var includesCompanies: Bool {
        didSet { defaults.set(includesCompanies, forKey: UserDefaultsKeys.contactsDictionaryIncludeCompanies) }
    }
    @Published var updatesAtLaunch: Bool {
        didSet { defaults.set(updatesAtLaunch, forKey: UserDefaultsKeys.contactsDictionaryUpdateAtLaunch) }
    }

    private let dictionaryService: DictionaryService
    private let reader: any ContactNameReading
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "ContactsDictionaryImport")

    init(
        dictionaryService: DictionaryService,
        reader: any ContactNameReading = SystemContactNameReader(),
        defaults: UserDefaults = .standard
    ) {
        self.dictionaryService = dictionaryService
        self.reader = reader
        self.defaults = defaults
        access = reader.access()
        includesCompanies = defaults.object(forKey: UserDefaultsKeys.contactsDictionaryIncludeCompanies) as? Bool ?? true
        updatesAtLaunch = defaults.bool(forKey: UserDefaultsKeys.contactsDictionaryUpdateAtLaunch)
    }

    static func isUpdateAtLaunchEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: UserDefaultsKeys.contactsDictionaryUpdateAtLaunch)
    }

    func refreshAccess() {
        access = reader.access()
    }

    func clearResult() {
        lastResult = nil
        errorMessage = nil
    }

    /// The user's explicit import. Asks for access first while it is undetermined and
    /// adds every name that is not a term yet, including names removed earlier.
    func importNames() async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        clearResult()

        if reader.access() == .notDetermined {
            do {
                _ = try await reader.requestAccess()
            } catch {
                logger.error("Contacts access request failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        refreshAccess()
        guard access == .granted else { return }

        await update(addsSeenNames: true, priority: .userInitiated)
    }

    /// Runs at launch when the user turned it on. Never asks for access: without it,
    /// nothing happens. Adds only names that are new since the last import, so names
    /// the user deleted stay deleted.
    func updateAtLaunch() async {
        guard updatesAtLaunch, !isImporting else { return }
        refreshAccess()
        guard access == .granted else { return }
        isImporting = true
        defer { isImporting = false }
        await update(addsSeenNames: false, priority: .utility)
    }

    /// Deletes every term that still comes from Contacts. Edited names are manual
    /// terms by now and stay. Updates at launch stop, so the names do not return.
    @discardableResult
    func removeImportedNames() -> Int {
        let ids = Set(dictionaryService.entries.filter { $0.type == .term && $0.source == .contacts }.map(\.id))
        do {
            try dictionaryService.deleteEntries(ids: ids)
        } catch {
            errorMessage = String(localized: "The names could not be removed.")
            return 0
        }
        updatesAtLaunch = false
        lastResult = nil
        return ids.count
    }

    func openContactsPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") else { return }
        NSWorkspace.shared.open(url)
    }

    private func update(addsSeenNames: Bool, priority: TaskPriority) async {
        let reader = reader
        let includesCompanies = includesCompanies
        let names: [String]
        do {
            names = try await Task.detached(priority: priority) {
                Self.normalizedNames(from: try reader.readNames(includeCompanies: includesCompanies))
            }.value
        } catch {
            logger.error("Reading contacts failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = String(localized: "TypeWhisper could not read your contacts.")
            refreshAccess()
            return
        }

        let terms = dictionaryService.entries.filter { $0.type == .term }.map {
            ContactsDictionaryUpdatePlan.Term(id: $0.id, original: $0.original, isFromContacts: $0.source == .contacts)
        }
        let plan = Self.plan(
            names: names,
            terms: terms,
            seenNameDigests: seenNameDigests,
            addsSeenNames: addsSeenNames
        )
        do {
            let added = try dictionaryService.applyContactNames(adding: plan.namesToAdd, removing: plan.entryIDsToRemove)
            seenNameDigests = plan.seenNameDigests
            lastResult = ContactsDictionaryImportResult(
                added: added,
                removed: plan.entryIDsToRemove.count,
                alreadyInDictionary: plan.alreadyInDictionary
            )
            logger.info("Contacts update added \(added) and removed \(plan.entryIDsToRemove.count) names")
        } catch {
            logger.error("Saving names from contacts failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = String(localized: "The names could not be saved.")
        }
    }

    private var seenNameDigests: Set<String> {
        get { Set(defaults.stringArray(forKey: UserDefaultsKeys.contactsDictionarySeenNameDigests) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: UserDefaultsKeys.contactsDictionarySeenNameDigests) }
    }

    // MARK: - Pure logic

    /// Trims each field and joins runs of whitespace into one space. Skips fields shorter
    /// than two or longer than `maximumNameLength` characters and fields without a letter.
    /// Spellings that the sync treats as one term keep the first one read.
    nonisolated static func normalizedNames(from rawValues: [String]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for raw in rawValues {
            let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard name.count >= 2, name.count <= maximumNameLength,
                  name.unicodeScalars.contains(where: CharacterSet.letters.contains),
                  seen.insert(itemID(for: name)).inserted else { continue }
            names.append(name)
        }
        return names
    }

    nonisolated static func plan(
        names: [String],
        terms: [ContactsDictionaryUpdatePlan.Term],
        seenNameDigests: Set<String>,
        addsSeenNames: Bool
    ) -> ContactsDictionaryUpdatePlan {
        var plan = ContactsDictionaryUpdatePlan()
        let termIDs = Set(terms.map { itemID(for: $0.original) })
        var currentDigests = Set<String>()

        for name in names {
            let digest = digest(ofItemID: itemID(for: name))
            currentDigests.insert(digest)
            if termIDs.contains(itemID(for: name)) {
                plan.alreadyInDictionary += 1
            } else if addsSeenNames || !seenNameDigests.contains(digest) {
                plan.namesToAdd.append(name)
            }
        }

        // An empty read may be a contacts database that is not ready yet, so it removes
        // nothing and the names seen before stay remembered.
        guard !names.isEmpty else {
            plan.seenNameDigests = seenNameDigests
            return plan
        }
        for term in terms where term.isFromContacts {
            let digest = digest(ofItemID: itemID(for: term.original))
            if seenNameDigests.contains(digest), !currentDigests.contains(digest) {
                plan.entryIDsToRemove.insert(term.id)
            }
        }
        plan.seenNameDigests = currentDigests
        return plan
    }

    nonisolated static func itemID(for name: String) -> String {
        UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: name)
    }

    nonisolated private static func digest(ofItemID itemID: String) -> String {
        SHA256.hash(data: Data(itemID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
