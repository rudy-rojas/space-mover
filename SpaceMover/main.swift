//
//  main.swift
//  SpaceMover
//
//  Faceless background agent that moves the focused window to the previous
//  or next macOS Space when the user presses ⌃⇧⌥⌘ ← or ⌃⇧⌥⌘ →.
//
//  Strategy: macOS does not expose a public API to move a window between
//  Spaces. The reliable, Apple-sanctioned mechanism is the same one a user
//  performs by hand: grab a window by its title bar (mouse-down), invoke
//  the system Space-switch shortcut (⌃← / ⌃→), wait for the animation,
//  then release the mouse. The dragged window follows.
//
//  Requirements:
//    - The system Mission Control shortcut "Move left/right a space"
//      (⌃← / ⌃→) must remain enabled (default on macOS Sequoia).
//    - The binary must hold Accessibility permission (System Settings →
//      Privacy & Security → Accessibility).
//

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - Configuration

/// The exact modifier combination required to trigger our action.
/// Control + Shift + Option + Command, all four held simultaneously.
private let kRequiredModifiers: CGEventFlags =
    [.maskControl, .maskShift, .maskAlternate, .maskCommand]

/// Bit-mask used to discard unrelated flag bits (caps lock, fn, numeric pad,
/// etc.) before comparing against `kRequiredModifiers`.
private let kModifierMask: CGEventFlags =
    [.maskControl, .maskShift, .maskAlternate, .maskCommand]

/// Virtual key codes for the arrow keys (defined in HIToolbox/Events.h).
private let kKeyCodeLeft:  CGKeyCode = 0x7B   // 123
private let kKeyCodeRight: CGKeyCode = 0x7C   // 124

private enum MoveDirection {
    case left
    case right

    var arrowKeyCode: CGKeyCode {
        switch self {
        case .left:  return kKeyCodeLeft
        case .right: return kKeyCodeRight
        }
    }

    var label: String {
        switch self {
        case .left:  return "←"
        case .right: return "→"
        }
    }
}

// MARK: - Logging

/// Lightweight stdout logger. launchd captures stdout via StandardOutPath in
/// the .plist, so this becomes the agent's persistent log.
private func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardOutput.write(Data("[\(stamp)] \(message)\n".utf8))
}

// MARK: - Accessibility permission

/// Triggers the system Accessibility prompt on first launch and blocks
/// until permission is granted.
///
/// Once AXIsProcessTrusted() returns false in a process, macOS may cache
/// that result for the lifetime of the process — even after the user
/// toggles the entry on. We sidestep the cache by `exit(0)`-ing on
/// transition; launchd's KeepAlive then respawns us, and the fresh
/// process sees the up-to-date trust state on its very first check.
private func waitForAccessibilityPermission() {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)

    if AXIsProcessTrusted() { return }   // Fresh process, already trusted.

    log("Accessibility permission missing. Open System Settings → "
        + "Privacy & Security → Accessibility and add this exact binary:")
    log("    \(currentExecutablePath())")
    log("Polling every 3s; will exit and let launchd respawn me on grant.")

    var ticks = 0
    while !AXIsProcessTrusted() {
        sleep(3)
        ticks += 1
        if ticks % 10 == 0 {
            log("Still waiting for Accessibility permission "
                + "(\(ticks * 3)s elapsed). Binary: \(currentExecutablePath())")
        }
    }
    log("Accessibility granted — exiting so launchd respawns a clean process.")
    exit(0)
}

/// Resolves the on-disk path of *this* executable (not argv[0], which can
/// be a relative or symlinked invocation). TCC uses this exact path /
/// cdhash to track the Accessibility grant — log it so the user can verify
/// they're toggling the right entry in System Settings.
private func currentExecutablePath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&buf, &size) == 0 else {
        return CommandLine.arguments.first ?? "<unknown>"
    }
    return String(cString: buf)
}

// MARK: - Active window discovery (via Accessibility API)

private struct ActiveWindow {
    let element: AXUIElement
    let frame: CGRect
}

