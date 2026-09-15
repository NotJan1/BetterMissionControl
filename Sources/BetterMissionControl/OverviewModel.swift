import AppKit
import Observation
import ScreenCaptureKit
import SwiftUI

/// The single source of truth behind the overlay's SwiftUI view.
@MainActor
@Observable
final class OverviewModel {
    enum State: Equatable {
        case loading
        case ready
        case empty
        case missingPermissions([Permission])
    }

    private(set) var state: State = .loading
    private(set) var windows: [ManagedWindow] = []
    private(set) var desktopPicture: CGImage?
    var selectedID: CGWindowID?
    /// Which tile the pointer is over. Lives here rather than in the tile view
    /// because SwiftUI's `@State` is a macro whose compiler plugin ships only
    /// with full Xcode, and only one tile can be hovered at a time anyway.
    var hoveredID: CGWindowID?
    private(set) var draggingID: CGWindowID?
    /// Transient banner shown when an action couldn't be carried out, so a
    /// failure says so instead of looking like the overlay ignored the key.
    private(set) var actionMessage: String?
    private var messageTask: Task<Void, Never>?

    /// Set by the controller when the overlay opens. Positions are stored
    /// normalised, so nearly everything here needs the pixel size to resolve.
    var overlaySize: CGSize = .zero
    /// Top-left of the overlay in the same global, y-down space window frames
    /// use, so a window's real position can be expressed in overlay coordinates.
    var overlayOrigin: CGPoint = .zero

    /// False for the first frame after opening, so tiles can start life at
    /// their windows' real positions and animate into the overview the way
    /// Mission Control does.
    private(set) var isRevealed = false

    /// Tile sizing for this session, fixed once the first window list arrives.
    ///
    /// Recomputing it as windows came and went would resize every tile each
    /// time one opened or closed — and tiles the user had placed by hand would
    /// grow into one another.
    private(set) var tileMetrics: TileMetrics?

    var metrics: TileMetrics { tileMetrics ?? .fallback }

    /// How often the overlay re-reads the window list and re-captures
    /// thumbnails while open. Fast enough to feel live (R10), slow enough not
    /// to hammer ScreenCaptureKit.
    private let refreshInterval = Duration.milliseconds(1000)

    private var sourceWindows: [CGWindowID: SCWindow] = [:]
    private var refreshTask: Task<Void, Never>?
    private var terminationObserver: NSObjectProtocol?
    private let layoutStore = LayoutStore()
    private var hasLoadedOnce = false
    private var dragStart: (id: CGWindowID, center: CGPoint)?
    /// Stacking order for overlapping tiles. Now that tiles can be placed
    /// freely they can overlap, so the one touched most recently belongs on
    /// top — array order would otherwise decide it arbitrarily.
    private var stackOrder: [CGWindowID: Double] = [:]
    private var stackCounter: Double = 0

    // MARK: - Lifecycle

