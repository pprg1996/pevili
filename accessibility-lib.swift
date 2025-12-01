import AppKit
import ApplicationServices
import Foundation

// Internal Helper Functions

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

/// Gets information about the application that owns an element.
func getAppInfoFromElement(_ element: AXUIElement) -> [String: Any]? {
  // Get the PID of the element's owning application
  var pid: pid_t = 0
  let error = AXUIElementGetPid(element, &pid)
  guard error == .success, pid != 0 else {
    return nil
  }

  // Find the running application by PID
  guard let app = NSRunningApplication(processIdentifier: pid) else {
    return nil
  }

  var appInfo: [String: Any] = [
    "processId": Int(pid)
  ]

  if let name = app.localizedName {
    appInfo["name"] = name
  }

  if let bundleId = app.bundleIdentifier {
    appInfo["bundleId"] = bundleId
  }

  if let bundleURL = app.bundleURL {
    appInfo["path"] = bundleURL.path
  }

  return appInfo
}

/// Extracts text content from an accessibility element.
/// Tries multiple attributes that commonly contain actual text content.
/// Note: kAXDescriptionAttribute is intentionally excluded as it contains
/// accessibility hints rather than actual content.
func getTextFromElement(_ element: AXUIElement) -> String? {
  // Try kAXValueAttribute first (used by text fields, text areas, etc.)
  if let value: String = attributeValue(for: kAXValueAttribute as String, from: element) {
    if !value.isEmpty {
      return value
    }
  }

  // Try kAXTitleAttribute (used by buttons, menu items, etc.)
  if let title: String = attributeValue(for: kAXTitleAttribute as String, from: element) {
    if !title.isEmpty {
      return title
    }
  }

  // Try kAXSelectedTextAttribute (for text selections)
  if let selectedText: String = attributeValue(
    for: kAXSelectedTextAttribute as String, from: element)
  {
    if !selectedText.isEmpty {
      return selectedText
    }
  }

  return nil
}

/// Gets the selected text range from an accessibility element.
/// Returns a dictionary with "location" and "length" keys, or nil if no selection.
func getSelectedTextRangeFromElement(_ element: AXUIElement) -> [String: Int]? {
  var rangeValue: CFTypeRef?
  let error = AXUIElementCopyAttributeValue(
    element,
    kAXSelectedTextRangeAttribute as CFString,
    &rangeValue)

  guard error == .success, let rangeRef = rangeValue else {
    return nil
  }

  var range = CFRange(location: 0, length: 0)
  if AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) {
    return ["location": range.location, "length": range.length]
  }

  return nil
}

/// Gets information about a focused element and returns it as a dictionary.
func getFocusedElementInfoDict(element: AXUIElement?) -> [String: Any]? {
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
      return nil
    }
    targetElement = focusedElement
  }

  // Get app info before resolving the focused element (in case it's an application element)
  let appInfo = getAppInfoFromElement(targetElement)

  // Resolve the actual focused element if we have an application or container
  targetElement = resolveFocusedElement(element: targetElement)

  let role: String =
    attributeValue(for: kAXRoleAttribute as String, from: targetElement) ?? "Unknown role"
  let roleDescription: String =
    attributeValue(
      for: kAXRoleDescriptionAttribute as String,
      from: targetElement) ?? "No description"

  // Check if the element is text-editable
  let isEditable =
    textEditableRoles.contains(role)
    || (attributeValue(for: "AXEditable" as String, from: targetElement) as Bool? ?? false)

  var result: [String: Any] = [
    "role": role,
    "roleDescription": roleDescription,
    "isTextEditable": isEditable,
  ]

  // Add text content if available
  if let text = getTextFromElement(targetElement) {
    result["text"] = text
  }

  // Add selected text range if available
  if let selectedRange = getSelectedTextRangeFromElement(targetElement) {
    result["selectedTextRange"] = selectedRange
  }

  if let appInfo = appInfo {
    result["app"] = appInfo
  }

  return result
}

// Global State

// Global storage for observers
var observers = [pid_t: AXObserver]()
var isObserving = false
var notificationObservers: [NSObjectProtocol] = []