/// Returns the focused window of the currently frontmost application.
///
/// Uses NSWorkspace to identify the frontmost app's PID (more reliable
/// than kAXFocusedApplicationAttribute on the system-wide element, which
/// can return nil for a wide range of reasons), then queries that app's
/// AXUIElement directly.
private func currentActiveWindow() -> ActiveWindow? {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else {
        log("No frontmostApplication reported by NSWorkspace.")
        return nil
    }

    let pid = frontApp.processIdentifier
    let appName = frontApp.localizedName ?? "unknown"
    let appElement = AXUIElementCreateApplication(pid)

    var focusedWinRef: AnyObject?
    let winErr = AXUIElementCopyAttributeValue(appElement,
                                               kAXFocusedWindowAttribute as CFString,
                                               &focusedWinRef)
    guard winErr == .success, let winValue = focusedWinRef else {
        // Common cases: app has no window focused (e.g., menu bar app),
        // or the frontmost app refuses AX inspection (rare; usually only
        // if it explicitly opts out, like some sandboxed AppStore apps).
        log("AXFocusedWindow on \(appName) (pid \(pid)) failed: AXError \(winErr.rawValue)")
        return nil
    }
    let winElement = winValue as! AXUIElement

    var posRef: AnyObject?
    var sizeRef: AnyObject?
    let posErr  = AXUIElementCopyAttributeValue(winElement,
                                                kAXPositionAttribute as CFString, &posRef)
    let sizeErr = AXUIElementCopyAttributeValue(winElement,
                                                kAXSizeAttribute as CFString, &sizeRef)
    guard posErr == .success, sizeErr == .success,
          let pv = posRef, let sv = sizeRef
    else {
        log("AX position/size on \(appName) failed: pos=\(posErr.rawValue) size=\(sizeErr.rawValue)")
        return nil
    }

    var origin = CGPoint.zero
    var size   = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &origin)
    AXValueGetValue(sv as! AXValue, .cgSize,  &size)

    // AX coordinates and CGEvent coordinates share the same convention:
    // origin at the top-left of the main display. No conversion needed.
    return ActiveWindow(element: winElement,
                        frame:   CGRect(origin: origin, size: size))
}

// MARK: - Window mover (the core mechanic)

private final class WindowMover {

    /// Vertical offset from the top of the window. The first few px of
    /// the title bar are reserved as a drag handle by macOS itself,
    /// regardless of what the app draws below (custom title bars in
    /// VSCode, Chrome, Slack, etc. respect this strip). 4 px sits safely
    /// inside it and avoids landing on any title-bar widget.
    private static let titleBarYOffset: CGFloat = 4.0

    /// Hold time after issuing ⌃Arrow, in microseconds. Sequoia's
    /// Space-switch animation is ~600ms; we add headroom.
    private static let animationHoldMicros: UInt32 = 800_000

    /// Serial queue so concurrent hotkey presses are processed one at a
    /// time. Background queue keeps the main runloop free for the event tap.
    private let queue = DispatchQueue(label: "com.user.spacemover.move",
                                      qos:   .userInteractive)

    func move(direction: MoveDirection) {
        queue.async { [weak self] in
            self?.performMove(direction: direction)
        }
    }

