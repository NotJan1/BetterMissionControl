import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import ImageIO
import ScreenCaptureKit

/// Headless exercise of the real enumeration and action code paths.
///
/// There's no Xcode on this machine and therefore no test target, so this runs
/// the actual `WindowEnumerator` and `WindowActions` in-process and reports
/// what happened:
///
///     BMC_SELFTEST=close BMC_SELFTEST_APP=TextEdit \
///       dist/BetterMissionControl.app/Contents/MacOS/BetterMissionControl
@MainActor
enum SelfTest {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["BMC_SELFTEST"] != nil
    }

    static func run() async -> Never {
        let env = ProcessInfo.processInfo.environment
        let mode = env["BMC_SELFTEST"] ?? "list"
        let targetApp = env["BMC_SELFTEST_APP"]

        // Real windows of its own, so none of the user's are touched.
        if mode == "windows" { await WindowSelfTest.run() }
        if mode == WindowSelfTest.helperMode { await WindowSelfTest.runHelper() }

        log("accessibility=\(AXIsProcessTrusted()) screenRecording=\(CGPreflightScreenCaptureAccess())")

        guard let snapshot = try? await WindowEnumerator.snapshot() else {
            log("FAIL: WindowEnumerator.snapshot() threw")
            exit(1)
        }
        log("enumerated \(snapshot.windows.count) window(s)")
        for window in snapshot.windows {
            log("  id=\(window.id) app='\(window.appName)' title='\(window.title)' frame=\(shortFrame(window.frame))")
        }

        // Non-destructive: report what matching would decide for every window.
        if mode == "match" {
            for window in snapshot.windows {
                log("\(window.appName) '\(window.title)' -> \(WindowActions.debugMatchDescription(for: window))")
            }
            exit(0)
        }

        // Drives the real overlay and pushes a synthetic Cmd-W through the
        // real key handler, which is the part a headless action test misses.
        if mode == "key" {
            guard let targetApp else { log("FAIL: set BMC_SELFTEST_APP"); exit(1) }
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            let model = controller.debugModel
            log("overlay windows=\(model.windows.count)")
            guard let target = model.windows.first(where: { $0.appName == targetApp }) else {
                log("FAIL: no window for '\(targetApp)' in overlay"); exit(1)
            }
            model.selectedID = target.id
            log("selected id=\(target.id) '\(target.title)'")

            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, characters: "w", charactersIgnoringModifiers: "w",
                isARepeat: false, keyCode: 13
            ) else { log("FAIL: could not build event"); exit(1) }

            log("event: mods=\(event.modifierFlags.rawValue) chars='\(event.charactersIgnoringModifiers ?? "")' keyCode=\(event.keyCode)")
            let handled = controller.debugHandleKey(event)
            log("handler returned handled=\(handled)")

            try? await Task.sleep(for: .milliseconds(1200))
            log("overlay now has \(model.windows.count) window(s)")
            if let after = try? await WindowEnumerator.snapshot() {
                let stillOpen = after.windows.contains { $0.id == target.id }
                log(stillOpen ? "RESULT: window STILL OPEN" : "RESULT: window closed")
                if let idx = model.windows.firstIndex(where: { $0.id == target.id }) {
                    log("RESULT: tile still present at index \(idx) of \(model.windows.count)")
                }
            }
            exit(0)
        }

        // Does the overlay actually take keyboard focus? If the panel never
        // becomes key, the local monitor never sees a keystroke.
        if mode == "focus" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            log("NSApp.isActive=\(NSApp.isActive)")
            for window in NSApp.windows where window is OverlayPanel {
                log("panel visible=\(window.isVisible) key=\(window.isKeyWindow) main=\(window.isMainWindow) level=\(window.level.rawValue)")
                log("panel canBecomeKey=\(window.canBecomeKey) acceptsFirstResponder=\(window.contentView?.acceptsFirstResponder ?? false)")
            }
            log("NSApp.keyWindow=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")")

            // The Dock has to end up above the overlay, or an auto-hiding Dock
            // reveals itself behind it and may as well not have appeared.
            log("dock level=\(CGWindowLevelForKey(.dockWindow)) menuBar level=\(CGWindowLevelForKey(.mainMenuWindow))")
            let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            var overlayLayer: Int?
            var dockLayer: Int?
            for entry in onScreen {
                let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
                let layer = entry[kCGWindowLayer as String] as? Int ?? -999
                if owner.contains("Better Mission"), overlayLayer == nil { overlayLayer = layer }
                if owner == "Dock", dockLayer == nil || layer > (dockLayer ?? -999) { dockLayer = layer }
            }
            log("overlay window layer=\(overlayLayer.map(String.init) ?? "not found"), Dock layer=\(dockLayer.map(String.init) ?? "not found")")
            if let overlayLayer, let dockLayer {
                log(dockLayer > overlayLayer
                    ? "RESULT: Dock draws above the overlay"
                    : "RESULT: Dock is BEHIND the overlay")
            }
            exit(0)
        }

        // Free-form positioning: drag a tile, then confirm the exact position
        // was kept and written to disk.
        if mode == "drag" {
            guard let targetApp else { log("FAIL: set BMC_SELFTEST_APP"); exit(1) }
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            let model = controller.debugModel
            let size = model.overlaySize
            log("overlay size=\(Int(size.width))x\(Int(size.height)) windows=\(model.windows.count)")
            for window in model.windows {
                log("  '\(window.appName)' center=\(describe(window.normalizedCenter))")
            }
            guard let target = model.windows.first(where: { $0.appName == targetApp }) else {
                log("FAIL: no window for '\(targetApp)'"); exit(1)
            }
            let before = target.normalizedCenter
            log("dragging '\(target.appName)' from \(describe(before))")

            model.beginDrag(target)
            model.updateDrag(target, translation: CGSize(width: -260, height: 180), in: size)
            model.endDrag()

            let after = model.windows.first { $0.id == target.id }?.normalizedCenter
            log("after drag center=\(describe(after))")
            log(before == after ? "RESULT: position UNCHANGED (drag failed)" : "RESULT: position moved")

            // A grid would have snapped to a column; a free canvas should not.
            if let after {
                let automatic = OverlayLayout.automaticCenters(for: model.windows, metrics: model.metrics, in: size)
                let snapped = automatic.contains { abs($0.x - after.x) < 0.001 && abs($0.y - after.y) < 0.001 }
                log(snapped ? "RESULT: SNAPPED to a grid slot" : "RESULT: free position (no grid snap)")
            }

            let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("BetterMissionControl/layout.json")
            if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
                log("layout.json: \(text.prefix(400))")
            } else {
                log("RESULT: layout.json NOT written")
            }
            exit(0)
        }

        // Reopens the overlay and reports where tiles landed — run after
        // "drag" to confirm a custom layout survives between sessions.
        if mode == "persist" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            for window in controller.debugModel.windows {
                log("restored '\(window.appName)' '\(window.title)' center=\(describe(window.normalizedCenter))")
            }
            exit(0)
        }

        // Are captures big enough for the size tiles are actually drawn at?
        if mode == "thumbs" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(3))
            let model = controller.debugModel
            let size = model.overlaySize
            let scale = WindowEnumerator.screenUnderCursor().backingScaleFactor
            let metrics = model.metrics
            log("overlay=\(Int(size.width))x\(Int(size.height)) backingScale=\(scale) windows=\(model.windows.count)")
            log(String(format: "tile scale=%.3f icon=%.0fpt", metrics.scale, metrics.iconSize))

            for window in model.windows {
                guard let image = window.thumbnail else {
                    log("  '\(window.appName)' NO THUMBNAIL"); continue
                }
                let drawn = window.thumbnailSize(with: metrics)
                // A tile that ignores the window's proportions is the bug that
                // stretched tiles to full screen height.
                let drawnAspect = drawn.width / max(drawn.height, 1)
                let matches = abs(drawnAspect - window.aspectRatio) < 0.02
                log(String(
                    format: "  '%@' aspect window=%.3f tile=%.3f %@",
                    window.appName, window.aspectRatio, drawnAspect,
                    matches ? "OK" : "MISMATCH (stretched)"
                ))
                let neededPx = drawn.width * scale
                let ratio = CGFloat(image.width) / neededPx
                let verdict = ratio >= 0.99 ? "sharp" : String(format: "SOFT (%.0f%% of needed)", ratio * 100)
                log(String(
                    format: "  '%@' captured=%dx%d px, drawn=%.0fx%.0f pt -> needs %.0f px : %@",
                    window.appName, image.width, image.height, drawn.width, drawn.height, neededPx, verdict
                ))
            }
            exit(0)
        }

        // Hotkey configuration, conflict detection and the Settings deep links.
        if mode == "hotkey" {
            let manager = HotKeyManager {}
            log("default combo=\(manager.displayString) registered=\(manager.register())")

            // Display strings for a spread of key types.
            for combo in [
                HotKeyCombo(keyCode: UInt32(kVK_UpArrow), carbonModifiers: UInt32(controlKey | optionKey)),
                HotKeyCombo(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(cmdKey | shiftKey)),
                HotKeyCombo(keyCode: UInt32(kVK_ANSI_M), carbonModifiers: UInt32(controlKey | cmdKey)),
                HotKeyCombo(keyCode: UInt32(kVK_F3), carbonModifiers: 0)
            ] {
                log("  combo \(combo.displayString) hasModifier=\(combo.hasModifier)")
            }

            // Change it, confirm it sticks in UserDefaults.
            let newCombo = HotKeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(controlKey | optionKey))
            let ok = manager.update(to: newCombo)
            let storedKey = UserDefaults.standard.object(forKey: "HotKeyKeyCode") as? Int
            let storedMods = UserDefaults.standard.object(forKey: "HotKeyModifiers") as? Int
            log("update to \(newCombo.displayString) -> \(ok); persisted keyCode=\(storedKey ?? -1) mods=\(storedMods ?? -1)")
            log("re-read: \(HotKeyManager {}.displayString)")

            // Conflict detection against a shortcut macOS actually has enabled.
            if let enabled = firstEnabledSystemHotKey() {
                let detected = SystemHotKeys.conflict(for: enabled.combo)
                log("system shortcut id=\(enabled.id) \(enabled.combo.displayString) -> conflict=\(detected?.description ?? "NONE (detection failed)")")
            } else {
                log("no enabled system hotkey with parameters found to test against")
            }
            // A combination nothing owns should come back clean.
            let unlikely = HotKeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(controlKey | optionKey | shiftKey))
            log("control-option-shift-J -> conflict=\(SystemHotKeys.conflict(for: unlikely)?.description ?? "none (correct)")")

            manager.resetToDefault()
            log("after reset: \(manager.displayString)")

            for destination in ["Keyboard-Settings.extension?Shortcuts", "Trackpad-Settings.extension?MoreGestures"] {
                let url = URL(string: "x-apple.systempreferences:com.apple.\(destination)")!
                let handler = NSWorkspace.shared.urlForApplication(toOpen: url)
                log("deep link \(destination) -> \(handler?.lastPathComponent ?? "NO HANDLER")")
            }
            exit(0)
        }

        // R12: does Cmd-, reach the overlay's handler and ask for Settings?
        if mode == "settings" {
            let controller = OverlayController()
            var opened = false
            controller.onOpenSettings = { opened = true }
            controller.show()
            try? await Task.sleep(for: .seconds(2))

            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, characters: ",", charactersIgnoringModifiers: ",",
                isARepeat: false, keyCode: 43
            ) else { log("FAIL: could not build event"); exit(1) }

            let handled = controller.debugHandleKey(event)
            log("Cmd-, handled=\(handled) settingsRequested=\(opened)")
            log("overlay dismissed=\(!controller.isVisible)")
            exit(opened && handled ? 0 : 1)
        }

        // Does the Settings window actually build and lay out?
        if mode == "settingsui" {
            let manager = HotKeyManager {}
            manager.register()
            let controller = SettingsWindowController(
                hotKeyManager: manager, onHotKeyChanged: {},
                onGesture: {}, onGestureUp: {}, onGestureDown: {}
            )
            controller.show()
            try? await Task.sleep(for: .seconds(2))

            let settingsWindows = NSApp.windows.filter { $0.title.contains("Settings") }
            if settingsWindows.isEmpty {
                log("FAIL: no Settings window")
                exit(1)
            }
            for window in settingsWindows {
                log("window '\(window.title)' visible=\(window.isVisible) size=\(Int(window.frame.width))x\(Int(window.frame.height))")
                // A SwiftUI view that failed to lay out collapses to nothing,
                // so a sane content size is the signal that it rendered.
                let content = window.contentView?.fittingSize ?? .zero
                log("content fitting size=\(Int(content.width))x\(Int(content.height)) subviews=\(window.contentView?.subviews.count ?? 0)")
            }
            exit(0)
        }

        // The most recently dragged tile should sit on top, and stay there.
        if mode == "zorder" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            let model = controller.debugModel
            let size = model.overlaySize
            guard model.windows.count >= 2 else { log("FAIL: need 2+ windows"); exit(1) }

            log("initial z: " + model.windows.map { "\($0.appName)=\(Int(model.zIndex(for: $0)))" }.joined(separator: " "))

            // Drag the *first* tile; it should end up above the others.
            let first = model.windows[0]
            model.beginDrag(first)
            model.updateDrag(first, translation: CGSize(width: 40, height: 40), in: size)
            model.endDrag()
            let afterFirst = model.zIndex(for: first)
            let others = model.windows.dropFirst().map { model.zIndex(for: $0) }
            log("after dragging '\(first.appName)': its z=\(Int(afterFirst)), others=\(others.map { Int($0) })")
            log(others.allSatisfy { afterFirst > $0 } ? "RESULT: dragged tile is on top" : "RESULT: dragged tile NOT on top")

            // Now drag a different one; it should take the top instead.
            let second = model.windows[1]
            model.beginDrag(second)
            model.updateDrag(second, translation: CGSize(width: -40, height: 40), in: size)
            model.endDrag()
            let secondZ = model.zIndex(for: second)
            log("after dragging '\(second.appName)': its z=\(Int(secondZ)), previous=\(Int(model.zIndex(for: first)))")
            log(secondZ > model.zIndex(for: first)
                ? "RESULT: most recent drag wins" : "RESULT: stacking did NOT update")
            exit(0)
        }

        // Captures the overlay to a PNG so it can actually be looked at.
        // Only possible because the panel isn't excluded from screen capture.
        if mode == "screenshot" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(3))
            let model = controller.debugModel
            log("overlay showing with \(model.windows.count) window(s)")
            // Confirm the panel is actually on screen before capturing —
            // otherwise a capture of the plain desktop looks like a rendering
            // bug when really the overlay was never up.
            let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            let ours = onScreen.filter { ($0[kCGWindowOwnerName as String] as? String ?? "").contains("Better Mission") }
            log("panel on screen: \(!ours.isEmpty) (\(ours.count) window(s), isVisible=\(controller.isVisible))")
            await capture(to: "\(directory)/overlay-1-auto.png")

            // Drag one tile over another so overlap and stacking are visible.
            if model.windows.count >= 2 {
                let size = model.overlaySize
                let target = model.windows[0]
                let neighbour = model.windows[1]
                if let from = target.normalizedCenter, let to = neighbour.normalizedCenter {
                    model.beginDrag(target)
                    model.updateDrag(
                        target,
                        translation: CGSize(
                            width: (to.x - from.x) * size.width * 0.75,
                            height: (to.y - from.y) * size.height * 0.75
                        ),
                        in: size
                    )
                    model.endDrag()
                    log("dragged '\(target.appName)' toward '\(neighbour.appName)'")
                }
                try? await Task.sleep(for: .milliseconds(900))
                await capture(to: "\(directory)/overlay-2-dragged.png")
            }
            exit(0)
        }

        // What does the once-a-second refresh actually cost? Anything
        // expensive here lands as a stutter mid-drag.
        if mode == "latency" {
            // How long from the hotkey to tiles on screen? The first opening
            // is the cold one, and the one people notice.
            DockVisibility.isEnabled = false
            let controller = OverlayController()
            let model = controller.debugModel
            for attempt in 1 ... 3 {
                let start = ContinuousClock.now
                controller.show()
                let returned = ContinuousClock.now
                while !(model.state == .ready && model.isRevealed), ContinuousClock.now - start < .seconds(5) {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                let revealed = ContinuousClock.now
                while model.windows.contains(where: { $0.thumbnail == nil }), ContinuousClock.now - start < .seconds(5) {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                let milliseconds = { (from: ContinuousClock.Instant) in Int((from - start) / .milliseconds(1)) }
                log("opening \(attempt): show() returned \(milliseconds(returned)) ms, tiles moving \(milliseconds(revealed)) ms, thumbnails in \(milliseconds(.now)) ms (\(model.windows.count) windows)")
                try? await Task.sleep(for: .milliseconds(500))
                controller.hide()
                try? await Task.sleep(for: .milliseconds(700))
            }
            exit(0)
        }

        if mode == "perf" {
            func time(_ label: String, _ work: () async -> Void) async {
                let start = Date()
                await work()
                log(String(format: "%@: %.0f ms", label, Date().timeIntervalSince(start) * 1000))
            }

            await time("WindowEnumerator.snapshot") {
                _ = try? await WindowEnumerator.snapshot()
            }

            guard let snap = try? await WindowEnumerator.snapshot() else { exit(1) }
            let scale = WindowEnumerator.screenUnderCursor().backingScaleFactor
            let metrics = OverlayLayout.metrics(for: snap.windows, in: WindowEnumerator.screenUnderCursor().frame.size)
            log("windows=\(snap.windows.count) backingScale=\(scale)")

            await time("capture ALL thumbnails (concurrent)") {
                await withTaskGroup(of: Void.self) { group in
                    for window in snap.windows {
                        guard let source = snap.sourceWindows[window.id] else { continue }
                        let target = window.thumbnailSize(with: metrics)
                        group.addTask {
                            _ = await ThumbnailCapturer.capture(source, targetSize: target, backingScale: scale)
                        }
                    }
                }
            }

            if let display = snap.display {
                await time("capture desktop backdrop") {
                    _ = await ThumbnailCapturer.captureDesktop(display: display, excluding: snap.foregroundWindows)
                }
            }

            // A full cycle is what repeats every second while the overlay is up.
            await time("FULL refresh cycle (enumerate + all thumbnails)") {
                guard let s = try? await WindowEnumerator.snapshot() else { return }
                await withTaskGroup(of: Void.self) { group in
                    for window in s.windows {
                        guard let source = s.sourceWindows[window.id] else { continue }
                        let target = window.thumbnailSize(with: metrics)
                        group.addTask {
                            _ = await ThumbnailCapturer.capture(source, targetSize: target, backingScale: scale)
                        }
                    }
                }
            }
            exit(0)
        }

        // Does the tile track the pointer exactly, and does the refresh loop
        // stay out of the way while dragging?
        if mode == "dragtrack" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            let model = controller.debugModel
            let size = model.overlaySize
            guard let target = model.windows.first, let origin = target.normalizedCenter else {
                log("FAIL: no windows"); exit(1)
            }

            model.beginDrag(target)
            var worstError: CGFloat = 0
            // Walk the pointer in small steps, as a real drag would.
            for step in stride(from: 20, through: 300, by: 20) {
                let translation = CGSize(width: CGFloat(-step), height: CGFloat(step) / 2)
                model.updateDrag(target, translation: translation, in: size)
                guard let actual = model.windows.first(where: { $0.id == target.id })?.normalizedCenter else { continue }
                let expected = CGPoint(
                    x: origin.x + translation.width / size.width,
                    y: origin.y + translation.height / size.height
                )
                // Clamping legitimately stops the tile at the edges.
                let clamped = OverlayLayout.clampCenter(
                    expected, tile: target.tileSize(with: model.metrics), in: size
                )
                let error = max(abs(actual.x - clamped.x), abs(actual.y - clamped.y)) * size.width
                worstError = max(worstError, error)
            }
            log(String(format: "worst tracking error across drag: %.2f px", worstError))
            log(worstError < 0.5 ? "RESULT: tracks pointer 1:1" : "RESULT: tile LAGS the pointer")

            // Refresh must not fire mid-drag; a cycle costs ~200ms.
            let before = model.refreshCount
            log("refreshCount at drag start=\(before), holding drag for 2.5s…")
            try? await Task.sleep(for: .seconds(2.5))
            let during = model.refreshCount
            log("refreshCount while dragging=\(during)")
            log(during == before ? "RESULT: refresh suspended during drag" : "RESULT: refresh STILL RUNNING during drag (\(during - before) cycles)")

            model.endDrag()
            try? await Task.sleep(for: .seconds(1.6))
            log("refreshCount after release=\(model.refreshCount)")
            log(model.refreshCount > during ? "RESULT: refresh resumes after drag" : "RESULT: refresh did NOT resume")
            exit(0)
        }

        // Open animation: check the start geometry matches each window's real
        // position, then capture the reveal in flight.
        if mode == "animate" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            let controller = OverlayController()
            controller.show()
            let model = controller.debugModel

            // Frames while the reveal plays out.
            for (index, delay) in [40, 90, 160, 260, 700].enumerated() {
                try? await Task.sleep(for: .milliseconds(delay))
                await capture(to: "\(directory)/reveal-\(index)-\(delay)ms.png")
            }

            let size = model.overlaySize
            let metrics = model.metrics
            log("overlayOrigin=\(describe(model.overlayOrigin)) revealed=\(model.isRevealed)")
            for window in model.windows.prefix(4) {
                let source = model.sourceCenter(for: window)
                let expected = CGPoint(
                    x: window.frame.midX - model.overlayOrigin.x,
                    y: window.frame.midY - model.overlayOrigin.y
                )
                let matches = abs(source.x - expected.x) < 0.5 && abs(source.y - expected.y) < 0.5
                let scale = model.sourceScale(for: window, tile: window.tileSize(with: metrics))
                log(String(
                    format: "  '%@' window=(%.0f,%.0f) start=(%.0f,%.0f) %@ scale=%.2f",
                    window.appName, window.frame.midX, window.frame.midY,
                    source.x, source.y, matches ? "OK" : "MISMATCH", scale
                ))
            }
            exit(0)
        }

        // What does macOS actually deliver for F3 and a four-finger swipe?
        if mode == "input" {
            let seconds = Int(env["BMC_SELFTEST_SECONDS"] ?? "25") ?? 25
            await InputProbe.run(seconds: seconds)
            exit(0)
        }

        // Can the consuming tap actually be placed? Interception itself needs
        // a real keypress, but placement is checkable on its own.
        if mode == "f3" {
            var fired = 0
            let started = MissionControlKeyTap.shared.start { fired += 1 }
            log("consuming HID tap started: \(started)")
            if !started {
                log("FAIL: \(MissionControlKeyTap.shared.lastError ?? "unknown")")
                exit(1)
            }
            log("running=\(MissionControlKeyTap.shared.isRunning)")
            log("press F3 now — 10s")
            try? await Task.sleep(for: .seconds(10))
            log("F3 presses intercepted: \(fired)")
            log(fired > 0
                ? "RESULT: F3 is being intercepted"
                : "RESULT: no F3 seen (press it during the window to confirm)")
            MissionControlKeyTap.shared.stop()
            log("stopped cleanly: \(!MissionControlKeyTap.shared.isRunning)")
            exit(0)
        }

        // Keyboard only — every route F3 could still be catchable on.
        if mode == "keys" {
            let seconds = Int(env["BMC_SELFTEST_SECONDS"] ?? "12") ?? 12
            await InputProbe.runKeysOnly(seconds: seconds)
            exit(0)
        }

        // Swipe recognition, driven with synthetic contact frames using the
        // velocities the guided probe actually measured on this hardware.
        if mode == "gesture" {
            var ups = 0
            var downs = 0
            SwipeRecognizer.reset()
            SwipeRecognizer.fire = { direction in
                switch direction {
                case .up: ups += 1
                case .down: downs += 1
                }
            }

            func feed(_ frames: Int, touches: Int, velocity: Float) {
                for _ in 0 ..< frames {
                    SwipeRecognizer.handle(touchCount: touches, meanVelocityY: velocity)
                }
            }
            /// Fingers lift and the re-arm interval passes.
            func release() async {
                feed(3, touches: 0, velocity: 0)
                try? await Task.sleep(for: .milliseconds(600))
            }
            func check(_ label: String, _ condition: Bool) {
                log("\(label) -> up=\(ups) down=\(downs) \(condition ? "OK" : "WRONG")")
            }

            // Measured velocities: up about +2.07, down about -0.58.
            feed(8, touches: 4, velocity: 2.07)
            check("swipe up", ups == 1 && downs == 0)

            feed(20, touches: 4, velocity: 2.07)
            check("held through a long swipe", ups == 1 && downs == 0)

            await release()
            feed(8, touches: 4, velocity: -0.58)
            check("swipe down", ups == 1 && downs == 1)

            await release()
            feed(20, touches: 4, velocity: -0.58)
            check("held through a long swipe down", ups == 1 && downs == 2)

            await release()
            feed(12, touches: 3, velocity: 2.07)
            check("three-finger swipe up (ignored)", ups == 1 && downs == 2)

            await release()
            feed(30, touches: 4, velocity: 0.15)
            check("four fingers resting (ignored)", ups == 1 && downs == 2)

            // A reversal mid-gesture must not accumulate across directions.
            await release()
            feed(2, touches: 4, velocity: 2.07)
            feed(2, touches: 4, velocity: -0.58)
            check("reversal below threshold count", ups == 1 && downs == 2)

            SwipeRecognizer.fire = nil
            exit(0)
        }

        // Does an auto-hiding Dock reveal itself over the overlay?
        // The cursor is nudged to the Dock's hot edge and put straight back.
        if mode == "dock" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            // Read the setting before anything touches it — opening the
            // overlay changes it, so reading afterwards is meaningless.
            let autohideAtStart = UserDefaults(suiteName: "com.apple.dock")?
                .bool(forKey: "autohide") ?? false
            log("autohide at start (before the overlay opened): \(autohideAtStart)")

            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))

            func dockWindow() -> (layer: Int, height: Int)? {
                let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                for entry in onScreen where (entry[kCGWindowOwnerName as String] as? String) == "Dock" {
                    let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
                    // The Dock process owns several windows; the visible bar is
                    // the one with real height.
                    let height = Int(bounds["Height"] ?? 0)
                    guard height > 20 else { continue }
                    return (entry[kCGWindowLayer as String] as? Int ?? -999, height)
                }
                return nil
            }

            func autohide() -> Bool {
                UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") ?? false
            }
            log("autohide before: \(autohide())")

            // The real mechanism: turn auto-hide off for the overlay's sake.
            DockVisibility.show()
            try? await Task.sleep(for: .milliseconds(1200))
            log("autohide while overlay open: \(autohide())")
            if let error = DockVisibility.lastError {
                log("FAIL: \(error)")
            }
            if let dock = dockWindow() {
                log("Dock on screen: yes (layer=\(dock.layer), height=\(dock.height))")
                log(dock.layer > 19
                    ? "RESULT: Dock is visible ABOVE the overlay"
                    : "RESULT: Dock visible but BEHIND the overlay (layer \(dock.layer))")
            } else {
                log("RESULT: Dock still not on screen")
            }
            await capture(to: "\(directory)/dock.png")

            DockVisibility.restore()
            try? await Task.sleep(for: .milliseconds(1200))
            log("autohide after restore: \(autohide())")
            log(autohide() ? "RESULT: setting restored" : "RESULT: setting NOT restored")
            exit(0)
        }

        // Older cursor-based probe, kept for reference.
        if mode == "docknudge" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            func dockWindow() -> (layer: Int, height: Int)? {
                let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                for entry in onScreen where (entry[kCGWindowOwnerName as String] as? String) == "Dock" {
                    let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
                    let height = Int(bounds["Height"] ?? 0)
                    guard height > 20 else { continue }
                    return (entry[kCGWindowLayer as String] as? Int ?? -999, height)
                }
                return nil
            }
            let screen = WindowEnumerator.screenUnderCursor().frame
            let restore = NSEvent.mouseLocation

            /// Walks the pointer down to the Dock's hot edge with real move
            /// events. A plain warp teleports the cursor without posting one,
            /// and the Dock only reveals on movement.
            func nudgeToBottomEdge() async {
                for step in stride(from: 60.0, through: 0.0, by: -12.0) {
                    let point = CGPoint(x: screen.midX, y: screen.maxY - step)
                    CGEvent(
                        mouseEventSource: nil,
                        mouseType: .mouseMoved,
                        mouseCursorPosition: point,
                        mouseButton: .left
                    )?.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .milliseconds(40))
                }
                try? await Task.sleep(for: .milliseconds(800))
            }

            // Control: with the overlay hidden, does the nudge work at all?
            controller.hide()
            try? await Task.sleep(for: .milliseconds(700))
            await nudgeToBottomEdge()
            let control = dockWindow()
            log("CONTROL (no overlay): Dock visible = \(control != nil)\(control.map { " layer=\($0.layer)" } ?? "")")

            // Move away so the Dock re-hides, then repeat with the overlay up.
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: CGPoint(x: screen.midX, y: screen.midY),
                    mouseButton: .left)?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .seconds(1))

            controller.show()
            try? await Task.sleep(for: .seconds(2))
            await nudgeToBottomEdge()

            if let dock = dockWindow() {
                log("WITH OVERLAY: Dock visible = yes (layer=\(dock.layer), height=\(dock.height))")
                log(dock.layer > 19
                    ? "RESULT: Dock reveals ABOVE the overlay"
                    : "RESULT: Dock revealed but sits BEHIND the overlay (layer \(dock.layer))")
            } else if control != nil {
                log("RESULT: the nudge works, but the overlay stops the Dock revealing")
            } else {
                log("RESULT: inconclusive — the Dock didn't reveal even without the overlay")
            }
            await capture(to: "\(directory)/dock.png")

            // Put the pointer back (mouseLocation is y-up, events are y-down).
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: CGPoint(x: restore.x, y: screen.maxY - restore.y),
                    mouseButton: .left)?.post(tap: .cghidEventTap)
            exit(0)
        }

        // How fast does the screen's usable area recover once the Dock is
        // put back? A window raised before it does gets laid out short.
        if mode == "dockframe" {
            func visible() -> CGRect { WindowEnumerator.screenUnderCursor().visibleFrame }
            func describe(_ r: CGRect) -> String {
                String(format: "h=%.0f (y=%.0f)", r.height, r.minY)
            }

            let atRest = visible()
            log("visibleFrame at rest:        \(describe(atRest))")

            DockVisibility.show()
            try? await Task.sleep(for: .milliseconds(900))
            let withDock = visible()
            log("visibleFrame with Dock shown: \(describe(withDock))")
            log("Dock costs \(Int(atRest.height - withDock.height))pt of height")

            DockVisibility.restore()
            for delay in [0, 60, 130, 200, 260, 400, 600] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay == 60 ? 60 : delay - 0)) }
                let now = visible()
                let recovered = abs(now.height - atRest.height) < 1
                log("  +\(delay)ms: \(describe(now)) \(recovered ? "RECOVERED" : "still short")")
                if recovered { break }
            }
            exit(0)
        }

        // Revealing the Dock reflows every full-height window. The tiles in
        // front of it must not move or resize when that happens.
        if mode == "reflow" {
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2))
            let model = controller.debugModel
            let size = model.overlaySize
            let metrics = model.metrics

            func geometry() -> [CGWindowID: (tile: CGSize, live: CGRect)] {
                var out: [CGWindowID: (CGSize, CGRect)] = [:]
                for w in model.windows { out[w.id] = (w.tileSize(with: metrics), w.frame) }
                return out
            }
            // The overlay reveals the Dock itself ~620ms after opening, so by
            // now the reflow has already happened. Sample here, then put the
            // Dock back to force the reflow in the other direction.
            let before = geometry()
            log("tiles before: \(before.count)")

            DockVisibility.restore()
            // Long enough for the reflow plus at least one refresh cycle.
            try? await Task.sleep(for: .seconds(2))
            let after = geometry()

            var liveChanged = 0, tilesChanged = 0
            for (id, b) in before {
                guard let a = after[id] else { continue }
                if b.live != a.live { liveChanged += 1 }
                if abs(b.tile.width - a.tile.width) > 0.5 || abs(b.tile.height - a.tile.height) > 0.5 {
                    tilesChanged += 1
                    log(String(format: "  tile resized: %.0fx%.0f -> %.0fx%.0f",
                               b.tile.width, b.tile.height, a.tile.width, a.tile.height))
                }
            }
            log("windows whose live frame reflowed: \(liveChanged)/\(before.count)")
            log("tiles that changed size: \(tilesChanged)")
            log(liveChanged == 0
                ? "INCONCLUSIVE: nothing reflowed, so this proves nothing"
                : (tilesChanged == 0
                   ? "RESULT: windows reflowed, tiles held still"
                   : "RESULT: tiles moved with the reflow"))

            exit(0)
        }

        // Does capturing actually stop when the overview closes? If the
        // refresh loop outlives the panel, macOS keeps the screen-recording
        // indicator lit for as long as the app is running.
        if mode == "capture" {
            let controller = OverlayController()
            let model = controller.debugModel

            log("idle before opening: refreshCount=\(model.refreshCount)")
            controller.show()
            try? await Task.sleep(for: .seconds(3))
            let whileOpen = model.refreshCount
            log("while overview open:  refreshCount=\(whileOpen)")

            controller.hide()
            try? await Task.sleep(for: .seconds(4))
            let afterClose = model.refreshCount
            log("4s after closing:     refreshCount=\(afterClose)")

            log(afterClose == whileOpen
                ? "RESULT: capture stops with the overview (\(afterClose - whileOpen) cycles after closing)"
                : "RESULT: STILL CAPTURING after close — \(afterClose - whileOpen) cycles in 4s")
            exit(0)
        }

        // Are tiles drawn to one shared scale, and does the automatic
        // arrangement keep them apart?
        if mode == "sizes" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2.5))
            let model = controller.debugModel
            let size = model.overlaySize
            let metrics = model.metrics
            log(String(format: "overlay=%.0fx%.0f windows=%d scale=%.3f icon=%.0fpt",
                       size.width, size.height, model.windows.count, metrics.scale, metrics.iconSize))

            var offScale = 0
            for window in model.windows {
                let thumb = window.thumbnailSize(with: metrics)
                let ratio = thumb.width / max(window.layoutFrame.width, 1)
                let floored = thumb.width <= OverlayLayout.minimumThumbnailWidth + 0.5
                if abs(ratio - metrics.scale) > 0.001 && !floored { offScale += 1 }
                log(String(format: "  %-28@ window=%4.0fx%-4.0f tile=%4.0fx%-4.0f ratio=%.3f%@",
                           String(window.displayTitle.prefix(28)) as NSString,
                           window.layoutFrame.width, window.layoutFrame.height,
                           thumb.width, thumb.height, ratio, floored ? " (min width)" : ""))
            }
            log(offScale == 0 ? "RESULT: every tile at the shared scale" : "RESULT: \(offScale) tile(s) OFF the shared scale")
            log("worst overlap: \(worstOverlap(model, in: size))")
            await capture(to: "\(directory)/sizes.png")
            log("saved \(directory)/sizes.png")
            exit(0)
        }

        // Open a new window while the overview is up: does its tile land
        // clear of the tiles already there?
        if mode == "arrival" {
            let directory = env["BMC_SELFTEST_OUT"] ?? NSTemporaryDirectory()
            let controller = OverlayController()
            controller.show()
            try? await Task.sleep(for: .seconds(2.5))
            let model = controller.debugModel
            let size = model.overlaySize
            let known = Set(model.windows.map(\.id))
            log("before: \(known.count) tiles, worst overlap \(worstOverlap(model, in: size))")

            let folder = env["BMC_SELFTEST_FOLDER"] ?? "/System/Library"
            // Without activating Finder: the overview dismisses itself when
            // another app takes focus.
            let quietly = NSWorkspace.OpenConfiguration()
            quietly.activates = false
            _ = try? await NSWorkspace.shared.open(URL(fileURLWithPath: folder), configuration: quietly)

            var arrived: ManagedWindow?
            for _ in 0 ..< 16 {
                try? await Task.sleep(for: .milliseconds(250))
                if let found = model.windows.first(where: { !known.contains($0.id) }) {
                    arrived = found
                    break
                }
            }
            guard let arrived else { log("FAIL: no new tile appeared"); exit(1) }

            let frame = model.tileFrame(of: arrived, in: size)
            let area = max(frame.width * frame.height, 1)
            var worst: (fraction: CGFloat, title: String) = (0, "-")
            for other in model.windows where other.id != arrived.id {
                let shared = frame.intersection(model.tileFrame(of: other, in: size))
                guard !shared.isNull else { continue }
                let fraction = shared.width * shared.height / area
                if fraction > worst.fraction { worst = (fraction, other.displayTitle) }
            }
            log(String(format: "new tile '%@' at (%.0f,%.0f) %.0fx%.0f",
                       arrived.displayTitle, frame.midX, frame.midY, frame.width, frame.height))
            log(String(format: "RESULT: new tile overlaps '%@' by %.1f%% of its area",
                       worst.title, worst.fraction * 100))
            await capture(to: "\(directory)/arrival.png")
            log("saved \(directory)/arrival.png")

            controller.hide()
            log("closed test window: \(WindowActions.close(arrived))")
            exit(0)
        }

        guard mode != "list" else { exit(0) }

        guard let targetApp else {
            log("FAIL: set BMC_SELFTEST_APP to choose a target")
            exit(1)
        }
        guard let target = snapshot.windows.first(where: { $0.appName == targetApp }) else {
            log("FAIL: no window owned by '\(targetApp)'")
            exit(1)
        }
        log("target: id=\(target.id) '\(target.title)' frame=\(shortFrame(target.frame))")

        switch mode {
        case "close":
            let matched = WindowActions.debugMatchDescription(for: target)
            log("match: \(matched)")
            let ok = WindowActions.close(target)
            log("WindowActions.close returned \(ok)")
            // Give the app a moment, then confirm the window really went away.
            try? await Task.sleep(for: .milliseconds(700))
            if let after = try? await WindowEnumerator.snapshot() {
                let stillThere = after.windows.contains { $0.id == target.id }
                log(stillThere ? "RESULT: window STILL OPEN" : "RESULT: window closed")
            }
        case "minimize":
            let ok = WindowActions.minimize(target)
            log("WindowActions.minimize returned \(ok)")
        default:
            log("FAIL: unknown mode '\(mode)'")
            exit(1)
        }
        exit(0)
    }

    /// Picks a real, currently-enabled macOS shortcut to test conflict
    /// detection against, rather than assuming one exists.
    private static func firstEnabledSystemHotKey() -> (id: String, combo: HotKeyCombo)? {
        guard let hotKeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .persistentDomain(forName: "com.apple.symbolichotkeys")?["AppleSymbolicHotKeys"]
            as? [String: Any] else { return nil }

        for (identifier, raw) in hotKeys.sorted(by: { $0.key < $1.key }) {
            guard let entry = raw as? [String: Any],
                  entry["enabled"] as? Bool == true,
                  let value = entry["value"] as? [String: Any],
                  let parameters = value["parameters"] as? [Any],
                  parameters.count >= 3,
                  let keyCode = (parameters[1] as? NSNumber)?.intValue, keyCode >= 0,
                  let mask = (parameters[2] as? NSNumber)?.uintValue
            else { continue }

            var carbon: UInt32 = 0
            if mask & NSEvent.ModifierFlags.command.rawValue != 0 { carbon |= UInt32(cmdKey) }
            if mask & NSEvent.ModifierFlags.option.rawValue != 0 { carbon |= UInt32(optionKey) }
            if mask & NSEvent.ModifierFlags.control.rawValue != 0 { carbon |= UInt32(controlKey) }
            if mask & NSEvent.ModifierFlags.shift.rawValue != 0 { carbon |= UInt32(shiftKey) }
            guard carbon != 0 else { continue }

            return (identifier, HotKeyCombo(keyCode: UInt32(keyCode), carbonModifiers: carbon))
        }
        return nil
    }

    /// Screenshots the whole display, overlay included, and writes a PNG.
    private static func capture(to path: String) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first else {
            log("capture failed: no display")
            return
        }
        let configuration = SCStreamConfiguration()
        configuration.width = display.width
        configuration.height = display.height
        configuration.showsCursor = false

        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: []),
            configuration: configuration
        ) else {
            log("capture failed: SCScreenshotManager returned nil")
            return
        }

        let url = URL(fileURLWithPath: path)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
        ) else {
            log("capture failed: could not create destination at \(path)")
            return
        }
        CGImageDestinationAddImage(destination, image, nil)
        log(CGImageDestinationFinalize(destination) ? "wrote \(path)" : "capture failed: could not finalize")
    }

    /// The largest share of any tile covered by another, as text.
    private static func worstOverlap(_ model: OverviewModel, in size: CGSize) -> String {
        var worst: (fraction: CGFloat, pair: String) = (0, "none")
        let windows = model.windows
        for (i, a) in windows.enumerated() {
            for b in windows[(i + 1)...] {
                let fa = model.tileFrame(of: a, in: size)
                let fb = model.tileFrame(of: b, in: size)
                let shared = fa.intersection(fb)
                guard !shared.isNull else { continue }
                let smaller = max(min(fa.width * fa.height, fb.width * fb.height), 1)
                let fraction = shared.width * shared.height / smaller
                if fraction > worst.fraction {
                    worst = (fraction, "'\(a.displayTitle.prefix(20))' / '\(b.displayTitle.prefix(20))'")
                }
            }
        }
        return String(format: "%.1f%% ", worst.fraction * 100) + worst.pair
    }

    private static func describe(_ point: CGPoint?) -> String {
        guard let point else { return "nil" }
        return String(format: "(%.3f, %.3f)", point.x, point.y)
    }

    private static func shortFrame(_ r: CGRect) -> String {
        "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))"
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("SELFTEST: \(message)\n".utf8))
    }
}
