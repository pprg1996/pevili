import AppKit
import ApplicationServices
import Foundation

/// Ensures the process has permission to query the Accessibility API.
/// If permission isn't granted, the system prompt is triggered.
func ensureAccessibilityPermissions() -> Bool {
    let promptOption = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    return AXIsProcessTrustedWithOptions(promptOption as CFDictionary)
}

/// Reads an attribute as a strongly typed value.
func attributeValue<T>(for attribute: String, from element: AXUIElement) -> T? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard error == .success, let typedValue = value as? T else {
        // Silence errors for optional attributes during resolution
        // if error != .success {
        //    print("Error getting attribute \(attribute): \(error.rawValue)")
        // }
        return nil
    }
    return typedValue
}

/// Drills down into an element (like an App) to find the actual focused child.
func resolveFocusedElement(element: AXUIElement) -> AXUIElement {
    var currentElement = element

    // Try to drill down up to 5 levels to find the leaf focused element
    for _ in 0..<5 {
        let role: String =
            attributeValue(for: kAXRoleAttribute as String, from: currentElement) ?? ""

        // If it's an application, ask it what is focused inside it
        if role == kAXApplicationRole as String {
            if let child: AXUIElement = attributeValue(
                for: kAXFocusedUIElementAttribute as String, from: currentElement)
            {
                if CFEqual(child, currentElement) {
                    break
                }
                currentElement = child
                continue
            }
        }
        break
    }
    return currentElement
}

/// Prints information about the currently focused element.
func printFocusedElementInfo(element: AXUIElement? = nil) {
    var targetElement: AXUIElement

    if let element = element {
        targetElement = element
    } else {
        let systemWideElement = AXUIElementCreateSystemWide()
        guard
            let focusedElement: AXUIElement = attributeValue(
                for: kAXFocusedUIElementAttribute as String,
                from: systemWideElement)
        else {
            print("No focused element found via SystemWide.")
            return
        }
        targetElement = focusedElement
    }

    // Resolve the actual focused element if we have an application or container
    targetElement = resolveFocusedElement(element: targetElement)

    let role: String =
        attributeValue(for: kAXRoleAttribute as String, from: targetElement) ?? "Unknown role"
    let roleDescription: String =
        attributeValue(
            for: kAXRoleDescriptionAttribute as String,
            from: targetElement) ?? "No description"

    print("Focused element role: \(role)")
    print("Description: \(roleDescription)")
    print("---")
}

// Global storage for observers
var observers = [pid_t: AXObserver]()

// Callback function for the AXObserver
func focusChangedCallback(
    observer: AXObserver, element: AXUIElement, notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    printFocusedElementInfo(element: element)
}

if !ensureAccessibilityPermissions() {
    fputs("Grant accessibility permissions and re-run.\n", stderr)
    exit(1)
}

// Print initial focused element
printFocusedElementInfo()

// Function to observe an app
func observeFocusChanges(for app: NSRunningApplication) {
    let pid = app.processIdentifier

    // Skip invalid PIDs or already observed apps
    if pid == 0 || observers[pid] != nil {
        return
    }

    var observer: AXObserver?
    let callback: AXObserverCallback = focusChangedCallback

    // Create an observer for the specific application
    let error = AXObserverCreate(pid, callback, &observer)

    guard error == .success, let obs = observer else {
        // Some apps might not support accessibility or deny access
        // print("Failed to create AXObserver for \(app.localizedName ?? "app") (pid \(pid)): \(error.rawValue)")
        return
    }

    // Add the notification
    let applicationElement = AXUIElementCreateApplication(pid)
    let notifError = AXObserverAddNotification(
        obs,
        applicationElement,
        kAXFocusedUIElementChangedNotification as CFString,
        nil)

    guard notifError == .success else {
        print(
            "Failed to attach focus observer to \(app.localizedName ?? "app") (pid \(pid)): \(notifError.rawValue)"
        )
        return
    }

    // Add to run loop
    let runLoopSource = AXObserverGetRunLoopSource(obs)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .defaultMode)

    // Store observer
    observers[pid] = obs
    print("Listening for focus changes in \(app.localizedName ?? "app") (pid \(pid))")
}

// Observe the current frontmost application immediately
if let frontmost = NSWorkspace.shared.frontmostApplication {
    observeFocusChanges(for: frontmost)
} else {
    fputs("Unable to determine the frontmost application\n", stderr)
}

// Register for app activation changes
let workspaceCenter = NSWorkspace.shared.notificationCenter

let appActivationObserver = workspaceCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification,
    object: nil,
    queue: nil
) { notification in
    guard
        let userInfo = notification.userInfo,
        let app = userInfo[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    else {
        return
    }

    observeFocusChanges(for: app)
}

let appTerminationObserver = workspaceCenter.addObserver(
    forName: NSWorkspace.didTerminateApplicationNotification,
    object: nil,
    queue: nil
) { notification in
    guard
        let userInfo = notification.userInfo,
        let app = userInfo[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    else {
        return
    }

    let pid = app.processIdentifier
    if let obs = observers.removeValue(forKey: pid) {
        let runLoopSource = AXObserverGetRunLoopSource(obs)
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .defaultMode)
        print("Stopped listening for focus changes in \(app.localizedName ?? "app") (pid \(pid))")
    }
}

print("Listening for focus changes... (Press Ctrl+C to exit)")

// Run the run loop to process events
CFRunLoopRun()