// Track the currently focused element for value change observation
var currentFocusedElement: AXUIElement?
var valueChangeObserver: AXObserver?
var selectionChangeObserver: AXObserver?

// Thread-based observation
var observerThread: Thread?
var observerRunLoop: CFRunLoop?
var shouldStopThread = false

// Pipe for signaling events to Node.js
var eventPipeFd: Int32 = -1
var eventQueue = DispatchQueue(label: "com.pevili.eventQueue")
var pendingEvents: [String] = []

// Keyboard Capture State

var keyboardEventTap: CFMachPort?
var keyboardRunLoopSource: CFRunLoopSource?
var isKeyboardCaptureEnabled = false
var keyboardCaptureRunLoop: CFRunLoop?

// Roles that represent text-editable elements
let textEditableRoles: Set<String> = [
  kAXTextFieldRole as String,
  kAXTextAreaRole as String,
  kAXComboBoxRole as String,
  "AXSearchField",
]

// Callback for keyboard events
func keyboardEventCallback(
  proxy: CGEventTapProxy,
  type: CGEventType,
  event: CGEvent,
  refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  // Handle tap disabled event
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    // Re-enable the tap
    if let tap = keyboardEventTap {
      CGEvent.tapEnable(tap: tap, enable: true)
    }
    return Unmanaged.passRetained(event)
  }

  // Handle flagsChanged events for modifier keys (like Command)
  if type == .flagsChanged {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags

    // Left Command key has keyCode 55
    // We detect press/release by checking if the command flag is set
    let isCommandPressed = flags.contains(.maskCommand)

    var keyInfo: [String: Any] = [
      "eventType": isCommandPressed ? "modifierDown" : "modifierUp",
      "keyCode": Int(keyCode),
      "captured": false,  // Modifier events are never captured
    ]

    // Add which modifier changed
    var modifiers: [String] = []
    if flags.contains(.maskShift) {
      modifiers.append("shift")
    }
    if flags.contains(.maskControl) {
      modifiers.append("control")
    }
    if flags.contains(.maskAlternate) {
      modifiers.append("option")
    }
    if flags.contains(.maskCommand) {
      modifiers.append("command")
    }
    if flags.contains(.maskSecondaryFn) {
      modifiers.append("fn")
    }

    if !modifiers.isEmpty {
      keyInfo["modifiers"] = modifiers
    }

    // Emit the modifier event (for detecting left Command toggle)
    emitFocusInfo(keyInfo)

    // Always pass through modifier events
    return Unmanaged.passRetained(event)
  }

  // Only handle key down and key up events
  guard type == .keyDown || type == .keyUp else {
    return Unmanaged.passRetained(event)
  }

  let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
  let flags = event.flags

  // Build key event info
  var keyInfo: [String: Any] = [
    "eventType": type == .keyDown ? "keyDown" : "keyUp",
    "keyCode": Int(keyCode),
    "captured": isKeyboardCaptureEnabled,  // Let JS know if this event was captured
  ]

  // Get the characters for this key event
  if let characters = event.keyboardCharacters {
    keyInfo["characters"] = characters
  }

  // Add modifier flags
  var modifiers: [String] = []
  if flags.contains(.maskShift) {
    modifiers.append("shift")
  }
  if flags.contains(.maskControl) {
    modifiers.append("control")
  }
  if flags.contains(.maskAlternate) {
    modifiers.append("option")
  }
  if flags.contains(.maskCommand) {
    modifiers.append("command")
  }
  if flags.contains(.maskSecondaryFn) {
    modifiers.append("fn")
  }

  if !modifiers.isEmpty {
    keyInfo["modifiers"] = modifiers
  }

  // Emit the key event (always, so JS can detect toggle even when not capturing)
  emitFocusInfo(keyInfo)

  // Only consume the event when capture is enabled
  if isKeyboardCaptureEnabled {
    // Return nil to consume the event (prevent it from reaching the focused app)
    return nil
  } else {
    // Pass the event through to the focused app
    return Unmanaged.passRetained(event)
  }
}

