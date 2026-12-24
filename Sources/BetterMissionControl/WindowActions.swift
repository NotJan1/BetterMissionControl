import AppKit
import ApplicationServices

/// Acts on other apps' windows through the Accessibility API.
///
/// ScreenCaptureKit gives us a `CGWindowID`; the Accessibility API speaks in
/// `AXUIElement`s, and there is no *public* call that bridges the two.
/// (`_AXUIElementGetWindow` does exactly this but is private SPI — the kind of
/// dependency that got HyperDock broken, so it's avoided here.) Instead we
/// match on the attributes both sides expose: owning process, frame, and title.
/// Both report frames in the same top-left-origin global space, so an exact
/// frame match is a strong signal and near-impossible for two windows of one
/// app to share.
@MainActor
enum WindowActions {
    /// How close two frames must be, in points, to count as the same window.
    private static let frameTolerance: CGFloat = 2.0
    /// Minimum confidence before we'll act on a match. A frame origin hit
    /// alone (4) isn't enough; origin+size, or title plus either, is.
    private static let minimumScore = 5

    /// How an action went, in enough detail to tell the user the truth.
    enum Outcome {
        /// The request was delivered. For close and quit that is *not* the same
        /// as the window being gone: the app may stop to ask about unsaved work.
        case done
        /// Two or more windows fit equally well, so nothing was touched.
        case ambiguous
        case failed
    }

