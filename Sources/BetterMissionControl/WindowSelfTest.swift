import AppKit

/// Checks the window actions against real windows, end to end.
///
///     BMC_SELFTEST=windows .build/debug/BetterMissionControl
///
/// Starts a second copy of this binary that opens a few awkward windows, and
/// restricts the overview to that copy — so nothing here can close, quit or
/// rearrange anything belonging to the user. Exits non-zero on any failure.
@MainActor
enum WindowSelfTest {
    static let helperMode = "windows-helper"

    private static var failures = 0

    private static func check(_ passed: Bool, _ what: String) {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL"): \(what)")
    }

    private static func pause(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// Polls rather than sleeping a fixed time, so a slow machine doesn't fail.
    private static func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            await pause(50)
        }
        return condition()
    }

    static func run() async -> Never {
        guard PermissionsManager.allGranted else {
            print("FAIL: needs Screen Recording and Accessibility")
            exit(1)
        }
        let helper = Process()
        helper.executableURL = Bundle.main.executableURL
        helper.environment = ProcessInfo.processInfo.environment
            .merging(["BMC_SELFTEST": helperMode]) { $1 }
        do { try helper.run() } catch { print("FAIL: \(error)"); exit(1) }
        let pid = helper.processIdentifier

        DockVisibility.isEnabled = false
        WindowEnumerator.restrictedToPID = pid
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("bmc-selftest-\(pid)", isDirectory: true)
        let model = OverviewModel(layoutStore: LayoutStore(directory: scratch))
        let overlay = OverlayController(model: model)

        func finish() -> Never {
            overlay.hide()
            // It refuses polite requests by design.
            helper.terminate()
            try? FileManager.default.removeItem(at: scratch)
            print(failures == 0 ? "RESULT: all passed" : "RESULT: \(failures) failed")
            exit(failures == 0 ? 0 : 1)
        }
        func tile(_ title: String) -> ManagedWindow? { model.windows.first { $0.title == title } }

        await pause(1500)
        overlay.show()
        guard await wait(5, until: { model.windows.count == 4 }) else {
            check(false, "overview lists the helper's 4 windows (got \(model.windows.map(\.title)))")
            finish()
        }

        // The quick list puts the tiles up; if the full one then disagreed,
        // they'd move or change just after opening.
        let quick = WindowEnumerator.quickWindows() ?? []
        let full = (try? await WindowEnumerator.snapshot())?.windows ?? []
        check(!quick.isEmpty && quick == full && quick.map(\.layoutKey) == full.map(\.layoutKey)
              && quick.map(\.frame) == full.map(\.frame), "both window lists agree")

        check(await wait(5, until: { model.windows.allSatisfy { $0.thumbnail != nil } }), "every tile gets a picture")

        // Dismissed mid-drag, the next session has to load.
        model.beginDrag(model.windows[0])
        overlay.hide()
        overlay.show()
        // No waiting on captures: the tiles are there when show() returns.
        check(model.state == .ready && model.windows.count == 4, "tiles are up immediately")
        check(model.windows.contains { $0.thumbnail != nil }, "with last time's pictures")
        check(await wait(5, until: { model.state == .ready && model.windows.count == 4 }),
              "reopens after being dismissed mid-drag")

        // Identical windows: refuse rather than guess.
        if let twin = tile("Twin") {
            model.close(twin)
            await pause(700)
            check(model.windows.filter { $0.title == "Twin" }.count == 2, "neither identical window is closed")
            check(model.actionMessage?.contains("identical") == true, "and it says why")
        } else { check(false, "found the identical windows") }

        // A window that won't close keeps its tile, in place.
        if let stubborn = tile("Stubborn") {
            model.close(stubborn)
            check(await wait(3, until: { model.actionMessage?.contains("unsaved work") == true }),
                  "says so when a window doesn't close")
            check(tile("Stubborn")?.normalizedCenter == stubborn.normalizedCenter, "and its tile hasn't moved")
        } else { check(false, "found the stubborn window") }

        // One that will, goes — and only once it has.
        if let plain = tile("Plain") {
            model.close(plain)
            check(tile("Plain") != nil, "tile stays until the window has closed")
            check(await wait(1.5, until: { tile("Plain") == nil }), "then goes")
            check(!WindowEnumerator.isOnScreen(plain.id), "and the window really is closed")
        } else { check(false, "found the plain window") }

        // An app that declines to quit keeps its tiles.
        if let any = model.windows.first {
            let before = model.windows.count
            model.quitApp(of: any)
            check(await wait(4, until: { model.actionMessage?.contains("quit") == true }),
                  "says so when an app doesn't quit")
            check(model.windows.count == before && helper.isRunning, "and its tiles are still there")
        }

        // Focus going elsewhere takes the overlay down.
        if await wait(1, until: { NSApp.isActive }) {
            NSRunningApplication(processIdentifier: pid)?.activate()
            check(await wait(2, until: { !overlay.isVisible }), "steps aside when another app takes focus")
        } else { check(false, "overview took focus") }

        finish()
    }

    // MARK: - The other copy

    private final class Refuser: NSObject, NSWindowDelegate, NSApplicationDelegate {
        func windowShouldClose(_ sender: NSWindow) -> Bool { false }
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateCancel }
    }

    static func runHelper() async -> Never {
        NSApp.setActivationPolicy(.regular)
        let refuser = Refuser()
        NSApp.delegate = refuser
        let screen = WindowEnumerator.screenUnderCursor().visibleFrame
        var windows: [NSWindow] = []
        for (title, x) in [("Twin", 40), ("Twin", 40), ("Stubborn", 420), ("Plain", 800)] {
            let window = NSWindow(
                contentRect: NSRect(x: screen.minX + CGFloat(x), y: screen.minY + 200, width: 340, height: 240),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
            )
            window.title = title
            window.isReleasedWhenClosed = false
            if title == "Stubborn" { window.delegate = refuser }
            window.orderFrontRegardless()
            windows.append(window)
        }
        // A limit, in case the copy that started this one dies first.
        try? await Task.sleep(for: .seconds(40))
        _ = windows
        exit(0)
    }
}