// Extension to get characters from CGEvent
extension CGEvent {
  var keyboardCharacters: String? {
    var length = 0
    self.keyboardGetUnicodeString(
      maxStringLength: 0, actualStringLength: &length, unicodeString: nil)

    guard length > 0 else { return nil }

    var chars = [UniChar](repeating: 0, count: length)
    self.keyboardGetUnicodeString(
      maxStringLength: length, actualStringLength: &length, unicodeString: &chars)

    return String(utf16CodeUnits: chars, count: length)
  }
}

// Callback function for value changes on the focused element
func valueChangedCallback(
  observer: AXObserver, element: AXUIElement, notification: CFString,
  refcon: UnsafeMutableRawPointer?
) {
  // Emit the updated element info when its value changes
  if let info = getFocusedElementInfoDict(element: element) {
    var infoWithType = info
    infoWithType["eventType"] = "valueChanged"
    emitFocusInfo(infoWithType)
  }
}

// Callback function for selection changes on the focused element
func selectedTextChangedCallback(
  observer: AXObserver, element: AXUIElement, notification: CFString,
  refcon: UnsafeMutableRawPointer?
) {
  // Emit the updated element info when its selection changes
  if let info = getFocusedElementInfoDict(element: element) {
    var infoWithType = info
    infoWithType["eventType"] = "selectionChanged"
    emitFocusInfo(infoWithType)
  }
}

// Start observing value changes on a specific element
func startObservingValueChanges(for element: AXUIElement) {
  // Stop any existing value change observation
  stopObservingValueChanges()

  // Get the PID of the element's owning application
  var pid: pid_t = 0
  let pidError = AXUIElementGetPid(element, &pid)
  guard pidError == .success, pid != 0 else {
    return
  }

  // Create an observer for value changes
  var valueObserver: AXObserver?
  let valueCallback: AXObserverCallback = valueChangedCallback
  let valueError = AXObserverCreate(pid, valueCallback, &valueObserver)
  guard valueError == .success, let valObs = valueObserver else {
    return
  }

  // Add notification for value changes
  let valueNotifError = AXObserverAddNotification(
    valObs,
    element,
    kAXValueChangedNotification as CFString,
    nil)

  guard valueNotifError == .success else {
    return
  }

  // Add to the observer thread's run loop
  if let runLoop = observerRunLoop {
    let runLoopSource = AXObserverGetRunLoopSource(valObs)
    CFRunLoopAddSource(runLoop, runLoopSource, .defaultMode)
  }

  // Store the value change observer
  valueChangeObserver = valObs

  // Create an observer for selection changes
  var selObserver: AXObserver?
  let selCallback: AXObserverCallback = selectedTextChangedCallback
  let selError = AXObserverCreate(pid, selCallback, &selObserver)
  if selError == .success, let selObs = selObserver {
    // Add notification for selected text changes
    let selNotifError = AXObserverAddNotification(
      selObs,
      element,
      kAXSelectedTextChangedNotification as CFString,
      nil)

    if selNotifError == .success {
      // Add to the observer thread's run loop
      if let runLoop = observerRunLoop {
        let runLoopSource = AXObserverGetRunLoopSource(selObs)
        CFRunLoopAddSource(runLoop, runLoopSource, .defaultMode)
      }
      selectionChangeObserver = selObs
    }
  }

  // Store the element
  currentFocusedElement = element
}

// Stop observing value changes
func stopObservingValueChanges() {
  if let obs = valueChangeObserver, let runLoop = observerRunLoop {
    let runLoopSource = AXObserverGetRunLoopSource(obs)
    CFRunLoopRemoveSource(runLoop, runLoopSource, .defaultMode)
  }
  valueChangeObserver = nil

  if let obs = selectionChangeObserver, let runLoop = observerRunLoop {
    let runLoopSource = AXObserverGetRunLoopSource(obs)
    CFRunLoopRemoveSource(runLoop, runLoopSource, .defaultMode)
  }
  selectionChangeObserver = nil

  currentFocusedElement = nil
}

// Callback function for the AXObserver
func focusChangedCallback(
  observer: AXObserver, element: AXUIElement, notification: CFString,
  refcon: UnsafeMutableRawPointer?
) {
  // Resolve to the actual focused element
  let resolvedElement = resolveFocusedElement(element: element)

  // Start observing value changes on the new focused element
  startObservingValueChanges(for: resolvedElement)

  if let info = getFocusedElementInfoDict(element: element) {
    var infoWithType = info
    infoWithType["eventType"] = "focusChanged"
    emitFocusInfo(infoWithType)
  }
}