    private func performMove(direction: MoveDirection) {
        guard let win = currentActiveWindow() else {
            log("No focused window to move.")
            return
        }

        // A zero-size or off-screen window means full-screen / minimized /
        // some special panel. Bail rather than producing gibberish input.
        guard win.frame.width > 1, win.frame.height > 1 else {
            log("Active window has no usable frame; ignoring.")
            return
        }

        let grab = CGPoint(x: win.frame.midX,
                           y: win.frame.minY + Self.titleBarYOffset)
        let originalOrigin = win.frame.origin

        // Remember the user's cursor location so we can put it back.
        let originalCursor = CGEvent(source: nil)?.location ?? grab

        // A private event source isolates our synthesized events from the
        // user's real keyboard/mouse state, so other event taps don't
        // confuse our injections with hardware input.
        guard let src = CGEventSource(stateID: .privateState) else {
            log("Could not allocate CGEventSource.")
            return
        }
        // Helps the OS coalesce our injected events sensibly.
        src.localEventsSuppressionInterval = 0.0

        log("Moving focused window \(direction.label) — grab at \(grab)")

        postMouse(.mouseMoved,      at: grab,                  source: src); usleep(15_000)
        postMouse(.leftMouseDown,   at: grab,                  source: src); usleep(40_000)

        // A 1px drag converts the click into a real drag-gesture, which is
        // what macOS needs to attach the window to the cursor for the
        // upcoming Space transition. Without this, some apps treat the
        // mouse-down as a plain click and the window doesn't follow.
        let dragPoint = CGPoint(x: grab.x + 1, y: grab.y)
        postMouse(.leftMouseDragged, at: dragPoint,            source: src); usleep(40_000)

        sendCtrlArrow(direction: direction, source: src)

        usleep(Self.animationHoldMicros)

        postMouse(.leftMouseUp,     at: dragPoint,             source: src); usleep(20_000)

        // Restore the cursor.
        postMouse(.mouseMoved,      at: originalCursor,        source: src)

        // Snap the window back to its original origin via AX. On a
        // successful Space switch this is a no-op (the window kept its
        // origin in the new Space). On a failed switch — no adjacent
        // Space, or a window that can't move between Spaces like a
        // fullscreen one — this undoes the few-pixel drift caused by the
        // synthesized drag, matching the native behavior where pressing
        // ⌃← on the leftmost Space leaves the window untouched.
        restorePosition(of: win.element, to: originalOrigin)
    }

    private func restorePosition(of window: AXUIElement, to origin: CGPoint) {
        var pt = origin
        guard let value = AXValueCreate(.cgPoint, &pt) else { return }
        AXUIElementSetAttributeValue(window,
                                     kAXPositionAttribute as CFString,
                                     value)
    }

    private func postMouse(_ type: CGEventType,
                           at location: CGPoint,
                           source: CGEventSource) {
        let event = CGEvent(mouseEventSource: source,
                            mouseType:        type,
                            mouseCursorPosition: location,
                            mouseButton:      .left)
        event?.post(tap: .cghidEventTap)
    }

    /// Synthesizes ⌃← or ⌃→ — the system Mission Control "Move left/right
    /// a space" shortcut. The flags are forced to *only* Control so the OS
    /// recognizes it as that shortcut even though the user is still
    /// physically holding ⇧⌥⌘.
    private func sendCtrlArrow(direction: MoveDirection,
                               source src: CGEventSource) {
        let key = direction.arrowKeyCode
        guard
            let down = CGEvent(keyboardEventSource: src,
                               virtualKey: key, keyDown: true),
            let up   = CGEvent(keyboardEventSource: src,
                               virtualKey: key, keyDown: false)
        else { return }

        down.flags = .maskControl
        up.flags   = .maskControl

        down.post(tap: .cghidEventTap)
        usleep(15_000)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Hotkey capture (CGEventTap)

private final class HotkeyManager {

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let mover = WindowMover()

    func start() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)

        // Pass `self` to the C callback. Unretained is fine: HotkeyManager
        // lives for the entire process lifetime.
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap:               .cgSessionEventTap,
            place:             .headInsertEventTap,
            options:           .defaultTap,            // active tap; we may swallow events
            eventsOfInterest:  mask,
            callback:          HotkeyManager.tapCallback,
            userInfo:          selfPtr
        ) else {
            log("Failed to create CGEventTap. Accessibility permission missing or revoked.")
            exit(EXIT_FAILURE)
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap      = tap
        self.runLoopSource = src

        log("Hotkey listener active. Press ⌃⇧⌥⌘ ←/→ to move the focused window.")
    }