    /// Accessibility calls are synchronous, and by default wait six seconds for
    /// an app that isn't answering — six seconds of frozen overview. Set on the
    /// system-wide element, the limit applies to every call this app makes.
    private static let limitMessagingTimeout: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
    }()

    // MARK: - Actions

    /// R8/R6: bring the window forward and give its app focus.
    static func activate(_ window: ManagedWindow) {
        let app = NSRunningApplication(processIdentifier: window.pid)
        if let element = windowToRaise(for: window) {
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        // Activating the app is what actually moves keyboard focus, and works
        // even when Accessibility hasn't been granted yet.
        app?.activate()
    }

    /// R6/R7: close a single window, leaving the app running.
    @discardableResult
    static func close(_ window: ManagedWindow) -> Outcome {
        let element: AXUIElement
        switch axWindow(for: window) {
        case .found(let match): element = match
        case .ambiguous: return .ambiguous
        case .none: return .failed
        }
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXCloseButtonAttribute as CFString,
            &button
        ) == .success, let button else { return .failed }

        // CFTypeRef -> AXUIElement without a force cast.
        let closeButton = button as! AXUIElement
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success ? .done : .failed
    }

    /// R6: minimize. The tile disappears because minimized windows are
    /// excluded from enumeration entirely.
    @discardableResult
    static func minimize(_ window: ManagedWindow) -> Outcome {
        let element: AXUIElement
        switch axWindow(for: window) {
        case .found(let match): element = match
        case .ambiguous: return .ambiguous
        case .none: return .failed
        }
        return AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            kCFBooleanTrue
        ) == .success ? .done : .failed
    }

    /// Presses the green button — zoom, or enter full screen on apps that map
    /// it that way.
    @discardableResult
    static func zoom(_ window: ManagedWindow) -> Outcome {
        let element: AXUIElement
        switch axWindow(for: window) {
        case .found(let match): element = match
        case .ambiguous: return .ambiguous
        case .none: return .failed
        }
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXZoomButtonAttribute as CFString,
            &button
        ) == .success, let button else { return .failed }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success ? .done : .failed
    }

    /// R6: quit the owning app outright, taking all its tiles with it.
    ///
    /// Asks politely: the app runs its normal quit, so it can prompt about
    /// unsaved work.
    @discardableResult
    static func quitApp(_ window: ManagedWindow) -> Bool {
        NSRunningApplication(processIdentifier: window.pid)?.terminate() ?? false
    }

    /// Kills the app immediately, the way Force Quit does.
    ///
    /// Unlike `quitApp` this gives the app no chance to save or object, so
    /// unsaved work is lost. It exists because that's occasionally exactly
    /// what you want from a wedged app.
    @discardableResult
    static func forceQuitApp(_ window: ManagedWindow) -> Bool {
        NSRunningApplication(processIdentifier: window.pid)?.forceTerminate() ?? false
    }

    // MARK: - CGWindowID -> AXUIElement matching

    private enum Match {
        case none
        case ambiguous
        case found(AXUIElement)
    }

    /// The window to act on. Anything destructive goes through here, so a tie
    /// is reported rather than settled by picking one.
    private static func axWindow(for window: ManagedWindow) -> Match {
        let scored = scoredCandidates(for: window)
        switch pick(scored.map(\.score)) {
        case .none: return .none
        case .ambiguous: return .ambiguous
        case .index(let index): return .found(scored[index].element)
        }
    }

    /// Bringing the wrong one of two identical windows forward is harmless and
    /// obvious, so unlike the other actions this settles for the first.
    private static func windowToRaise(for window: ManagedWindow) -> AXUIElement? {
        let scored = scoredCandidates(for: window)
        guard let best = scored.map(\.score.points).max(), best >= minimumScore else { return nil }
        return scored.first { $0.score.points == best }?.element
    }

    private static func scoredCandidates(
        for window: ManagedWindow
    ) -> [(element: AXUIElement, score: MatchScore)] {
        guard AXIsProcessTrusted() else { return [] }
        _ = limitMessagingTimeout

        let appElement = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &value
        ) == .success, let candidates = value as? [AXUIElement]
        else { return [] }

        return candidates.map { ($0, score($0, against: window)) }
    }

    /// How well a candidate fits.
    struct MatchScore: Equatable {
        var points: Int
        /// The titles agree up to a suffix — browsers append their own name to
        /// the one Accessibility reports. Too weak to count towards acting at
        /// all, but enough to separate two candidates that otherwise tie.
        var similarTitle = false
    }

    enum Pick: Equatable {
        case none
        case ambiguous
        case index(Int)
    }

    /// Chooses a candidate, refusing when the best score is shared.
    ///
    /// Two maximised windows of one app have identical frames, so with matching
    /// or unhelpful titles nothing tells them apart. Taking the first closed
    /// the wrong one about half the time.
    static func pick(_ scores: [MatchScore]) -> Pick {
        guard let best = scores.map(\.points).max(), best >= minimumScore else { return .none }
        let leaders = scores.indices.filter { scores[$0].points == best }
        if leaders.count == 1 { return .index(leaders[0]) }
        let similar = leaders.filter { scores[$0].similarTitle }
        return similar.count == 1 ? .index(similar[0]) : .ambiguous
    }

    /// True when one title is the other plus a suffix.
    static func isSimilarTitle(_ a: String, _ b: String) -> Bool {
        !a.isEmpty && !b.isEmpty && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    /// Confidence that `candidate` is the same window as `window`.
    ///
    /// Every candidate is scored, including when the app owns only one AX
    /// window — returning that one unchecked would happily close an unrelated
    /// window whenever the lists disagree (Finder's desktop window, for
    /// instance, is an AX window that no tile corresponds to).
    private static func score(_ candidate: AXUIElement, against window: ManagedWindow) -> MatchScore {
        var score = 0
        if let frame = frame(of: candidate) {
            if abs(frame.origin.x - window.frame.origin.x) <= frameTolerance,
               abs(frame.origin.y - window.frame.origin.y) <= frameTolerance {
                score += 4
            }
            if abs(frame.width - window.frame.width) <= frameTolerance,
               abs(frame.height - window.frame.height) <= frameTolerance {
                score += 3
            }
        }
        let candidateTitle = title(of: candidate) ?? ""
        if !window.title.isEmpty, candidateTitle == window.title {
            score += 3
        }
        return MatchScore(points: score, similarTitle: isSimilarTitle(candidateTitle, window.title))
    }

    /// Explains what `axWindow(for:)` decided, for the self-test harness.
    static func debugMatchDescription(for window: ManagedWindow) -> String {
        guard AXIsProcessTrusted() else { return "accessibility not trusted" }
        let appElement = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
        guard status == .success, let candidates = value as? [AXUIElement] else {
            return "kAXWindows failed (status \(status.rawValue))"
        }
        let scored = candidates.map { candidate -> String in
            let title = title(of: candidate) ?? ""
            let frame = frame(of: candidate).map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" } ?? "no-frame"
            var hasCloseButton = false
            var button: CFTypeRef?
            if AXUIElementCopyAttributeValue(candidate, kAXCloseButtonAttribute as CFString, &button) == .success {
                hasCloseButton = button != nil
            }
            return "[score=\(score(candidate, against: window).points) '\(title)' \(frame) closeButton=\(hasCloseButton)]"
        }
        return "\(candidates.count) candidate(s): \(scored.joined(separator: " "))"
    }

    // MARK: - Attribute readers

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position: CGPoint = axValue(element, kAXPositionAttribute, .cgPoint),
              let size: CGSize = axValue(element, kAXSizeAttribute, .cgSize)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func title(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXTitleAttribute as CFString,
            &value
        ) == .success else { return nil }
        return value as? String
    }

    /// Reads an `AXValue`-wrapped struct (points and sizes arrive boxed).
    private static func axValue<T>(
        _ element: AXUIElement,
        _ attribute: String,
        _ type: AXValueType
    ) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute as CFString,
            &value
        ) == .success, let value else { return nil }

        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == type else { return nil }

        let result = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { result.deallocate() }
        guard AXValueGetValue(axValue, type, result) else { return nil }
        return result.pointee
    }
}