// Function to observe an app (must be called from the observer thread)
func observeFocusChangesOnThread(for app: NSRunningApplication) {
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
    return
  }

  // Add to the observer thread's run loop
  if let runLoop = observerRunLoop {
    let runLoopSource = AXObserverGetRunLoopSource(obs)
    CFRunLoopAddSource(runLoop, runLoopSource, .defaultMode)
  }

  // Store observer
  observers[pid] = obs
}

/// Emits focus change info via the pipe to Node.js
func emitFocusInfo(_ info: [String: Any]) {
  guard eventPipeFd >= 0,
    let jsonData = try? JSONSerialization.data(withJSONObject: info),
    let jsonString = String(data: jsonData, encoding: .utf8)
  else {
    return
  }

  eventQueue.async {
    pendingEvents.append(jsonString)
    var byte: UInt8 = 1
    _ = write(eventPipeFd, &byte, 1)
  }
}

/// Emits a focus change event for the current system-wide focused element
func emitCurrentFocusedElement() {
  let systemWideElement = AXUIElementCreateSystemWide()
  if let focusedElement: AXUIElement = attributeValue(
    for: kAXFocusedUIElementAttribute as String,
    from: systemWideElement)
  {
    let resolvedElement = resolveFocusedElement(element: focusedElement)

    // Start observing value changes on the initially focused element
    startObservingValueChanges(for: resolvedElement)

    if let info = getFocusedElementInfoDict(element: focusedElement) {
      var infoWithType = info
      infoWithType["eventType"] = "focusChanged"
      emitFocusInfo(infoWithType)
    }
  }
}

/// Emits a focus change event for the frontmost application
func emitFocusForApp(_ app: NSRunningApplication) {
  let pid = app.processIdentifier
  let appElement = AXUIElementCreateApplication(pid)

  // Try to get the focused element within the app
  if let focusedElement: AXUIElement = attributeValue(
    for: kAXFocusedUIElementAttribute as String,
    from: appElement)
  {
    let resolvedElement = resolveFocusedElement(element: focusedElement)

    // Start observing value changes on the focused element
    startObservingValueChanges(for: resolvedElement)

    if let info = getFocusedElementInfoDict(element: focusedElement) {
      var infoWithType = info
      infoWithType["eventType"] = "focusChanged"
      emitFocusInfo(infoWithType)
    }
  } else {
    // If no specific focused element, emit info about the app itself
    if let info = getFocusedElementInfoDict(element: appElement) {
      var infoWithType = info
      infoWithType["eventType"] = "focusChanged"
      emitFocusInfo(infoWithType)
    }
  }
}

