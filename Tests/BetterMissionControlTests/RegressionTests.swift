import AppKit
import Carbon.HIToolbox
import Testing
@testable import BetterMissionControl

// One suite per bug. What needs real windows on screen is covered by
// `BMC_SELFTEST=windows` instead — see WindowSelfTest.swift.

private let screen = CGSize(width: 1728, height: 1117)

private func window(_ id: CGWindowID, _ title: String, width: CGFloat = 1000, height: CGFloat = 700) -> ManagedWindow {
    let frame = CGRect(x: 100, y: 100, width: width, height: height)
    // No such process, so nothing here can reach a real app.
    return ManagedWindow(
        id: id, pid: 9_999_999, appName: "App", bundleID: "test.app", title: title,
        frame: frame, layoutFrame: frame, thumbnail: nil
    )
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func temporaryDefaults() -> UserDefaults { UserDefaults(suiteName: "bmc-test-\(UUID().uuidString)")! }

@MainActor
private func session(_ windows: [ManagedWindow], in directory: URL) -> OverviewModel {
    let model = OverviewModel(layoutStore: LayoutStore(directory: directory))
    model.overlaySize = screen
    model.ingest(windows)
    return model
}

@MainActor
private func drag(_ model: OverviewModel, _ id: CGWindowID, by translation: CGSize = .zero) {
    let tile = model.windows.first { $0.id == id }!
    model.beginDrag(tile)
    model.updateDrag(tile, translation: translation, in: screen)
    model.endDrag()
}

private func isClose(_ a: CGPoint?, _ b: CGPoint?) -> Bool {
    guard let a, let b else { return false }
    return abs(a.x - b.x) < 0.0001 && abs(a.y - b.y) < 0.0001
}

@MainActor @Suite("1: dismissed mid-drag")
struct DragDismissalTests {
    @Test func stoppingEndsTheDrag() {
        let model = session([window(1, "A")], in: temporaryDirectory())
        model.beginDrag(model.windows[0])
        model.stop()
        #expect(model.draggingID == nil)
    }

    @Test func losingTheDraggedWindowEndsTheDrag() {
        let model = session([window(1, "A"), window(2, "B")], in: temporaryDirectory())
        model.beginDrag(model.windows[0])
        model.ingest([window(2, "B")])
        #expect(model.draggingID == nil)
    }
}

@MainActor @Suite("2: held keys and the next selection")
struct SelectionTests {
    private func press(_ key: String, _ code: Int, repeating: Bool, _ overlay: OverlayController) -> Bool {
        overlay.debugHandleKey(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: repeating, keyCode: UInt16(code)
        )!)
    }

    // The window belongs to no process, so an action that runs reports failure.
    @Test(arguments: [("w", kVK_ANSI_W), ("m", kVK_ANSI_M), ("q", kVK_ANSI_Q)])
    func repeatsAreIgnored(key: String, code: Int) {
        let model = session([window(1, "A")], in: temporaryDirectory())
        let overlay = OverlayController(model: model)
        #expect(press(key, code, repeating: true, overlay))
        #expect(model.actionMessage == nil)
        #expect(press(key, code, repeating: false, overlay))
        #expect(model.actionMessage != nil)
    }

    @Test func selectionMovesToTheNeighbour() {
        let model = session((1 ... 6).map { window($0, "W\($0)") }, in: temporaryDirectory())
        let last = model.windows.max { $0.normalizedCenter!.x + $0.normalizedCenter!.y < $1.normalizedCenter!.x + $1.normalizedCenter!.y }!
        let origin = last.normalizedCenter!
        model.selectedID = last.id
        model.remove(id: last.id)
        func distance(_ w: ManagedWindow) -> CGFloat {
            hypot((w.normalizedCenter!.x - origin.x) * screen.width, (w.normalizedCenter!.y - origin.y) * screen.height)
        }
        #expect(model.selectedID == model.windows.min { distance($0) < distance($1) }!.id)
        #expect(model.selectedID != model.windows.first!.id)
    }
}

