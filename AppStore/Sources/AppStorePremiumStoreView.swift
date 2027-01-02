#if APPSTORE
import StoreKit
import SwiftUI

/// The App Store part of the Premium settings page. It replaces the license
/// page of the direct-distribution app: products with their localized App
/// Store prices, the free trial when the customer is eligible, renewal terms,
/// connecting an existing TypeWhisper license, Restore Purchases, offer code
/// redemption, subscription management and the legal links.
@MainActor
struct AppStorePremiumStoreView: View {
    @ObservedObject private var store: AppStorePremiumService
    @ObservedObject private var premiumAccount: PremiumAccountService
    @Environment(\.purchase) private var purchaseAction
    @Environment(\.openURL) private var openURL
    @State private var confirmingLifetimeUpgrade = false
    @State private var redeemingOfferCode = false

    private let windowPresenter: any PremiumSettingsWindowPresenting

    init(
        store: AppStorePremiumService = ServiceContainer.shared.appStorePremiumService,
        premiumAccount: PremiumAccountService = ServiceContainer.shared.premiumAccountService,
        windowPresenter: any PremiumSettingsWindowPresenting = PremiumSettingsWindowManager.shared
    ) {
        self.store = store
        self.premiumAccount = premiumAccount
        self.windowPresenter = windowPresenter
    }