// Observer thread entry point
@objc class ObserverThreadRunner: NSObject {
  @objc func run() {
    observerRunLoop = CFRunLoopGetCurrent()

    // Observe ALL currently running applications (not just frontmost)
    let runningApps = NSWorkspace.shared.runningApplications
    for app in runningApps {
      // Only observe regular apps (not background agents, etc.)
      if app.activationPolicy == .regular {
        observeFocusChangesOnThread(for: app)
      }
    }

    // Also emit the current focused element immediately
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
      if let runLoop = observerRunLoop {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
          emitCurrentFocusedElement()
        }
        CFRunLoopWakeUp(runLoop)
      }
    }

    // Register for app activation changes on main thread, but handle on observer thread
    let workspaceCenter = NSWorkspace.shared.notificationCenter

    let activationObserver = workspaceCenter.addObserver(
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

      // Schedule on observer thread's run loop
      if let runLoop = observerRunLoop {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
          // First, make sure we're observing this app
          observeFocusChangesOnThread(for: app)

          // Then emit a focus change event for the newly activated app
          // This ensures we get an event even if the app doesn't fire kAXFocusedUIElementChangedNotification
          emitFocusForApp(app)
        }
        CFRunLoopWakeUp(runLoop)
      }
    }

    // Also observe when new apps launch
    let launchObserver = workspaceCenter.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: nil
    ) { notification in
      guard
        let userInfo = notification.userInfo,
        let app = userInfo[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      else {
        return
      }

      // Only observe regular apps
      guard app.activationPolicy == .regular else {
        return
      }

      // Schedule on observer thread's run loop
      if let runLoop = observerRunLoop {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
          observeFocusChangesOnThread(for: app)
        }
        CFRunLoopWakeUp(runLoop)
      }
    }

    let terminationObserver = workspaceCenter.addObserver(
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
      if let runLoop = observerRunLoop {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
          if let obs = observers.removeValue(forKey: pid) {
            let runLoopSource = AXObserverGetRunLoopSource(obs)
            CFRunLoopRemoveSource(runLoop, runLoopSource, .defaultMode)
          }
        }
        CFRunLoopWakeUp(runLoop)
      }
    }

    notificationObservers = [activationObserver, launchObserver, terminationObserver]

    // Run the run loop until stopped
    while !shouldStopThread {
      CFRunLoopRunInMode(.defaultMode, 1.0, false)
    }

    // Cleanup
    stopObservingValueChanges()

    for (_, obs) in observers {
      let runLoopSource = AXObserverGetRunLoopSource(obs)
      CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .defaultMode)
    }
    observers.removeAll()

    for observer in notificationObservers {
      workspaceCenter.removeObserver(observer)
    }
    notificationObservers.removeAll()

    observerRunLoop = nil
  }
}

// C-Compatible FFI Functions

/// Checks if accessibility permissions are granted.
/// Returns 1 if granted, 0 otherwise.
@_cdecl("accessibility_check_permissions")
public func accessibility_check_permissions() -> Int32 {
  return ensureAccessibilityPermissions() ? 1 : 0
}

/// Gets information about the currently focused element.
/// Returns a JSON string (caller must free with accessibility_free_string).
/// Returns nil if no focused element is found.
@_cdecl("accessibility_get_focused_element_info")
public func accessibility_get_focused_element_info() -> UnsafeMutablePointer<CChar>? {
  guard let info = getFocusedElementInfoDict(element: nil),
    let jsonData = try? JSONSerialization.data(withJSONObject: info),
    let jsonString = String(data: jsonData, encoding: .utf8)
  else {
    return nil
  }

  return jsonString.withCString { cString in
    let length = strlen(cString) + 1
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: length)
    strcpy(buffer, cString)
    return buffer
  }
}

/// Frees a string allocated by the library.
@_cdecl("accessibility_free_string")
public func accessibility_free_string(_ ptr: UnsafeMutablePointer<CChar>?) {
  ptr?.deallocate()
}

/// Sets the file descriptor to write events to.
/// Node.js can watch this fd for readable events.
@_cdecl("accessibility_set_event_fd")
public func accessibility_set_event_fd(_ fd: Int32) {
  eventPipeFd = fd
}

/// Gets the next pending event as a JSON string.
/// Returns nil if no events are pending.
/// Caller must free with accessibility_free_string.
@_cdecl("accessibility_get_next_event")
public func accessibility_get_next_event() -> UnsafeMutablePointer<CChar>? {
  var result: UnsafeMutablePointer<CChar>?

  eventQueue.sync {
    if !pendingEvents.isEmpty {
      let jsonString = pendingEvents.removeFirst()
      result = jsonString.withCString { cString in
        let length = strlen(cString) + 1
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: length)
        strcpy(buffer, cString)
        return buffer
      }
    }
  }

  return result
}