@MainActor @Suite("3: telling windows apart")
struct MatchingTests {
    typealias Score = WindowActions.MatchScore

    @Test func tiesAreRefused() {
        #expect(WindowActions.pick([Score(points: 7), Score(points: 7)]) == .ambiguous)
        #expect(WindowActions.pick([Score(points: 10), Score(points: 10)]) == .ambiguous)
    }

    @Test func aClearWinnerIsChosen() {
        #expect(WindowActions.pick([Score(points: 7), Score(points: 10)]) == .index(1))
        #expect(WindowActions.pick([Score(points: 4)]) == .none)
        #expect(WindowActions.pick([]) == .none)
    }

    @Test func aSimilarTitleBreaksATieButIsNotEnoughAlone() {
        #expect(WindowActions.pick([Score(points: 7), Score(points: 7, similarTitle: true)]) == .index(1))
        #expect(WindowActions.pick([Score(points: 4, similarTitle: true)]) == .none)
        #expect(WindowActions.isSimilarTitle("Inbox", "Inbox - Google Chrome"))
        #expect(!WindowActions.isSimilarTitle("", "Inbox"))
    }
}

@MainActor @Suite("4: tiles leaving and coming back")
struct DepartureTests {
    @Test func aStaleSnapshotDoesNotBringATileBack() {
        let model = session([window(1, "A"), window(2, "B")], in: temporaryDirectory())
        model.remove(id: 1)
        model.ingest([window(1, "A"), window(2, "B")])
        #expect(model.windows.map(\.id) == [2])
    }
}

@MainActor @Suite("5: F3 and switches that stay on")
struct InputRouteTests {
    private let f3: Int64 = 160

    @Test func holdingTheKeyOpensOnce() {
        var filter = MissionControlKeyFilter()
        #expect(filter.verdict(isDown: true, keyCode: f3, isRepeat: false, flags: []) == .swallowAndOpen)
        for _ in 0 ..< 10 {
            #expect(filter.verdict(isDown: true, keyCode: f3, isRepeat: true, flags: []) == .swallow)
        }
        #expect(filter.verdict(isDown: false, keyCode: f3, isRepeat: false, flags: []) == .swallow)
        #expect(filter.verdict(isDown: true, keyCode: f3, isRepeat: false, flags: .maskSecondaryFn) == .swallowAndOpen)
    }

    @Test(arguments: [CGEventFlags.maskControl, .maskCommand, .maskAlternate, .maskShift])
    func otherShortcutsPassThroughWhole(flags: CGEventFlags) {
        var filter = MissionControlKeyFilter()
        #expect(filter.verdict(isDown: true, keyCode: f3, isRepeat: false, flags: flags) == .passThrough)
        #expect(filter.verdict(isDown: true, keyCode: f3, isRepeat: true, flags: flags) == .passThrough)
        #expect(filter.verdict(isDown: false, keyCode: f3, isRepeat: false, flags: flags) == .passThrough)
    }

    @Test func otherKeysAreLeftAlone() {
        var filter = MissionControlKeyFilter()
        #expect(filter.verdict(isDown: true, keyCode: 0, isRepeat: false, flags: []) == .passThrough)
    }

    private func settings(_ defaults: UserDefaults) -> SettingsModel {
        SettingsModel(hotKeyManager: HotKeyManager(defaults: defaults) {}, defaults: defaults, onHotKeyChanged: {})
    }

    @Test func aFailureAtLaunchKeepsTheChoiceAndRetries() async throws {
        let defaults = temporaryDefaults()
        defaults.set(true, forKey: "MissionControlKeyEnabled")
        defaults.set(true, forKey: "TrackpadGestureEnabled")
        let model = settings(defaults)
        var ready = false
        model.startMissionControlKey = { ready ? .started : .unavailable("not yet") }
        model.startTrackpadGesture = { ready ? .started : .unavailable("not yet") }
        model.restoreInputRoutes()
        #expect(model.missionControlKeyEnabled && model.trackpadGestureEnabled)
        #expect(model.f3StatusIsWarning)

        ready = true
        for _ in 0 ..< 50 where model.f3StatusIsWarning { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!model.f3StatusIsWarning && !model.trackpadStatusIsWarning)
    }

