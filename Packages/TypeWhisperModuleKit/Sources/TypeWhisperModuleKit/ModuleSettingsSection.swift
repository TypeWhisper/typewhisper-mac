import SwiftUI

/// A section a module adds to a settings page, in a card with a heading like
/// the app's own sections. Since ModuleKit 2.4.
public struct ModuleSettingsSection: Identifiable, Sendable {
    public let id: String
    public let page: ModuleSettingsPage
    /// The heading of the card.
    public let title: String
    /// Makes the content each time the page shows.
    public let makeContent: @MainActor @Sendable () -> AnyView

    public init(
        id: String,
        page: ModuleSettingsPage,
        title: String,
        makeContent: @escaping @MainActor @Sendable () -> AnyView
    ) {
        self.id = id
        self.page = page
        self.title = title
        self.makeContent = makeContent
    }
}

/// The settings pages that take module sections.
public enum ModuleSettingsPage: String, Hashable, Sendable {
    /// The speaker detection settings in the Premium window, after the app's
    /// own sections.
    case speakers
}