/// Starts observing focus changes in a background thread.
/// Returns 1 on success, 0 on failure.
@_cdecl("accessibility_start_observing_threaded")
public func accessibility_start_observing_threaded() -> Int32 {
  guard !isObserving else {
    return 1  // Already observing
  }

  guard ensureAccessibilityPermissions() else {
    return 0
  }

  shouldStopThread = false

  let runner = ObserverThreadRunner()
  observerThread = Thread(
    target: runner, selector: #selector(ObserverThreadRunner.run), object: nil)
  observerThread?.name = "AccessibilityObserver"
  observerThread?.start()

  isObserving = true
  return 1
}

/// Stops observing focus changes.
/// Returns 1 on success, 0 on failure.
@_cdecl("accessibility_stop_observing_threaded")
public func accessibility_stop_observing_threaded() -> Int32 {
  guard isObserving else {
    return 1  // Already stopped
  }

  // Stop keyboard capture completely when stopping the observer
  stopKeyboardEventTap()

  shouldStopThread = true

  // Wake up the run loop so it can exit
  if let runLoop = observerRunLoop {
    CFRunLoopWakeUp(runLoop)
  }

  // Wait for thread to finish (with timeout)
  var attempts = 0
  while observerThread?.isExecuting == true && attempts < 50 {
    Thread.sleep(forTimeInterval: 0.1)
    attempts += 1
  }

  observerThread = nil
  isObserving = false
  eventPipeFd = -1

  return 1
}

// Keyboard Capture Functions

/// Ensures the keyboard event tap is running (creates it if needed).
/// Returns true on success, false on failure.
func ensureKeyboardEventTapRunning() -> Bool {
  // If event tap already exists, we're good
  if keyboardEventTap != nil {
    return true
  }

  // Check for accessibility permissions (required for event tap)
  guard ensureAccessibilityPermissions() else {
    return false
  }

  // Create an event tap for keyboard events
  // We tap at the session level to intercept before apps receive events
  // Include flagsChanged to detect modifier key presses (like Command)
  let eventMask: CGEventMask =
    (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    | (1 << CGEventType.flagsChanged.rawValue)

  guard
    let eventTap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: eventMask,
      callback: keyboardEventCallback,
      userInfo: nil
    )
  else {
    return false
  }

  keyboardEventTap = eventTap

  // Create a run loop source and add it to the observer thread's run loop
  keyboardRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)

  guard let runLoopSource = keyboardRunLoopSource else {
    keyboardEventTap = nil
    return false
  }

  // Add to the observer run loop if available, otherwise use main run loop
  if let runLoop = observerRunLoop {
    CFRunLoopAddSource(runLoop, runLoopSource, .commonModes)
    keyboardCaptureRunLoop = runLoop
  } else {
    CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    keyboardCaptureRunLoop = CFRunLoopGetMain()
  }

  // Enable the event tap
  CGEvent.tapEnable(tap: eventTap, enable: true)

  return true
}

/// Starts capturing keyboard events globally.
/// When enabled, keyboard events are intercepted and sent to the callback
/// instead of being delivered to the focused application.
/// Returns 1 on success, 0 on failure.
@_cdecl("accessibility_start_keyboard_capture")
public func accessibility_start_keyboard_capture() -> Int32 {
  guard !isKeyboardCaptureEnabled else {
    return 1  // Already capturing
  }

  // Ensure the event tap is running
  guard ensureKeyboardEventTapRunning() else {
    return 0
  }

  isKeyboardCaptureEnabled = true

  return 1
}

/// Stops capturing keyboard events (but keeps the event tap running for double-escape detection).
/// Returns 1 on success, 0 on failure.
@_cdecl("accessibility_stop_keyboard_capture")
public func accessibility_stop_keyboard_capture() -> Int32 {
  guard isKeyboardCaptureEnabled else {
    return 1  // Already stopped
  }

  // Just toggle the flag - keep the event tap running so we can still detect double-escape
  isKeyboardCaptureEnabled = false

  return 1
}

/// Completely stops and removes the keyboard event tap.
/// Call this when shutting down the observer.
func stopKeyboardEventTap() {
  isKeyboardCaptureEnabled = false

  // Disable and remove the event tap
  if let eventTap = keyboardEventTap {
    CGEvent.tapEnable(tap: eventTap, enable: false)

    if let runLoopSource = keyboardRunLoopSource, let runLoop = keyboardCaptureRunLoop {
      CFRunLoopRemoveSource(runLoop, runLoopSource, .commonModes)
    }
  }

  keyboardEventTap = nil
  keyboardRunLoopSource = nil
  keyboardCaptureRunLoop = nil
}

/// Checks if keyboard capture is currently enabled.
/// Returns 1 if enabled, 0 otherwise.
@_cdecl("accessibility_is_keyboard_capture_enabled")
public func accessibility_is_keyboard_capture_enabled() -> Int32 {
  return isKeyboardCaptureEnabled ? 1 : 0
}