    func start() {
        state = .loading
        hasLoadedOnce = false
        isRevealed = false
        tileMetrics = nil
        windows = []
        desktopPicture = nil
        actionMessage = nil

        let missing = PermissionsManager.missing
        if missing.contains(.screenRecording) {
            // Without Screen Recording there is nothing to enumerate, so stop
            // here and explain rather than showing an empty grid.
            state = .missingPermissions(missing)
            return
        }

        observeAppTermination()
        refreshTask = Task { [weak self] in
            await self?.runRefreshLoop()
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        messageTask?.cancel()
        messageTask = nil
        if let terminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver)
            self.terminationObserver = nil
        }
    }

    /// R10: an app quitting elsewhere should update the overlay immediately,
    /// not on the next poll tick.
    private func observeAppTermination() {
        guard terminationObserver == nil else { return }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                self?.removeWindows(ofPID: app.processIdentifier)
            }
        }
    }

    private func runRefreshLoop() async {
        while !Task.isCancelled {
            // Never refresh mid-drag. A full cycle costs ~200ms with a handful
            // of windows open, and landing that on the main actor while the
            // user is dragging is exactly what made dragging stutter and lag
            // behind the pointer.
            if draggingID == nil {
                await refresh()
            }
            try? await Task.sleep(for: refreshInterval)
        }
    }

    // MARK: - Refresh

    /// Counts completed refresh cycles. Used by the self-test to confirm the
    /// loop really does stand down while a drag is in progress.
    private(set) var refreshCount = 0

    private func refresh() async {
        refreshCount += 1
        guard let snapshot = try? await WindowEnumerator.snapshot() else {
            if !hasLoadedOnce { state = .missingPermissions(PermissionsManager.missing) }
            return
        }
        guard !Task.isCancelled else { return }

        sourceWindows = snapshot.sourceWindows
        let isFirstLoad = !hasLoadedOnce
        reconcile(with: snapshot.windows)
        resolvePositions(arrangingAll: isFirstLoad)

        if isFirstLoad {
            hasLoadedOnce = true
            // The backdrop is cheap (~35ms) and needs to be there before the
            // reveal; thumbnails are not, and are left to land afterwards.
            await captureDesktopPicture(from: snapshot)
        }

        state = windows.isEmpty ? .empty : .ready
        ensureValidSelection()

        // Tiles are shown as soon as their geometry is known rather than after
        // every thumbnail is captured — waiting on ~220ms of captures before
        // the overview even appears makes the hotkey feel unresponsive.
        if isFirstLoad {
            scheduleReveal()
        }

        await captureThumbnails()
    }

    /// Merges a fresh snapshot into the current list, keeping each tile's
    /// placement: known windows hold their position, vanished ones drop out,
    /// and genuinely new ones arrive without a position for `resolvePositions`
    /// to fill in.
    private func reconcile(with fresh: [ManagedWindow]) {
        let freshByID = Dictionary(uniqueKeysWithValues: fresh.map { ($0.id, $0) })

        if !hasLoadedOnce {
            windows = fresh
            return
        }

        var updated: [ManagedWindow] = []
        updated.reserveCapacity(fresh.count)

        for existing in windows {
            guard var refreshed = freshByID[existing.id] else { continue }
            // Keep the thumbnail so the tile doesn't blink between captures,
            // and the position so a refresh never moves a tile the user placed.
            refreshed.thumbnail = existing.thumbnail
            refreshed.normalizedCenter = existing.normalizedCenter
            // Keep the geometry the tile was drawn from, so windows reflowing
            // behind the overlay can't resize the tiles in front of it.
            refreshed.layoutFrame = existing.layoutFrame
            updated.append(refreshed)
        }

        let knownIDs = Set(updated.map(\.id))
        updated.append(contentsOf: fresh.filter { !knownIDs.contains($0.id) })
        windows = updated
    }

    /// Gives every tile a centre: the one the user saved if there is one (R4),
    /// otherwise somewhere clear of the tiles already placed.
    ///
    /// - Parameter arrangingAll: true when the whole overview is being laid
    ///   out afresh, so unsaved tiles aim for their slot in the automatic
    ///   app-grouped arrangement (R3). A window that turns up later aims for
    ///   where it really sits on screen instead, since the arrangement has
    ///   long since been rearranged around it.
    private func resolvePositions(arrangingAll: Bool) {
        guard overlaySize.width > 0, overlaySize.height > 0 else { return }
        if tileMetrics == nil {
            tileMetrics = sessionMetrics()
        }
        let metrics = self.metrics
        var consumed: Set<Int> = []

        // Saved positions go first, so tiles placed automatically work around
        // the user's arrangement rather than the other way round.
        var unplaced: [Int] = []
        for index in windows.indices where windows[index].normalizedCenter == nil {
            let id = windows[index].id
            if let saved = layoutStore.entry(for: windows[index].layoutKey, consumed: &consumed) {
                windows[index].normalizedCenter = saved.center
                if let order = saved.stackOrder {
                    stackOrder[id] = order
                    stackCounter = max(stackCounter, order)
                }
            } else {
                unplaced.append(index)
            }
        }
        guard !unplaced.isEmpty else { return }

        let size = overlaySize
        let automatic = arrangingAll
            ? OverlayLayout.automaticCenters(for: windows, metrics: metrics, in: size)
            : []
        var occupied = windows.compactMap { window in
            window.normalizedCenter.map { _ in tileFrame(of: window, in: size) }
        }

        for index in unplaced {
            let tile = windows[index].tileSize(with: metrics)
            let preferred = automatic.indices.contains(index)
                ? CGPoint(x: automatic[index].x * size.width, y: automatic[index].y * size.height)
                : sourceCenter(for: windows[index])
            // With nothing in the way this is exactly the preferred spot, so a
            // fresh overview comes out as the plain automatic arrangement.
            let center = OverlayLayout.openCenter(
                for: tile, near: preferred, avoiding: occupied, in: size
            )
            windows[index].normalizedCenter = CGPoint(x: center.x / size.width, y: center.y / size.height)
            occupied.append(tileFrame(of: windows[index], in: size))
        }
    }

    /// The scale tiles are drawn at this session: the largest that fits every
    /// window, unless the saved layout was arranged smaller.
    ///
    /// Reusing a saved layout's scale reproduces that arrangement exactly.
    /// Growing past it would push hand-placed tiles into one another, whereas
    /// shrinking — to make room for more windows than it was arranged with —
    /// only ever pulls them apart.
    private func sessionMetrics() -> TileMetrics {
        let fitted = OverlayLayout.metrics(for: windows, in: overlaySize)
        guard let saved = layoutStore.scale,
              saved < fitted.scale,
              windows.contains(where: { layoutStore.contains($0.layoutKey) })
        else { return fitted }
        return OverlayLayout.metrics(scale: saved, for: windows)
    }

    private func captureThumbnails() async {
        // Capture each window for the size its own tile is drawn at, so
        // thumbnails stay sharp when few windows make tiles large, and cost
        // less when many windows make them small.
        let metrics = self.metrics
        let targets = windows.compactMap { window in
            sourceWindows[window.id].map {
                (id: window.id, source: $0, drawnSize: window.thumbnailSize(with: metrics))
            }
        }
        guard !targets.isEmpty else { return }

        let scale = tileScale
        let images = await withTaskGroup(
            of: (CGWindowID, CGImage?).self,
            returning: [CGWindowID: CGImage].self
        ) { group in
            for target in targets {
                group.addTask {
                    (target.id, await ThumbnailCapturer.capture(
                        target.source,
                        targetSize: target.drawnSize,
                        backingScale: scale
                    ))
                }
            }
            var collected: [CGWindowID: CGImage] = [:]
            for await (id, image) in group {
                if let image { collected[id] = image }
            }
            return collected
        }

        guard !Task.isCancelled else { return }
        // Applied as a single mutation: assigning into `windows` element by
        // element publishes one observation change per window, so the whole
        // canvas would be invalidated N times per refresh.
        var updated = windows
        for index in updated.indices {
            if let image = images[updated[index].id] {
                updated[index].thumbnail = image
            }
        }
        windows = updated
    }

    /// Backing scale of the display the overlay is on, so captures match the
    /// pixel density they'll be drawn at rather than being upscaled.
    private var tileScale: CGFloat {
        WindowEnumerator.screenUnderCursor().backingScaleFactor
    }

    private func captureDesktopPicture(from snapshot: WindowSnapshot) async {
        guard let display = snapshot.display else { return }
        guard let captured = await ThumbnailCapturer.captureDesktop(
            display: display,
            excluding: snapshot.foregroundWindows
        ) else { return }
        // Blurred once here rather than by a `.blur` modifier in the view,
        // which would re-run a full-screen gaussian on every redraw.
        desktopPicture = ThumbnailCapturer.blurred(captured, radius: 9) ?? captured
    }

    // MARK: - Geometry

    func center(for window: ManagedWindow, in size: CGSize) -> CGPoint {
        let normalized = window.normalizedCenter ?? CGPoint(x: 0.5, y: 0.5)
        return CGPoint(x: normalized.x * size.width, y: normalized.y * size.height)
    }

    /// A tile's bounds in overlay points.
    func tileFrame(of window: ManagedWindow, in size: CGSize) -> CGRect {
        let tile = window.tileSize(with: metrics)
        let center = center(for: window, in: size)
        return CGRect(
            x: center.x - tile.width / 2,
            y: center.y - tile.height / 2,
            width: tile.width,
            height: tile.height
        )
    }

    /// Where the window actually is on screen, in overlay coordinates — the
    /// starting point of the open animation.
    func sourceCenter(for window: ManagedWindow) -> CGPoint {
        CGPoint(
            x: window.layoutFrame.midX - overlayOrigin.x,
            y: window.layoutFrame.midY - overlayOrigin.y
        )
    }

    /// How much bigger the real window is than its tile, so the tile can be
    /// scaled up to match it before animating down into place.
    func sourceScale(for window: ManagedWindow, tile: CGSize) -> CGFloat {
        guard tile.width > 0 else { return 1 }
        return max(window.layoutFrame.width / tile.width, 0.01)
    }

    private func scheduleReveal() {
        guard !isRevealed else { return }
        Task { @MainActor [weak self] in
            // One frame at the source geometry gives SwiftUI something to
            // animate *from*; without it the change collapses into the first
            // layout pass and nothing moves.
            try? await Task.sleep(for: .milliseconds(24))
            guard let self, !self.isRevealed else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                self.isRevealed = true
            }
        }
    }

    // MARK: - Dragging (R4)

    func beginDrag(_ window: ManagedWindow) {
        guard dragStart?.id != window.id else { return }
        dragStart = (window.id, window.normalizedCenter ?? CGPoint(x: 0.5, y: 0.5))
        draggingID = window.id
        selectedID = window.id
        raise(window.id)
    }

    /// Brings a tile to the front of the stack and keeps it there.
    func raise(_ id: CGWindowID) {
        stackCounter += 1
        stackOrder[id] = stackCounter
    }

    func zIndex(for window: ManagedWindow) -> Double {
        stackOrder[window.id] ?? 0
    }

    func updateDrag(_ window: ManagedWindow, translation: CGSize, in size: CGSize) {
        guard let dragStart, dragStart.id == window.id,
              size.width > 0, size.height > 0,
              let index = windows.firstIndex(where: { $0.id == window.id }) else { return }

        let proposed = CGPoint(
            x: dragStart.center.x + translation.width / size.width,
            y: dragStart.center.y + translation.height / size.height
        )
        windows[index].normalizedCenter = OverlayLayout.clampCenter(
            proposed,
            tile: windows[index].tileSize(with: metrics),
            in: size
        )
    }

    func endDrag() {
        guard dragStart != nil else { return }
        dragStart = nil
        draggingID = nil
        layoutStore.save(windows, stackOrder: stackOrder, scale: metrics.scale)
    }

    func resetLayout() {
        layoutStore.reset()
        stackOrder.removeAll()
        stackCounter = 0
        tileMetrics = nil
        for index in windows.indices {
            windows[index].normalizedCenter = nil
        }
        resolvePositions(arrangingAll: true)
    }

    // MARK: - Selection

    private func ensureValidSelection() {
        guard !windows.isEmpty else {
            selectedID = nil
            return
        }
        if let selectedID, windows.contains(where: { $0.id == selectedID }) { return }
        // Edge case: the selected window went away. Land on a real tile rather
        // than pointing at nothing.
        selectedID = readingOrder().first?.id
    }

    var selectedWindow: ManagedWindow? {
        guard let selectedID else { return nil }
        return windows.first { $0.id == selectedID }
    }

    enum SelectionDirection {
        case left, right, up, down, next, previous
    }

    /// R5. Arrow keys can't use column arithmetic any more — once tiles are
    /// placed freely there are no columns — so they pick the nearest tile in
    /// the direction of travel instead.
    func moveSelection(_ direction: SelectionDirection) {
        guard !windows.isEmpty else { return }
        guard let current = selectedWindow, let from = current.normalizedCenter else {
            selectedID = readingOrder().first?.id
            return
        }

        switch direction {
        case .next, .previous:
            let ordered = readingOrder()
            guard let index = ordered.firstIndex(where: { $0.id == current.id }) else { return }
            let step = direction == .next ? 1 : -1
            selectedID = ordered[(index + step + ordered.count) % ordered.count].id
        default:
            if let target = nearest(to: from, going: direction) {
                selectedID = target.id
            }
        }
    }

    /// Top-to-bottom, left-to-right. Rows are banded so tiles that are only
    /// slightly offset still read as being on the same row.
    private func readingOrder() -> [ManagedWindow] {
        windows.sorted { lhs, rhs in
            let a = lhs.normalizedCenter ?? .zero
            let b = rhs.normalizedCenter ?? .zero
            let bandA = (a.y * 8).rounded(.down)
            let bandB = (b.y * 8).rounded(.down)
            if bandA != bandB { return bandA < bandB }
            if a.x != b.x { return a.x < b.x }
            return lhs.id < rhs.id
        }
    }

    private func nearest(to origin: CGPoint, going direction: SelectionDirection) -> ManagedWindow? {
        var best: (window: ManagedWindow, cost: CGFloat)?

        for window in windows where window.id != selectedID {
            guard let center = window.normalizedCenter else { continue }
            let dx = center.x - origin.x
            let dy = center.y - origin.y

            let along: CGFloat
            let across: CGFloat
            switch direction {
            case .left: (along, across) = (-dx, abs(dy))
            case .right: (along, across) = (dx, abs(dy))
            case .up: (along, across) = (-dy, abs(dx))
            case .down: (along, across) = (dy, abs(dx))
            case .next, .previous: continue
            }

            // Must actually lie in the requested direction.
            guard along > 0.005 else { continue }
            // Weight sideways drift heavily so the selection prefers the tile
            // in line with the current one over one that's merely nearer.
            let cost = along + across * 2.5
            if cost < (best?.cost ?? .greatestFiniteMagnitude) {
                best = (window, cost)
            }
        }
        return best?.window
    }

    // MARK: - Window actions

    func activate(_ window: ManagedWindow) {
        WindowActions.activate(window)
    }

    /// Tiles are only dropped when the action actually succeeded.
    ///
    /// Removing optimistically looked fine while everything worked, but on
    /// failure the window was still open, so the next poll re-added it — and
    /// since unknown windows are appended, the tile appeared to jump to the
    /// end of the grid instead of reporting that nothing had happened.
    func close(_ window: ManagedWindow) {
        guard WindowActions.close(window) else {
            reportFailure(action: "close", window: window)
            return
        }
        remove(id: window.id)
    }

    func minimize(_ window: ManagedWindow) {
        guard WindowActions.minimize(window) else {
            reportFailure(action: "minimize", window: window)
            return
        }
        remove(id: window.id)
    }

    func quitApp(of window: ManagedWindow) {
        guard WindowActions.quitApp(window) else {
            reportFailure(action: "quit", window: window)
            return
        }
        removeWindows(ofPID: window.pid)
    }

    /// The green button. The tile stays — the window is still open, just a
    /// different size — and the next refresh picks up its new shape.
    func zoom(_ window: ManagedWindow) {
        guard WindowActions.zoom(window) else {
            reportFailure(action: "zoom", window: window)
            return
        }
    }

    func forceQuitApp(of window: ManagedWindow) {
        guard WindowActions.forceQuitApp(window) else {
            reportFailure(action: "force quit", window: window)
            return
        }
        flash("Force quit \(window.appName)")
        removeWindows(ofPID: window.pid)
    }

    /// Topmost tile under a point, for hit-testing clicks the SwiftUI view
    /// doesn't handle itself — a middle click, for instance.
    func window(at point: CGPoint, in size: CGSize) -> ManagedWindow? {
        windows
            .sorted { zIndex(for: $0) > zIndex(for: $1) }
            .first { tileFrame(of: $0, in: size).contains(point) }
    }

    private func reportFailure(action: String, window: ManagedWindow) {
        if !PermissionsManager.isGranted(.accessibility) {
            flash("Can't \(action) — Accessibility permission not granted")
        } else {
            flash("\(window.appName) wouldn't let that window be \(action)d")
        }
    }

    private func flash(_ message: String) {
        actionMessage = message
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.actionMessage = nil
        }
    }

    private func remove(id: CGWindowID) {
        windows.removeAll { $0.id == id }
        advanceSelection()
    }

    private func removeWindows(ofPID pid: pid_t) {
        windows.removeAll { $0.pid == pid }
        advanceSelection()
    }

    private func advanceSelection() {
        if windows.isEmpty {
            selectedID = nil
            state = .empty
            return
        }
        if let selectedID, windows.contains(where: { $0.id == selectedID }) { return }
        selectedID = readingOrder().first?.id
    }
}