    @Test func flippingASwitchThatFailsSpringsBack() {
        let model = settings(temporaryDefaults())
        model.startMissionControlKey = { .unavailable("no") }
        model.missionControlKeyEnabled = true
        #expect(!model.missionControlKeyEnabled)
        #expect(model.f3Status == "no")
    }

    @Test func aChangedFrameworkSwitchesTheGestureOff() {
        let defaults = temporaryDefaults()
        defaults.set(true, forKey: "TrackpadGestureEnabled")
        let model = settings(defaults)
        model.startTrackpadGesture = { .broken("changed") }
        model.restoreInputRoutes()
        #expect(!model.trackpadGestureEnabled)
    }
}

// 6, stepping aside for another app, needs real focus: BMC_SELFTEST=windows.

@MainActor @Suite("7: hotkey settings")
struct HotKeySettingsTests {
    private func reloaded(_ key: Int, _ modifiers: Int) -> HotKeyCombo {
        let defaults = temporaryDefaults()
        defaults.set(key, forKey: "HotKeyKeyCode")
        defaults.set(modifiers, forKey: "HotKeyModifiers")
        return HotKeyManager(defaults: defaults) {}.combo
    }

    @Test func aBareFunctionKeySurvivesRelaunch() {
        #expect(reloaded(kVK_F3, 0) == HotKeyCombo(keyCode: UInt32(kVK_F3), carbonModifiers: 0))
    }

    @Test func nonsenseFallsBack() {
        #expect(reloaded(kVK_ANSI_A, 0) == .fallback)
        #expect(reloaded(-1, cmdKey) == .fallback)
    }

    @Test(arguments: [true, false])
    func leavingTheWindowStopsRecording(byClosing: Bool) {
        let controller = SettingsWindowController(
            hotKeyManager: HotKeyManager(defaults: temporaryDefaults()) {},
            onHotKeyChanged: {}, onGesture: {}, onGestureUp: {}, onGestureDown: {}
        )
        controller.model.startRecording()
        #expect(controller.model.isRecording)
        let name = byClosing ? NSWindow.willCloseNotification : NSWindow.didResignKeyNotification
        let note = Notification(name: name)
        byClosing ? controller.windowWillClose(note) : controller.windowDidResignKey(note)
        #expect(!controller.model.isRecording)
    }
}

@MainActor @Suite("8: saved layouts")
struct LayoutTests {
    @Test func aClosedWindowKeepsItsPlace() {
        let directory = temporaryDirectory()
        let first = session([window(1, "A"), window(2, "B")], in: directory)
        drag(first, 2, by: CGSize(width: 60, height: 150))
        let place = first.windows[1].normalizedCenter

        let alone = session([window(1, "A")], in: directory)
        drag(alone, 1)

        let store = LayoutStore(directory: directory)
        #expect(store.contains(window(2, "B").layoutKey))
        var consumed: Set<Int> = []
        #expect(isClose(store.entry(for: window(2, "B").layoutKey, consumed: &consumed)?.center, place))
    }