/// Sets the text value of the currently focused text input element.
/// Returns:
///   1 on success
///  -1 if text parameter is null
///  -2 if no focused element found
///  -3 if element is not text-editable (role check failed)
///  -4 if value attribute is not settable
///  -5 if setting the value failed (with error code in lower bits)
@_cdecl("accessibility_set_focused_element_text")
public func accessibility_set_focused_element_text(_ text: UnsafePointer<CChar>?) -> Int32 {
  guard let text = text else {
    return -1
  }

  let textString = String(cString: text)

  // Try to get the focused element - first from system-wide query, then fall back to tracked element
  var targetElement: AXUIElement?

  // Try system-wide focused element first
  let systemWideElement = AXUIElementCreateSystemWide()
  if let focusedElement: AXUIElement = attributeValue(
    for: kAXFocusedUIElementAttribute as String,
    from: systemWideElement)
  {
    targetElement = resolveFocusedElement(element: focusedElement)
  }

  // Fall back to the tracked focused element from the observer
  if targetElement == nil, let tracked = currentFocusedElement {
    targetElement = tracked
  }

  guard let element = targetElement else {
    return -2
  }

  // Check if this element is text-editable
  let role: String = attributeValue(for: kAXRoleAttribute as String, from: element) ?? ""
  let isEditable =
    textEditableRoles.contains(role)
    || (attributeValue(for: "AXEditable" as String, from: element) as Bool? ?? false)

  guard isEditable else {
    return -3
  }

  // Check if the value attribute is settable
  var isSettable: DarwinBoolean = false
  let settableError = AXUIElementIsAttributeSettable(
    element,
    kAXValueAttribute as CFString,
    &isSettable)

  guard settableError == .success, isSettable.boolValue else {
    return -4
  }

  // Set the value
  let setError = AXUIElementSetAttributeValue(
    element,
    kAXValueAttribute as CFString,
    textString as CFTypeRef)

  if setError == .success {
    return 1
  } else {
    // Return negative value with error code
    return -100 - Int32(setError.rawValue)
  }
}

/// Sets the selected text range (cursor position) of the currently focused text input element.
/// If length is 0, this just sets the cursor position.
/// Returns:
///   1 on success
///  -1 if no focused element found
///  -2 if element is not text-editable
///  -3 if selected text range attribute is not settable
///  -4 if setting the range failed
@_cdecl("accessibility_set_focused_element_selected_text_range")
public func accessibility_set_focused_element_selected_text_range(
  _ location: Int32, _ length: Int32
) -> Int32 {
  // Try to get the focused element
  var targetElement: AXUIElement?

  let systemWideElement = AXUIElementCreateSystemWide()
  if let focusedElement: AXUIElement = attributeValue(
    for: kAXFocusedUIElementAttribute as String,
    from: systemWideElement)
  {
    targetElement = resolveFocusedElement(element: focusedElement)
  }

  if targetElement == nil, let tracked = currentFocusedElement {
    targetElement = tracked
  }

  guard let element = targetElement else {
    return -1
  }

  // Check if this element is text-editable
  let role: String = attributeValue(for: kAXRoleAttribute as String, from: element) ?? ""
  let isEditable =
    textEditableRoles.contains(role)
    || (attributeValue(for: "AXEditable" as String, from: element) as Bool? ?? false)

  guard isEditable else {
    return -2
  }

  // Check if the selected text range attribute is settable
  var isSettable: DarwinBoolean = false
  let settableError = AXUIElementIsAttributeSettable(
    element,
    kAXSelectedTextRangeAttribute as CFString,
    &isSettable)

  guard settableError == .success, isSettable.boolValue else {
    return -3
  }

  // Create a CFRange and wrap it in an AXValue
  var range = CFRange(location: Int(location), length: Int(length))
  guard let rangeValue = AXValueCreate(.cfRange, &range) else {
    return -4
  }

  // Set the selected text range
  let setError = AXUIElementSetAttributeValue(
    element,
    kAXSelectedTextRangeAttribute as CFString,
    rangeValue)

  if setError == .success {
    return 1
  } else {
    return -100 - Int32(setError.rawValue)
  }
}
