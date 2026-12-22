import Foundation

// MARK: - Personal Plans

/// Whether the current prompt comes from another program, through the host's local API.
///
/// A provider may allow TypeWhisper to use a plan the user pays for personally,
/// such as ChatGPT Plus, but not other programs. A plugin that can use such a
/// plan reads this where it chooses between the plan and an API key, and throws
/// `PluginPersonalPlanRefusal` instead of using the plan. The value is
/// task-local; read it in the task that runs `process`, not in a detached task.
public enum PluginLLMRequestOrigin {
    @TaskLocal public static var isOtherProgram = false
}

/// The prompt comes from another program, and the plugin would answer it with
/// the user's personal plan. The host explains it to the user.
public struct PluginPersonalPlanRefusal: Error {
    public init() {}
}