    var body: some View {
        SettingsCard(accent: store.hasPremiumAccess ? .green : .yellow) {
            VStack(alignment: .leading, spacing: 16) {
                PremiumSettingsDetailHeader(
                    icon: "crown.fill",
                    accent: .yellow,
                    title: "TypeWhisper Premium",
                    description: statusDescription,
                    status: store.hasPremiumAccess
                        ? String(localized: "premium.window.access.accountActive")
                        : String(localized: "premium.hub.access.locked"),
                    statusColor: store.hasPremiumAccess ? .green : .secondary
                )

                if store.shouldShowPurchaseOptions {
                    AppStorePremiumBenefitsList()
                    Divider()
                    purchaseOptions
                } else if store.canUpgradeToLifetime, let lifetime = store.product(for: .lifetime) {
                    Button(lifetimePurchaseTitle(lifetime)) {
                        confirmingLifetimeUpgrade = true
                    }
                    .disabled(store.isWorking)
                    .accessibilityIdentifier("premium.store.lifetimeUpgrade")
                }

                if store.canConnectExistingLicense {
                    Divider()
                    existingLicense
                }

                if store.paysForSubscriptionNextToLicense {
                    subscriptionNextToLicense
                }

                Divider()
                accountActions
                legalLinks
                messages
            }
        }
        .modifier(AppStoreOfferCodeRedemption(isPresented: $redeemingOfferCode, store: store))
        .confirmationDialog(
            localizedAppText("Buy Lifetime Access?", de: "Lifetime-Zugang kaufen?"),
            isPresented: $confirmingLifetimeUpgrade,
            titleVisibility: .visible
        ) {
            if let lifetime = store.product(for: .lifetime) {
                Button(lifetimePurchaseTitle(lifetime)) {
                    purchase(.lifetime)
                }
            }
            Button(String(localized: "Manage Subscription")) {
                openURL(AppStorePremiumService.manageSubscriptionsURL)
            }
            Button(String(localized: "premium.common.cancel"), role: .cancel) {}
        } message: {
            Text(localizedAppText(
                "Your App Store subscription is not canceled automatically. After Lifetime is active, cancel the subscription to avoid another renewal.",
                de: "Dein App-Store-Abo wird nicht automatisch gekündigt. Kündige das Abo, sobald Lifetime aktiv ist, um eine weitere Verlängerung zu vermeiden."
            ))
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var purchaseOptions: some View {
        let monthly = store.product(for: .monthly)
        let lifetime = store.product(for: .lifetime)

        if !store.hasLoadedProducts {
            ProgressView()
                .controlSize(.small)
        } else if monthly == nil && lifetime == nil {
            Label(
                localizedAppText(
                    "App Store purchases are currently unavailable.",
                    de: "Käufe im App Store sind gerade nicht verfügbar."
                ),
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .top, spacing: 16) {
                if let monthly {
                    purchaseOption(
                        title: monthly.displayName,
                        buttonTitle: monthlyPurchaseTitle(monthly),
                        terms: monthlyRenewalTerms(monthly),
                        isProminent: true,
                        accessibilityIdentifier: "premium.store.monthly"
                    ) {
                        purchase(.monthly)
                    }
                }

                if let lifetime {
                    purchaseOption(
                        title: lifetime.displayName,
                        buttonTitle: lifetimePurchaseTitle(lifetime),
                        terms: localizedAppText("One-time purchase, no subscription.", de: "Einmaliger Kauf, kein Abo."),
                        isProminent: false,
                        accessibilityIdentifier: "premium.store.lifetime"
                    ) {
                        purchase(.lifetime)
                    }
                }
            }

            Text(localizedAppText(
                "Purchases use your Apple Account. A TypeWhisper account is only needed to sync across devices.",
                de: "Käufe laufen über deinen Apple Account. Ein TypeWhisper-Konto brauchst du nur für die Synchronisierung zwischen Geräten."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func purchaseOption(
        title: String,
        buttonTitle: String,
        terms: String,
        isProminent: Bool,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)

            if isProminent {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.isWorking)
                    .accessibilityIdentifier(accessibilityIdentifier)
            } else {
                Button(buttonTitle, action: action)
                    .controlSize(.large)
                    .disabled(store.isWorking)
                    .accessibilityIdentifier(accessibilityIdentifier)
            }

            Text(terms)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var existingLicense: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppStoreLicenseLinkCopy.sectionTitle)
                .font(.headline)

            Button {
                Task { await store.connectExistingLicense() }
            } label: {
                Label(AppStoreLicenseLinkCopy.connectButton, systemImage: "key")
            }
            .disabled(!premiumAccount.isSignedIn || store.isWorking || premiumAccount.isWorking)
            .accessibilityIdentifier("premium.store.connectExistingLicense")

            if !premiumAccount.isSignedIn {
                HStack(spacing: 6) {
                    Label(AppStoreLicenseLinkCopy.signInFirst, systemImage: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                    Button(String(localized: "premium.hub.access.manage")) {
                        windowPresenter.present(.access)
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("premium.store.connectExistingLicense.signIn")
                }
                .font(.caption)
            }

            Text(AppStoreLicenseLinkCopy.footer)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The Manage Subscription link below leads to the cancellation.
    private var subscriptionNextToLicense: some View {
        Label {
            Text(AppStoreLicenseLinkCopy.subscriptionStillRenews)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
        }
        .font(.callout)
        .accessibilityIdentifier("premium.store.subscriptionNextToLicense")
        // The subscription is canceled outside the app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refreshEntitlements() }
        }
    }

    private var accountActions: some View {
        HStack(spacing: 12) {
            Button {
                Task { await store.restorePurchases() }
            } label: {
                Label(
                    localizedAppText("Restore Purchases", de: "Käufe wiederherstellen"),
                    systemImage: "arrow.clockwise"
                )
            }
            .disabled(store.isWorking)
            .accessibilityIdentifier("premium.store.restore")

            if AppStoreOfferCodeRedemption.isAvailable, store.shouldShowPurchaseOptions {
                Button {
                    store.beginOfferCodeRedemption()
                    redeemingOfferCode = true
                } label: {
                    Label(localizedAppText(
                        "Redeem Code",
                        de: "Code einlösen",
                        es: "Canjear código",
                        ru: "Активировать код"
                    ), systemImage: "giftcard")
                }
                .disabled(store.isWorking)
                .accessibilityHint(localizedAppText(
                    "Opens the App Store sheet for entering an offer code.",
                    de: "Öffnet das App-Store-Fenster zum Eingeben eines Angebotscodes.",
                    es: "Abre la ventana del App Store para introducir un código de oferta.",
                    ru: "Открывает окно App Store для ввода промокода."
                ))
                .accessibilityIdentifier("premium.store.redeemCode")
            }

            if store.activeProduct == .monthly {
                Link(destination: AppStorePremiumService.manageSubscriptionsURL) {
                    Label(String(localized: "Manage Subscription"), systemImage: "creditcard")
                }
                .accessibilityIdentifier("premium.store.manageSubscription")
            }

            Spacer(minLength: 0)

            if store.isWorking {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private var legalLinks: some View {
        HStack(spacing: 16) {
            Link(destination: AppStorePremiumService.privacyPolicyURL) {
                Label(localizedAppText("Privacy Policy", de: "Datenschutzerklärung"), systemImage: "hand.raised")
            }
            .accessibilityIdentifier("premium.store.privacyPolicy")

            Link(destination: AppStorePremiumService.termsOfUseURL) {
                Label(localizedAppText("Terms of Use (EULA)", de: "Nutzungsbedingungen (EULA)"), systemImage: "doc.text")
            }
            .accessibilityIdentifier("premium.store.termsOfUse")
        }
        .font(.caption)
    }

    @ViewBuilder
    private var messages: some View {
        if let statusMessage = store.statusMessage {
            Label(statusMessage, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if let errorMessage = store.errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    // MARK: - Copy

    private var statusDescription: String {
        switch store.activeProduct {
        case .lifetime:
            return localizedAppText(
                "Your lifetime purchase unlocks all Premium features.",
                de: "Dein Lifetime-Kauf schaltet alle Premium-Funktionen frei."
            )
        case .monthly:
            if let expiresAt = store.storeKitEntitlement?.expiresAt {
                let date = expiresAt.formatted(date: .abbreviated, time: .omitted)
                return localizedAppText(
                    "Your monthly subscription unlocks all Premium features. Current period until \(date).",
                    de: "Dein Monatsabo schaltet alle Premium-Funktionen frei. Aktueller Zeitraum bis \(date).",
                    es: "Tu suscripción mensual desbloquea todas las funciones Premium. Periodo actual hasta: \(date).",
                    ru: "Ежемесячная подписка открывает все функции Premium. Текущий период действует до \(date)."
                )
            }
            return localizedAppText(
                "Your monthly subscription unlocks all Premium features.",
                de: "Dein Monatsabo schaltet alle Premium-Funktionen frei."
            )
        case nil:
            if store.hasAccountOnlyAccess {
                return localizedAppText(
                    "Premium is active through your TypeWhisper account.",
                    de: "Premium ist über dein TypeWhisper-Konto aktiv."
                )
            }
            return AppStorePremiumCopy.lockedDescription
        }
    }

    private func monthlyPurchaseTitle(_ product: Product) -> String {
        if let trial = store.monthlyTrialOffer {
            return localizedAppText(
                "Try Free for \(trial.durationText)",
                de: "\(trial.durationText) kostenlos testen",
                es: "Prueba gratis durante \(trial.durationText)",
                ru: "Попробовать бесплатно: \(trial.durationText)"
            )
        }
        return localizedAppText(
            "Subscribe for \(product.displayPrice) per Month",
            de: "Für \(product.displayPrice) pro Monat abonnieren",
            es: "Suscríbete por \(product.displayPrice) al mes",
            ru: "Подписаться за \(product.displayPrice) в месяц"
        )
    }

    private func monthlyRenewalTerms(_ product: Product) -> String {
        let price = product.displayPrice
        let renewal: String
        if let trial = store.monthlyTrialOffer {
            renewal = localizedAppText(
                "\(trial.durationText) free, then \(price) per month. Renews automatically until canceled.",
                de: "\(trial.durationText) kostenlos, danach \(price) pro Monat. Verlängert sich automatisch, bis du kündigst.",
                es: "\(trial.durationText) gratis y luego \(price) al mes. Se renueva automáticamente hasta que la canceles.",
                ru: "Бесплатный период — \(trial.durationText), затем \(price) в месяц. Подписка продлевается автоматически до отмены."
            )
        } else {
            renewal = localizedAppText(
                "One month. Renews automatically for \(price) per month until canceled.",
                de: "Ein Monat. Verlängert sich automatisch für \(price) pro Monat, bis du kündigst.",
                es: "Un mes. Se renueva automáticamente por \(price) al mes hasta que la canceles.",
                ru: "Один месяц. Подписка продлевается автоматически за \(price) в месяц до отмены."
            )
        }
        let cancellation = localizedAppText(
            "Payment is charged to your Apple Account. Cancel at least 24 hours before the end of the current period in your App Store account settings.",
            de: "Du bezahlst über deinen Apple Account. Kündige spätestens 24 Stunden vor Ende des aktuellen Zeitraums in den Einstellungen deines App-Store-Kontos."
        )
        return "\(renewal) \(cancellation)"
    }

    private func lifetimePurchaseTitle(_ product: Product) -> String {
        localizedAppText(
            "Buy Lifetime for \(product.displayPrice)",
            de: "Lifetime für \(product.displayPrice) kaufen",
            es: "Comprar acceso vitalicio por \(product.displayPrice)",
            ru: "Купить бессрочный доступ за \(product.displayPrice)"
        )
    }

    // MARK: - Actions

    private func purchase(_ product: AppStorePremiumProduct) {
        let purchaseAction = purchaseAction
        Task {
            await store.purchase(product) { try await purchaseAction($0) }
        }
    }
}

/// Apple's offer code sheet. macOS 27 and later return the redeemed
/// transaction, macOS 15 to 26 post it to `Transaction.updates`. macOS 14 has
/// no sheet, so the Redeem Code button is hidden there; codes can still be
/// redeemed in the App Store app.
private struct AppStoreOfferCodeRedemption: ViewModifier {
    @Binding var isPresented: Bool
    let store: AppStorePremiumService

    static var isAvailable: Bool {
        if #available(macOS 15, *) {
            return true
        }
        return false
    }

    func body(content: Content) -> some View {
        if #available(macOS 27, *) {
            content.offerCodeRedemption(options: [], isPresented: $isPresented) { result in
                Task { await store.finishOfferCodeRedemption(result) }
            }
        } else if #available(macOS 15, *) {
            content.offerCodeRedemption(isPresented: $isPresented) { result in
                Task { await store.offerCodeSheetClosed(result) }
            }
        } else {
            content
        }
    }
}

/// What Premium unlocks in the Mac App Store edition, shown before purchase.
struct AppStorePremiumBenefitsList: View {
    private struct Benefit: Identifiable {
        let id: String
        let systemImage: String
        let accent: Color
        let title: String
        let detail: String
    }

    private var benefits: [Benefit] {
        [
            Benefit(
                id: "directInsertion",
                systemImage: "text.insert",
                accent: .teal,
                title: DictationTextServiceCopy.title,
                detail: DictationTextServiceCopy.summary
            ),
            Benefit(
                id: "calendarMeeting",
                systemImage: "calendar.badge.clock",
                accent: .blue,
                title: String(localized: "premium.hub.calendar.title"),
                detail: String(localized: "premium.hub.calendar.description")
            ),
            Benefit(
                id: "cloudSync",
                systemImage: "cloud",
                accent: .cyan,
                title: String(localized: "premium.hub.sync.title"),
                detail: String(localized: "premium.hub.sync.description")
            ),
            Benefit(
                id: "automaticFallback",
                systemImage: "arrow.triangle.2.circlepath",
                accent: .green,
                title: localizedAppText("Automatic Fallback", de: "Automatischer Fallback"),
                detail: localizedAppText(
                    "Retries failed dictations with a second engine and can race it when the primary engine is slow.",
                    de: "Wiederholt fehlgeschlagene Diktate mit einer zweiten Engine und kann sie parallel starten, wenn die primäre Engine langsam ist."
                )
            ),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(benefits) { benefit in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: benefit.systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(benefit.accent)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(benefit.accent.opacity(0.13))
                        )
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(benefit.title)
                            .font(.body.weight(.medium))
                        Text(benefit.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("premium.benefit.\(benefit.id)")
            }
        }
    }
}
/// Premium wording of this edition. Correction learning is not part of it.
enum AppStorePremiumCopy {
    static var lockedDescription: String {
        localizedAppText(
            "Record scheduled meetings automatically, retry failed dictations with a second engine, and keep your dictionary and snippets in sync.",
            de: "Nimm geplante Meetings automatisch auf, wiederhole fehlgeschlagene Diktate mit einer zweiten Engine und halte Wörterbuch und Snippets synchron.",
            ja: "予定されたミーティングを自動で録音し、失敗した音声入力を別のエンジンで再試行し、辞書とスニペットを同期します。",
            zh: "自动录制已安排的会议，用第二个引擎重试失败的听写，并同步你的词典和片段。"
        )
    }
}
#endif
