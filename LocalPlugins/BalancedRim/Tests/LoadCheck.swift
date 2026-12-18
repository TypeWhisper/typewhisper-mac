import AppKit
import TypeWhisperPluginSDK
@main struct Check {
    @MainActor static func main() throws {
        let bundle = Bundle(path: CommandLine.arguments[1])!
        try bundle.loadAndReturnError()
        guard let type = NSClassFromString("BalancedRimPlugin") as? TypeWhisperPlugin.Type else { fatalError("SDK protocol conformance unavailable") }
        let instance = type.init()
        precondition(type.pluginName == "Balanced Rim")
        precondition(instance.settingsView != nil)
        guard let ui = instance as? PluginUserInterfaceProviding else { fatalError("Missing UI capability") }
        precondition(ui.settingsSidebarItems.first?.title == "Balanced Rim")
        print("Actual installed SDK: bundle loaded, protocol conformance, settings view and sidebar passed")
    }
}