    @Test func theSameWindowsReopenExactlyWhereTheyWere() {
        let directory = temporaryDirectory()
        let windows = [window(1, "A"), window(2, "B"), window(3, "C")]
        let first = session(windows, in: directory)
        // Onto its neighbour: a deliberate overlap has to survive too.
        drag(first, 1, by: CGSize(width: 150, height: 40))
        let second = session(windows, in: directory)
        #expect(second.metrics.scale == first.metrics.scale)
        for (a, b) in zip(first.windows, second.windows) { #expect(isClose(a.normalizedCenter, b.normalizedCenter)) }
    }

    @Test func aSecondWindowWithTheSameTitleGetsItsOwnSpot() {
        let directory = temporaryDirectory()
        // Small enough that there's room for a third.
        let pair = [window(1, "Untitled", width: 500, height: 350), window(2, "B", width: 500, height: 350)]
        drag(session(pair, in: directory), 1)
        let model = session(pair, in: directory)
        model.ingest(pair + [window(3, "Untitled", width: 500, height: 350)])
        let frames = model.windows.map { model.tileFrame(of: $0, in: screen) }
        #expect(!OverlayLayout.isCrowded(frames[2], by: Array(frames.prefix(2))))
    }

    @Test func aCrowdedSessionDoesNotShrinkTilesForGood() {
        let directory = temporaryDirectory()
        let many = (1 ... 16).map { window($0, "W\($0)", width: 1600, height: 1000) }
        let few = Array(many.prefix(2))
        let fresh = session(few, in: temporaryDirectory()).metrics.scale

        let crowded = session(many, in: directory)
        drag(crowded, 1)
        #expect(crowded.metrics.scale < fresh / 2)

        let after = session(few, in: directory)
        #expect(after.metrics.scale == fresh)
        let frames = after.windows.map { after.tileFrame(of: $0, in: screen) }
        #expect(!OverlayLayout.isCrowded(frames[0], by: [frames[1]]))
        drag(after, 1)
        #expect(session(few, in: directory).metrics.scale == fresh)
    }

    @Test func theFileStaysBounded() {
        let directory = temporaryDirectory()
        let store = LayoutStore(directory: directory)
        for index in 0 ..< LayoutStore.capacity + 50 {
            var one = window(1, "Page \(index)")
            one.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
            store.save([one], stackOrder: [:], scale: 0.3)
        }
        #expect(!store.contains(window(1, "Page 0").layoutKey))
        #expect(store.contains(window(1, "Page \(LayoutStore.capacity + 49)").layoutKey))
    }

    @Test func layoutsAlreadyOnDiskStillLoad() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"version":2,"scale":0.3,"entries":[{"key":{"appID":"test.app","title":"A"},"center":[0.2,0.3],"stackOrder":1}]}"#.utf8)
            .write(to: directory.appendingPathComponent("layout.json"))
        #expect(LayoutStore(directory: directory).contains(window(1, "A").layoutKey))
    }
}

@MainActor @Suite("9: messages")
struct MessageTests {
    private func message(_ action: OverviewModel.Action, ambiguous: Bool = false, granted: Bool = true) -> String {
        OverviewModel.failureMessage(action, appName: "Notes", ambiguous: ambiguous, accessibilityGranted: granted)
    }

    @Test func readAsEnglish() {
        #expect(message(.close).hasSuffix("be closed"))
        #expect(message(.minimize).hasSuffix("be minimized"))
        #expect(message(.zoom).hasSuffix("be zoomed"))
        #expect(message(.quit).hasSuffix("be quit"))
        #expect(message(.forceQuit).hasSuffix("be force quit"))
    }

    @Test func blameAccessibilityOnlyWhenItMatters() {
        #expect(message(.close, granted: false).contains("Accessibility"))
        #expect(!message(.quit, granted: false).contains("Accessibility"))
        #expect(message(.close, ambiguous: true).contains("identical"))
    }

    @Test func clearTheDock() {
        #expect(OverlayLayout.bottomClearance >= 46)
    }
}

@Suite("Captures that never answer")
struct CaptureTimeoutTests {
    @Test func aStalledCallIsAbandoned() async {
        await #expect(throws: CaptureTimeout.Expired.self) {
            // Ignores cancellation, as the real one does.
            try await CaptureTimeout.run(after: .milliseconds(50)) {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { done.resume() }
                }
            }
        }
    }

    @Test func aPromptOneIsReturned() async throws {
        #expect(try await CaptureTimeout.run { 7 } == 7)
    }
}
