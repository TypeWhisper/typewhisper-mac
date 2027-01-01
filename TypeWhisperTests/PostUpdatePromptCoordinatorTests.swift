import XCTest
@testable import TypeWhisper

@MainActor
final class PostUpdatePromptCoordinatorTests: XCTestCase {
    func testManagedLicenseSuppressesPurchasePromptsBeforeActivationCompletes() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("managed-key", forKey: UserDefaultsKeys.managedLicenseKey)
        defaults.set("1.6.0+1@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)
        let license = LicenseService(defaults: defaults)
        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.6.1+1@stable"
        )
        XCTAssertFalse(license.needsWelcomeSheet)
        XCTAssertFalse(license.shouldShowReminder)
        XCTAssertFalse(license.shouldShowWorkUsagePrompt(hasPremiumEntitlement: false))
        XCTAssertFalse(coordinator.shouldPresentPrompt)
        XCTAssertNil(coordinator.activeSheetRoute)
    }

    func testInitialWindowPolicyOpensSetupWhenRequired() {
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: true,
                postUpdatePromptPending: false
            ),
            .setup
        )
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: true,
                postUpdatePromptPending: true
            ),
            .setup
        )
    }

    func testInitialWindowPolicyKeepsCompletedSetupWindowlessWithPendingPrompt() {
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: false,
                postUpdatePromptPending: true
            ),
            .none
        )
    }

    func testInitialWindowPolicyKeepsCompletedSetupWindowlessWithoutPrompt() {
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: false,
                postUpdatePromptPending: false
            ),
            .none
        )
    }

    func testInitialWindowPolicyOpensSettingsForIOSCompanionPromo() {
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: false,
                postUpdatePromptPending: false,
                iOSCompanionPromptPending: true
            ),
            .settings
        )
    }

    func testInitialWindowPolicyKeepsSetupAheadOfIOSCompanionPromo() {
        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: true,
                postUpdatePromptPending: false,
                iOSCompanionPromptPending: true
            ),
            .setup
        )
    }

    func testIOSCompanionPromoIsAcknowledgedOncePerCampaign() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = IOSCompanionPromoCoordinator(
            defaults: defaults,
            campaignIdentifier: "ios-launch"
        )

        XCTAssertTrue(coordinator.shouldPresentPrompt)
        coordinator.acknowledgeCurrentCampaign()
        XCTAssertFalse(coordinator.shouldPresentPrompt)

        let nextCampaign = IOSCompanionPromoCoordinator(
            defaults: defaults,
            campaignIdentifier: "ios-feature-update"
        )
        XCTAssertTrue(nextCampaign.shouldPresentPrompt)
    }

    func testIOSCompanionPromoCanBeRequestedManuallyAfterAcknowledgement() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = IOSCompanionPromoCoordinator(
            defaults: defaults,
            campaignIdentifier: "ios-launch"
        )
        coordinator.acknowledgeCurrentCampaign()

        XCTAssertFalse(coordinator.shouldPresentPrompt)
        XCTAssertFalse(coordinator.consumeManualPresentationRequest())

        coordinator.requestManualPresentation()

        XCTAssertTrue(coordinator.consumeManualPresentationRequest())
        XCTAssertFalse(coordinator.consumeManualPresentationRequest())
        XCTAssertFalse(coordinator.shouldPresentPrompt)
    }

    func testPendingPromptRemainsAvailableForInteractiveSettingsPresentation() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertEqual(
            InitialWindowPresentationPolicy.presentation(
                setupWizardRequired: false,
                postUpdatePromptPending: coordinator.shouldPresentPrompt
            ),
            .none
        )
        XCTAssertEqual(coordinator.activeSheetRoute, .postUpdateLicensing)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease))
    }

    func testMissingVersionMarkerAndPendingWelcomeSeedsCurrentReleaseWithoutPrompting() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let license = LicenseService(defaults: defaults)
        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertFalse(coordinator.shouldPresentPrompt)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.lastSeenReleaseFingerprint), "1.3.0+123@stable")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease), "1.3.0+123@stable")
    }

    func testMissingVersionMarkerAndCompletedWelcomePromptsImmediately() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)

        let license = LicenseService(defaults: defaults)
        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertTrue(coordinator.shouldPresentPrompt)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.lastSeenReleaseFingerprint), "1.3.0+123@stable")
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease))
    }

    func testActiveCommercialLicenseSuppressesPrompt() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        license.licenseStatus = .active
        license.licenseTier = .individual

        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertFalse(coordinator.shouldPresentPrompt)
    }

    /// Without a license, an active Premium account keeps the prompt away for private and work
    /// use. After signing out it is due again, as for everyone without a license.
    func testActivePremiumAccountSuppressesPrompt() throws {
        for intent in [UsageIntent.personalOSS, .workSolo] {
            let (defaults, suiteName) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
            defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)
            let license = LicenseService(defaults: defaults)
            license.usageIntent = intent
            let account = PremiumAccountService(
                defaults: defaults, keychainService: suiteName, isSignedInOverride: false, automaticallyRefresh: false
            )
            let coordinator = PostUpdatePromptCoordinator(
                defaults: defaults,
                licenseService: license,
                premiumAccountService: account,
                currentReleaseFingerprint: "1.3.0+123@stable"
            )

            XCTAssertTrue(coordinator.shouldPresentPrompt, "\(intent)")
            account.prepareScreenshotFixture(hasPremiumAccess: true)
            XCTAssertFalse(coordinator.shouldPresentPrompt, "\(intent)")
            XCTAssertNil(coordinator.activeSheetRoute)
            account.prepareScreenshotFixture(hasPremiumAccess: false)
            XCTAssertTrue(coordinator.shouldPresentPrompt, "\(intent)")
        }
    }

    /// The licensing card on Home follows the Premium account and returns after signing out.
    func testActivePremiumAccountHidesWorkUsageCard() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let license = LicenseService(defaults: defaults)
        license.usageIntent = .personalOSS
        let account = PremiumAccountService(
            defaults: defaults, keychainService: suiteName, isSignedInOverride: false, automaticallyRefresh: false
        )
        func isCardDue() -> Bool {
            license.shouldShowWorkUsagePrompt(hasPremiumEntitlement: account.hasPremiumEntitlement)
        }

        XCTAssertTrue(isCardDue())
        account.prepareScreenshotFixture(hasPremiumAccess: true)
        XCTAssertFalse(isCardDue())
        account.prepareScreenshotFixture(hasPremiumAccess: false)
        XCTAssertTrue(isCardDue())
    }

    func testActiveSupporterSuppressesPrompt() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        license.supporterStatus = .active
        license.supporterTier = .gold

        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertFalse(coordinator.shouldPresentPrompt)
    }

    func testPersonalUseRequiresAcknowledgementForCurrentRelease() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        let currentRelease = "1.3.0+123@stable"

        var coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )
        XCTAssertTrue(coordinator.shouldPresentPrompt)

        coordinator.handlePersonalOSSSelection()

        XCTAssertEqual(license.usageIntent, .personalOSS)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease), currentRelease)
        XCTAssertFalse(coordinator.shouldPresentPrompt)

        coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )

        XCTAssertFalse(coordinator.shouldPresentPrompt)
    }

    func testBusinessIntentPromptsEveryLaunchUntilLicensed() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set(UsageIntent.team.rawValue, forKey: UserDefaultsKeys.usageIntent)
        defaults.set(LicenseUserType.business.rawValue, forKey: UserDefaultsKeys.userType)
        defaults.set("1.3.0+123@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)
        defaults.set("1.3.0+123@stable", forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease)

        let license = LicenseService(defaults: defaults)
        let coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: "1.3.0+123@stable"
        )

        XCTAssertTrue(coordinator.shouldPresentPrompt)
    }

    func testWorkSelectionSetsWorkSoloWithoutAcknowledgingCurrentRelease() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set("1.2.9+99@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        let currentRelease = "1.3.0+123@stable"
        var coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )

        coordinator.handleWorkUsageSelection()

        XCTAssertEqual(license.usageIntent, .workSolo)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease))
        XCTAssertFalse(coordinator.shouldPresentPrompt)

        coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )

        XCTAssertTrue(coordinator.shouldPresentPrompt)
    }

    func testExistingKeyAndSupporterActionsDismissOnlyForCurrentSession() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.welcomeSheetShown)
        defaults.set(UsageIntent.workSolo.rawValue, forKey: UserDefaultsKeys.usageIntent)
        defaults.set(LicenseUserType.business.rawValue, forKey: UserDefaultsKeys.userType)
        defaults.set("1.3.0+123@stable", forKey: UserDefaultsKeys.lastSeenReleaseFingerprint)

        let license = LicenseService(defaults: defaults)
        let currentRelease = "1.3.0+123@stable"

        var coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )
        XCTAssertTrue(coordinator.shouldPresentPrompt)

        coordinator.handleExistingKeySelection()
        XCTAssertFalse(coordinator.shouldPresentPrompt)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease))

        coordinator = PostUpdatePromptCoordinator(
            defaults: defaults,
            licenseService: license,
            currentReleaseFingerprint: currentRelease
        )
        XCTAssertTrue(coordinator.shouldPresentPrompt)

        coordinator.handleSupporterSelection()
        XCTAssertFalse(coordinator.shouldPresentPrompt)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.lastAcknowledgedPostUpdatePromptRelease))
    }

    func testSettingsNavigationCoordinatorPublishesLicenseTargets() throws {
        let coordinator = SettingsNavigationCoordinator()

        coordinator.navigateToLicense(target: .activationKey)
        let activationRequest = try XCTUnwrap(coordinator.request)
        XCTAssertEqual(activationRequest.tab, .license)
        XCTAssertEqual(activationRequest.licenseTarget, .activationKey)

        coordinator.navigateToLicense(target: .supporter)
        let supporterRequest = try XCTUnwrap(coordinator.request)
        XCTAssertEqual(supporterRequest.tab, .license)
        XCTAssertEqual(supporterRequest.licenseTarget, .supporter)
        XCTAssertNotEqual(activationRequest.id, supporterRequest.id)
        XCTAssertTrue(coordinator.claim(supporterRequest))
        XCTAssertFalse(coordinator.claim(supporterRequest), "Views built anew must not follow a request twice")

        coordinator.navigate(to: .license, licenseTarget: .top)
        let topRequest = try XCTUnwrap(coordinator.request)
        XCTAssertEqual(topRequest.tab, .license)
        XCTAssertEqual(topRequest.licenseTarget, .top)
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "TypeWhisperTests.PostUpdatePrompt.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw XCTSkip("Failed to create isolated defaults suite")
        }
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}