    /// C-style event-tap callback. Runs on the runloop thread it was
    /// registered with (here: the main thread).
    private static let tapCallback: CGEventTapCallBack = { _, type, event, refcon in

        // The OS disables our tap if it takes too long or if the system
        // detects too much synthetic input. Re-enable and pass the event
        // through unchanged.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let refcon = refcon {
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                if let tap = mgr.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                    log("Event tap was auto-disabled by macOS; re-enabled.")
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let flags   = event.flags.intersection(kModifierMask)

        guard flags == kRequiredModifiers else {
            return Unmanaged.passUnretained(event)
        }

        let direction: MoveDirection
        switch keyCode {
        case kKeyCodeLeft:  direction = .left
        case kKeyCodeRight: direction = .right
        default:
            return Unmanaged.passUnretained(event)
        }

        // Our hotkey. Dispatch the move asynchronously so we don't block
        // the event-tap thread, then suppress the original keystroke by
        // returning nil — the focused app never sees ⌃⇧⌥⌘ Arrow.
        if let refcon = refcon {
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            mgr.mover.move(direction: direction)
        }
        return nil
    }
}

// MARK: - LaunchAgent self-install

private let kLaunchAgentLabel = "com.user.spacemover"

/// True when the process is running under launchd as *our* service —
/// not just any launchd-spawned descendant. Terminal itself is a
/// LaunchAgent (`com.apple.Terminal`), so all its child processes
/// inherit `XPC_SERVICE_NAME=com.apple.Terminal`. A naive non-nil check
/// would therefore return true for binaries launched from the shell.
/// Compare against our own Label to detect only the case where launchd
/// spawned us as the SpaceMover service.
private func runningUnderLaunchd() -> Bool {
    return ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == kLaunchAgentLabel
}

/// First-run path (double-click from Finder): write the LaunchAgent
/// plist pointing at the currently running .app and hand off control to
/// launchd. Idempotent — safe to call on every standalone launch.
private func bootstrapLaunchAgentAndExit() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let agentDir = "\(home)/Library/LaunchAgents"
    let plistPath = "\(agentDir)/\(kLaunchAgentLabel).plist"
    let exe = currentExecutablePath()

    try? FileManager.default.createDirectory(atPath: agentDir,
                                             withIntermediateDirectories: true)

    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>\(kLaunchAgentLabel)</string>
        <key>ProgramArguments</key>
        <array>
            <string>\(exe)</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <true/>
        <key>ThrottleInterval</key>
        <integer>10</integer>
        <key>ProcessType</key>
        <string>Interactive</string>
        <key>StandardOutPath</key>
        <string>/tmp/spacemover.log</string>
        <key>StandardErrorPath</key>
        <string>/tmp/spacemover.log</string>
    </dict>
    </plist>
    """

    do {
        try plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
        log("Wrote LaunchAgent: \(plistPath) → \(exe)")
    } catch {
        log("Failed to write LaunchAgent plist: \(error). Continuing anyway.")
    }

    // `load -w` is a no-op if already loaded; `kickstart -k` then forces
    // launchd to (re)spawn the agent so the just-written path is what
    // ends up running.
    runLaunchctl(["load", "-w", plistPath])
    runLaunchctl(["kickstart", "-k", "gui/\(getuid())/\(kLaunchAgentLabel)"])
}

private func runLaunchctl(_ args: [String]) {
    let task = Process()
    task.launchPath = "/bin/launchctl"
    task.arguments = args
    do {
        try task.run()
        task.waitUntilExit()
        log("launchctl \(args.joined(separator: " ")) → exit \(task.terminationStatus)")
    } catch {
        log("launchctl \(args.joined(separator: " ")) failed: \(error)")
    }
}

// MARK: - Bootstrap

log("SpaceMover starting (pid \(getpid()), exe \(currentExecutablePath()))")

if !runningUnderLaunchd() {
    // First run, or user double-clicked the .app. Trigger the
    // Accessibility prompt now (more reliable from a Finder-launched
    // process than from a launchd-managed one), register ourselves as
    // a LaunchAgent, then exit so the launchd-spawned copy is the
    // single instance going forward.
    log("Standalone launch detected — installing LaunchAgent and handing off.")
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    bootstrapLaunchAgentAndExit()
    log("Exiting standalone instance; launchd is now in charge.")
    exit(0)
}

waitForAccessibilityPermission()

private let hotkeys = HotkeyManager()
hotkeys.start()

// Drive the main runloop forever. CFRunLoopRun never returns under normal
// operation; launchd's KeepAlive will respawn us if we ever do exit.
CFRunLoopRun()
