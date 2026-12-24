import AppKit
import Carbon.HIToolbox
import CoreGraphics
import os

/// Takes the F3 / Mission Control key for this app.
///
/// The route was found by measurement, not assumption. Unticking "Mission
/// Control" in Keyboard Shortcuts does nothing to F3 — that setting governs the
/// key *combination* (⌘↑ or ⌃↑), while the function-row key is wired to Mission
/// Control further down the stack. The `keys` probe showed what actually
/// happens: pressing F3 emits a plain key event with virtual code 160, and it
/// is visible at a HID tap — which sits *before* the WindowServer.
///
/// That last part is what makes this work. A tap placed before the WindowServer
/// can swallow the event, so macOS never gets to act on it: Mission Control
/// doesn't open, and nothing in System Settings has to change. The media keys
/// keep working exactly as they did.
///
/// It needs Accessibility (already required) and no other permission.
@MainActor
final class MissionControlKeyTap {
    static let shared = MissionControlKeyTap()
    private init() {}

    private(set) var isRunning = false
    private(set) var lastError: String?

    @discardableResult
    func start(onPress: @escaping () -> Void) -> Bool {
        guard !isRunning else { return true }
        lastError = nil

        guard AXIsProcessTrusted() else {
            lastError = "Accessibility permission is needed to take over the F3 key"
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

        // `.cghidEventTap` is the whole point: a session tap sits after the
        // WindowServer, where consuming the event would be too late to stop
        // Mission Control. `.defaultTap` (not `.listenOnly`) is what allows
        // the event to be swallowed at all.
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: missionControlKeyCallback,
            userInfo: nil
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            lastError = "Couldn't place a keyboard tap — check Accessibility permission"
            return false
        }

        tapState.withLockUnchecked {
            $0 = TapState(port: tap, filter: MissionControlKeyFilter(), onPress: onPress)
        }
        thread = TapThread(source: source)
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
        return true
    }

    func stop() {
        guard isRunning else { return }
        let port = tapState.withLockUnchecked { state in
            defer { state = TapState() }
            return state.port
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        thread?.stop()
        thread = nil
        isRunning = false
    }

    private var thread: TapThread?
}

/// Runs the tap away from the main thread.
///
/// Every keystroke on the Mac waits for this tap's answer. On the main thread
/// that meant typing in *any* app stalled whenever this one was busy — waiting
/// on an unresponsive app's windows, or on the Dock.
private final class TapThread: @unchecked Sendable {
    private var runLoop: CFRunLoop?

    init(source: CFRunLoopSource) {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, source, .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Mission Control key tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    func stop() {
        guard let runLoop else { return }
        CFRunLoopStop(runLoop)
    }
}

// MARK: - Deciding what to do with a keystroke

/// Tells F3 on its own from everything else. Separate from the tap so it can be
/// checked without pressing keys.
struct MissionControlKeyFilter {
    enum Verdict: Equatable {
        case passThrough
        case swallow
        case swallowAndOpen
    }

    /// Virtual key codes the F3 key produces.
    ///
    /// 160 is what it emits in its normal media-key role, measured with the
    /// `keys` probe. 99 (`kVK_F3`) is what the same key sends when "use F1, F2,
    /// etc. as standard function keys" is switched on, so accepting both means
    /// the feature works whichever way that setting is left.
    private static let keyCodes: Set<Int64> = [160, Int64(kVK_F3)]

    /// True between a press that was taken and its release.
    private var isHeld = false

    mutating func verdict(isDown: Bool, keyCode: Int64, isRepeat: Bool, flags: CGEventFlags) -> Verdict {
        guard Self.keyCodes.contains(keyCode) else { return .passThrough }

        guard isDown else {
            // The release goes the way the press did, so nothing downstream
            // sees a stray half of a keystroke.
            defer { isHeld = false }
            return isHeld ? .swallow : .passThrough
        }
        // Holding the key down is still one press.
        if isRepeat { return isHeld ? .swallow : .passThrough }

        // ⌃F3, ⌘F3 and the like are other shortcuts, and not ours to take.
        // Fn doesn't count: it's how F3 is typed on some keyboards.
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        guard flags.isDisjoint(with: modifiers) else { return .passThrough }

        isHeld = true
        return .swallowAndOpen
    }
}

// MARK: - Tap plumbing
//
// At file scope because the tap callback is a C function pointer and can't
// capture context.

/// Shared between the main thread and the tap's own, hence the lock.
private struct TapState: @unchecked Sendable {
    var port: CFMachPort?
    var filter = MissionControlKeyFilter()
    var onPress: (() -> Void)?
}

private let tapState = OSAllocatedUnfairLock(uncheckedState: TapState())

private func missionControlKeyCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // macOS switches a tap off if it ever blocks for too long. Turning it back
    // on keeps the key working rather than silently dying after a hiccup.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let port = tapState.withLockUnchecked { $0.port }
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
        return Unmanaged.passUnretained(event)
    }

    let (verdict, onPress) = tapState.withLockUnchecked { state in
        (state.filter.verdict(
            isDown: type == .keyDown,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            flags: event.flags
        ), state.onPress)
    }

    switch verdict {
    case .passThrough:
        return Unmanaged.passUnretained(event)
    case .swallow:
        return nil
    case .swallowAndOpen:
        if let onPress { DispatchQueue.main.async(execute: onPress) }
        return nil
    }
}
