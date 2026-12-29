#if APPSTORE
import ApplicationServices
import Foundation

// The App Sandbox blocks the Accessibility API of other apps, and this edition neither calls it
// nor posts keyboard events, which macOS lists under the same permission.
// Shared code still names its functions. The ones below have the same names and hide the system
// functions from the app, so its binary does not import them. Each answers as if macOS had
// denied the access. `audit_app_store_binary.sh` fails when an import comes back.

/// Stands in for every element. Only the functions below ever receive it.
private func unavailableElement() -> AXUIElement {
    unsafeBitCast(NSNull(), to: AXUIElement.self)
}

func AXUIElementCreateSystemWide() -> AXUIElement { unavailableElement() }

func AXUIElementCreateApplication(_: pid_t) -> AXUIElement { unavailableElement() }

func AXUIElementGetTypeID() -> CFTypeID { 0 }

@discardableResult
func AXUIElementCopyAttributeValue(
    _: AXUIElement, _: CFString, _: UnsafeMutablePointer<CFTypeRef?>
) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementCopyParameterizedAttributeValue(
    _: AXUIElement, _: CFString, _: CFTypeRef, _: UnsafeMutablePointer<CFTypeRef?>
) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementIsAttributeSettable(
    _: AXUIElement, _: CFString, _: UnsafeMutablePointer<DarwinBoolean>
) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementSetAttributeValue(_: AXUIElement, _: CFString, _: CFTypeRef) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementPerformAction(_: AXUIElement, _: CFString) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementGetPid(_: AXUIElement, _: UnsafeMutablePointer<pid_t>) -> AXError { .apiDisabled }

@discardableResult
func AXUIElementSetMessagingTimeout(_: AXUIElement, _: Float) -> AXError { .apiDisabled }

func CGPreflightPostEventAccess() -> Bool { false }

func AXValueGetTypeID() -> CFTypeID { 0 }

func AXValueCreate(_: AXValueType, _: UnsafeRawPointer) -> AXValue? { nil }

func AXValueGetValue(_: AXValue, _: AXValueType, _: UnsafeMutableRawPointer) -> Bool { false }
#endif
