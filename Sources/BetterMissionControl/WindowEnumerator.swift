import AppKit
import ScreenCaptureKit

/// One snapshot of what's on screen, plus the ScreenCaptureKit handles needed
/// to turn it into thumbnails.
struct WindowSnapshot {
    var windows: [ManagedWindow] = []
    var sourceWindows: [CGWindowID: SCWindow] = [:]
    var display: SCDisplay?
    /// Everything at or above the normal window layer — excluded when
    /// capturing the desktop picture for the overlay background.
    var foregroundWindows: [SCWindow] = []
}

enum WindowEnumerator {
    /// Anything smaller than this is a palette, tooltip or shim rather than a
    /// window worth showing.
    private static let minimumSize = CGSize(width: 96, height: 72)

    /// System UI that reports itself as a normal window but isn't one the user
    /// thinks of as a window.
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.WindowManager",
        "com.apple.wallpaper.agent",
        "com.apple.Spotlight",
        "com.apple.screencaptureui"
    ]

    /// When set, only this process's windows are listed. Lets a self-test act
    /// on windows it made without the user's own being within reach.
    nonisolated(unsafe) static var restrictedToPID: pid_t?

    static func snapshot() async throws -> WindowSnapshot {
        // `onScreenWindowsOnly: true` is what excludes minimized windows, which
        // is exactly the behaviour R2 asks for.
        let content = try await CaptureTimeout.run {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        var result = WindowSnapshot()
        result.display = displayUnderCursor(from: content.displays)
        result.foregroundWindows = content.windows.filter { $0.windowLayer >= 0 }

        var windows: [ManagedWindow] = []
        for scWindow in content.windows {
            guard scWindow.isOnScreen,
                  let owner = scWindow.owningApplication,
                  let window = managedWindow(
                      id: scWindow.windowID, pid: owner.processID, appName: owner.applicationName,
                      title: scWindow.title ?? "", frame: scWindow.frame, layer: scWindow.windowLayer
                  )
            else { continue }
            windows.append(window)
            result.sourceWindows[scWindow.windowID] = scWindow
        }

        result.windows = autoArranged(windows)
        return result
    }

    /// The same list, straight from the window server.
    ///
    /// Returns in a millisecond or so where ScreenCaptureKit takes 40 at best
    /// and far longer when its service has gone idle — which, since the
    /// overview is summoned out of nowhere, is the usual case. It can't supply
    /// thumbnails, but it's all that's needed to put the tiles on screen.
    static func quickWindows() -> [ManagedWindow]? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        return autoArranged(list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return managedWindow(
                id: id, pid: pid, appName: info[kCGWindowOwnerName as String] as? String ?? "",
                title: info[kCGWindowName as String] as? String ?? "", frame: frame, layer: layer
            )
        })
    }

    /// Decides what counts as a window worth showing. Both lists go through
    /// here: if they disagreed, tiles would come or go just after opening.
    private static func managedWindow(
        id: CGWindowID, pid: pid_t, appName: String, title: String, frame: CGRect, layer: Int
    ) -> ManagedWindow? {
        guard layer == 0,
              frame.width >= minimumSize.width,
              frame.height >= minimumSize.height,
              pid != ProcessInfo.processInfo.processIdentifier,
              restrictedToPID == nil || pid == restrictedToPID,
              // Only apps with a Dock presence own windows a user would expect
              // to see here; this filters out background agents cleanly.
              let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular,
              !excludedBundleIDs.contains(app.bundleIdentifier ?? "")
        else { return nil }
        return ManagedWindow(
            id: id, pid: pid, appName: appName, bundleID: app.bundleIdentifier,
            title: title, frame: frame, layoutFrame: frame, thumbnail: nil
        )
    }

    /// Whether one window is on screen right now. Much cheaper than a snapshot,
    /// so it can be asked several times a second.
    static func isOnScreen(_ id: CGWindowID) -> Bool {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        return info?.first?[kCGWindowIsOnscreen as String] as? Bool ?? false
    }

    /// R3's automatic layout: windows clustered by owning app, with app groups
    /// ordered roughly top-to-bottom, left-to-right by where they sit on
    /// screen — the shape native Mission Control tends to settle into.
    static func autoArranged(_ windows: [ManagedWindow]) -> [ManagedWindow] {
        // A coarse vertical band keeps windows that are only slightly offset
        // from reading as different rows.
        func anchor(_ window: ManagedWindow) -> (CGFloat, CGFloat) {
            ((window.frame.minY / 200).rounded(.down), window.frame.minX)
        }

        func precedes(_ a: (CGFloat, CGFloat), _ b: (CGFloat, CGFloat)) -> Bool {
            a.0 != b.0 ? a.0 < b.0 : a.1 < b.1
        }

        let groups = Dictionary(grouping: windows) { $0.bundleID ?? $0.appName }

        return groups.values
            .map { group -> [ManagedWindow] in
                group.sorted { lhs, rhs in
                    let (a, b) = (anchor(lhs), anchor(rhs))
                    if a != b { return precedes(a, b) }
                    return lhs.id < rhs.id
                }
            }
            .sorted { lhs, rhs in
                let (a, b) = (anchor(lhs[0]), anchor(rhs[0]))
                if a != b { return precedes(a, b) }
                return lhs[0].appName.localizedCaseInsensitiveCompare(rhs[0].appName) == .orderedAscending
            }
            .flatMap { $0 }
    }

    /// R1: the overlay belongs on whichever display the pointer is on.
    static func screenUnderCursor() -> NSScreen {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private static func displayUnderCursor(from displays: [SCDisplay]) -> SCDisplay? {
        let screen = screenUnderCursor()
        guard let number = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber else { return displays.first }
        let displayID = CGDirectDisplayID(number.uint32Value)
        return displays.first { $0.displayID == displayID } ?? displays.first
    }
}
