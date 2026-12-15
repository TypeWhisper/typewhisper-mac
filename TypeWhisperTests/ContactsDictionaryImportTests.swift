import XCTest
@testable import TypeWhisper

private final class FakeContactNameReader: ContactNameReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _access: ContactsAccess
    private var _names: [String] = []
    private var _grantsAccess = true
    private(set) var accessRequests = 0
    private(set) var reads: [Bool] = []

    init(access: ContactsAccess) {
        _access = access
    }

    var names: [String] {
        get { lock.withLock { _names } }
        set { lock.withLock { _names = newValue } }
    }

    var grantsAccess: Bool {
        get { lock.withLock { _grantsAccess } }
        set { lock.withLock { _grantsAccess = newValue } }
    }

    func access() -> ContactsAccess {
        lock.withLock { _access }
    }

    func requestAccess() async throws -> Bool {
        lock.withLock {
            accessRequests += 1
            _access = _grantsAccess ? .granted : .denied
            return _grantsAccess
        }
    }

    func readNames(includeCompanies: Bool) throws -> [String] {
        lock.withLock {
            reads.append(includeCompanies)
            return _names
        }
    }
}

@MainActor
final class ContactsDictionaryImportTests: XCTestCase {
    private var appSupportDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        suiteName = "ContactsDictionaryImportTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        TestSupport.remove(appSupportDirectory)
    }

    func testNamesAreTrimmedJoinedAndDeduplicatedLikeTheSync() {
        let names = ContactsDictionaryImportService.normalizedNames(from: [
            "  Anna \n Lena ", "José", "jose", "JOSÉ", "van der Berg", "",
            "A", "Ö", "1234", "+49 30 123", String(repeating: "x", count: 101),
            String(repeating: "y", count: 100),
        ])

        XCTAssertEqual(names, ["Anna Lena", "José", "van der Berg", String(repeating: "y", count: 100)])
    }

    func testImportAsksOnceAddsOnlyNewNamesAndLeavesExistingTermsAlone() async throws {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        XCTAssertTrue(dictionary.addEntry(type: .term, original: "anna", caseSensitive: true, ctcMinSimilarity: 0.8))
        let reader = FakeContactNameReader(access: .notDetermined)
        reader.names = ["Anna", "Berg", "Berg", "Cara"]
        let service = ContactsDictionaryImportService(dictionaryService: dictionary, reader: reader, defaults: defaults)
        service.includesCompanies = false

        await service.importNames()

        XCTAssertEqual(reader.accessRequests, 1)
        XCTAssertEqual(reader.reads, [false])
        XCTAssertEqual(service.lastResult, ContactsDictionaryImportResult(added: 2, removed: 0, alreadyInDictionary: 1))
        let anna = try XCTUnwrap(dictionary.entries.first { $0.original == "anna" })
        XCTAssertEqual(anna.source, .manual)
        XCTAssertTrue(anna.caseSensitive)
        XCTAssertEqual(anna.ctcMinSimilarity, 0.8)
        let berg = try XCTUnwrap(dictionary.entries.first { $0.original == "Berg" })
        XCTAssertEqual(berg.source, .contacts)
        XCTAssertEqual(berg.type, .term)
        XCTAssertTrue(berg.isEnabled)
        XCTAssertNil(berg.ctcMinSimilarity)
        XCTAssertEqual(dictionary.entries.count, 3)
    }

    func testDeniedAccessReadsNothing() async {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        let reader = FakeContactNameReader(access: .notDetermined)
        reader.grantsAccess = false
        reader.names = ["Anna"]
        let service = ContactsDictionaryImportService(dictionaryService: dictionary, reader: reader, defaults: defaults)

        await service.importNames()

        XCTAssertEqual(service.access, .denied)
        XCTAssertEqual(reader.reads, [])
        XCTAssertTrue(dictionary.entries.isEmpty)
    }

    func testLaunchUpdateFollowsContactsButKeepsDeletedAndEditedNames() async throws {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        let reader = FakeContactNameReader(access: .granted)
        reader.names = ["Anna", "Berg", "Cara", "Eve"]
        let service = ContactsDictionaryImportService(dictionaryService: dictionary, reader: reader, defaults: defaults)
        await service.importNames()
        XCTAssertEqual(Set(dictionary.entries.map(\.original)), ["Anna", "Berg", "Cara", "Eve"])

        // The user deletes Berg and edits Cara. Cara and Eve leave the contacts, Dora joins.
        dictionary.deleteEntry(try XCTUnwrap(dictionary.entries.first { $0.original == "Berg" }))
        let cara = try XCTUnwrap(dictionary.entries.first { $0.original == "Cara" })
        XCTAssertTrue(dictionary.updateEntry(cara, original: "Cara", replacement: nil, caseSensitive: true))
        XCTAssertEqual(cara.source, .manual)
        reader.names = ["Anna", "Berg", "Dora"]

        // Off by default, so a launch changes nothing.
        await service.updateAtLaunch()
        XCTAssertEqual(reader.reads.count, 1)

        service.updatesAtLaunch = true
        await service.updateAtLaunch()

        XCTAssertEqual(Set(dictionary.entries.map(\.original)), ["Anna", "Cara", "Dora"])
        XCTAssertEqual(service.lastResult, ContactsDictionaryImportResult(added: 1, removed: 1, alreadyInDictionary: 1))
        XCTAssertEqual(reader.accessRequests, 0)

        // An explicit import brings back the name the user deleted.
        await service.importNames()
        XCTAssertEqual(Set(dictionary.entries.map(\.original)), ["Anna", "Berg", "Cara", "Dora"])

        // Removing keeps the edited name and stops the launch update.
        XCTAssertEqual(service.removeImportedNames(), 3)
        XCTAssertEqual(dictionary.entries.map(\.original), ["Cara"])
        XCTAssertFalse(service.updatesAtLaunch)
        XCTAssertFalse(ContactsDictionaryImportService.isUpdateAtLaunchEnabled(defaults: defaults))
    }

    func testLaunchUpdateNeverAsksAndAnEmptyReadRemovesNothing() async {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        let reader = FakeContactNameReader(access: .notDetermined)
        let service = ContactsDictionaryImportService(dictionaryService: dictionary, reader: reader, defaults: defaults)
        service.updatesAtLaunch = true

        await service.updateAtLaunch()
        XCTAssertEqual(reader.accessRequests, 0)
        XCTAssertEqual(reader.reads, [])

        reader.names = ["Anna"]
        await service.importNames()
        reader.names = []
        await service.updateAtLaunch()

        XCTAssertEqual(dictionary.entries.map(\.original), ["Anna"])
        reader.names = ["Bert"]
        await service.updateAtLaunch()
        XCTAssertEqual(dictionary.entries.map(\.original), ["Bert"])
    }

    func testContactsSourceSyncsAndUnknownSourcesStayManual() throws {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        try dictionary.applyContactNames(adding: ["Anna"], removing: [])
        let synced = try XCTUnwrap(dictionary.userDataSyncEntries().first)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(synced), encoding: .utf8))
        XCTAssertTrue(json.contains(#""source":"contacts""#), json)

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func decoded(source: String) throws -> UserDataSyncDictionaryEntry {
            let entry = UserDataSyncDictionaryEntry(
                entryType: .term, original: "Bert", replacement: nil,
                caseSensitive: false, isEnabled: true, createdAt: date, updatedAt: date
            )
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            object["source"] = source
            return try JSONDecoder().decode(
                UserDataSyncDictionaryEntry.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }
        XCTAssertNil(try decoded(source: "someFutureSource").source)

        try dictionary.applyUserDataSyncMutations([.upsertDictionary(decoded(source: "contacts"))])
        XCTAssertEqual(dictionary.entries.first { $0.original == "Bert" }?.source, .contacts)
    }

    func testNamesFromContactsComeAfterOwnTermsWhenBudgetsClip() throws {
        let dictionary = DictionaryService(appSupportDirectory: appSupportDirectory)
        XCTAssertTrue(dictionary.addEntry(type: .term, original: "Zeppelin"))
        XCTAssertTrue(dictionary.addEntry(type: .correction, original: "kubernetis", replacement: "Kubernetes"))
        try dictionary.applyContactNames(adding: ["Aaron", "Abby"], removing: [])

        XCTAssertEqual(dictionary.enabledTerms(), ["Zeppelin", "Aaron", "Abby"])
        XCTAssertEqual(dictionary.vocabularyForPrompt(limit: 2), ["Kubernetes", "Zeppelin"])
        XCTAssertEqual(dictionary.vocabularyForPrompt(limit: 3), ["Aaron", "Kubernetes", "Zeppelin"])
    }

    func testBothEditionsDeclareContactsUsageAndEntitlement() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in ["TypeWhisper/Resources/Info.plist", "AppStore/Resources/Info.plist"] {
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: root.appendingPathComponent(path)), format: nil
            ) as? [String: Any])
            XCTAssertFalse((plist["NSContactsUsageDescription"] as? String ?? "").isEmpty, path)
        }
        for path in [
            "TypeWhisper/Resources/TypeWhisper.entitlements",
            "AppStore/Resources/TypeWhisperAppStore.entitlements",
            "AppStore/Resources/TypeWhisperAppStore-Local.entitlements",
        ] {
            let entitlements = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: root.appendingPathComponent(path)), format: nil
            ) as? [String: Any])
            XCTAssertEqual(entitlements["com.apple.security.personal-information.addressbook"] as? Bool, true, path)
        }
    }
}
