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
    private let layoutStore: LayoutStore
    private var hasLoadedOnce = false
    /// What the windows looked like when the overview was last open, so tiles
    /// have a picture from the first frame.
    private var lastThumbnails: [CGWindowID: CGImage] = [:]
    /// The part of the desktop `desktopPicture` was taken of.
    private var desktopPicturePlace: CGRect?
    private var needsDesktopPicture = false
    /// Set when this session draws tiles much larger than the saved layout did.
    private var hasOutgrownSavedLayout = false
    /// How far below the best-fitting scale a saved one may be, as a fraction,
    /// and still be reused.
    private static let smallestReusableScale: CGFloat = 0.6
    private var dragStart: (id: CGWindowID, center: CGPoint)?
    /// Stacking order for overlapping tiles. Now that tiles can be placed
    /// freely they can overlap, so the one touched most recently belongs on
    /// top — array order would otherwise decide it arbitrarily.
    private var stackOrder: [CGWindowID: Double] = [:]
    private var stackCounter: Double = 0
    /// Tiles taken down on purpose, and until when a snapshot still listing
    /// them should be disbelieved. A snapshot can predate the action, and a
    /// minimizing window stays on screen for the length of its animation —
    /// either would bring the tile straight back, in a new place.
    private var departed: [CGWindowID: Date] = [:]
    /// Windows and apps asked to go away that haven't yet. Their tiles stay
    /// until they really do.
    private var closing: Set<CGWindowID> = []
    private var quitting: Set<pid_t> = []
    private var departureTasks: [Task<Void, Never>] = []
    /// Shown as a standing notice: without Accessibility the overview draws
    /// normally but none of its controls can work.
    private(set) var needsAccessibility = false

    init(layoutStore: LayoutStore? = nil) {
        self.layoutStore = layoutStore ?? LayoutStore()
    }

    // MARK: - Lifecycle

    func start() {
        clearInteraction()
        state = .loading
        hasLoadedOnce = false
        isRevealed = false
        tileMetrics = nil
        windows = []
        // The wallpaper rarely changes, so last time's stands in until a fresh
        // one has been captured — unless this is a different display.
        let place = CGRect(origin: overlayOrigin, size: overlaySize)
        if place != desktopPicturePlace { desktopPicture = nil }
        desktopPicturePlace = place
        needsDesktopPicture = true
        actionMessage = nil

        let missing = PermissionsManager.missing
        needsAccessibility = missing.contains(.accessibility)
        if missing.contains(.screenRecording) {
            // Without Screen Recording there is nothing to enumerate, so stop
            // here and explain rather than showing an empty grid.
            state = .missingPermissions(missing)
            return
        }

        observeAppTermination()
        showKnownWindows()
        refreshTask = Task { [weak self] in
            await self?.runRefreshLoop()
        }
    }

    /// Puts the tiles up at once, before anything has been captured.
    ///
    /// Waiting for ScreenCaptureKit's window list and then the backdrop left a
    /// spinner on screen for a third of a second when it was warm, and up to
    /// several when it wasn't. Neither is needed to draw the tiles.
    private func showKnownWindows() {
        guard var known = WindowEnumerator.quickWindows() else { return }
        for index in known.indices { known[index].thumbnail = lastThumbnails[known[index].id] }
        lastThumbnails = [:]
        ingest(known)
        state = windows.isEmpty ? .empty : .ready
        scheduleReveal()
    }

    func stop() {
        // Kept only in memory, and replaced within a moment of reopening.
        if !windows.isEmpty {
            lastThumbnails = Dictionary(
                windows.compactMap { window in window.thumbnail.map { (window.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
        }
        clearInteraction()
        refreshTask?.cancel()
        refreshTask = nil
        messageTask?.cancel()
        messageTask = nil
        if let terminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver)
            self.terminationObserver = nil
        }
    }

    /// Forgets anything half-finished.
    ///
    /// Dismissing the overview mid-drag tears the tile down before its gesture
    /// can end, so `endDrag` never runs. Left set, `draggingID` told the next
    /// session's refresh loop a drag was still going, and it never loaded —
    /// the overview sat on its spinner until the app was relaunched.
    private func clearInteraction() {
        dragStart = nil
        draggingID = nil
        hoveredID = nil
        departureTasks.forEach { $0.cancel() }
        departureTasks.removeAll()
        closing.removeAll()
        quitting.removeAll()
        departed.removeAll()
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
            // Only a permissions problem if one is really missing; otherwise
            // it's a hiccup the next cycle will get past.
            let missing = PermissionsManager.missing
            if !hasLoadedOnce, !missing.isEmpty { state = .missingPermissions(missing) }
            return
        }
        guard !Task.isCancelled else { return }

        needsAccessibility = !PermissionsManager.isGranted(.accessibility)
        sourceWindows = snapshot.sourceWindows
        ingest(snapshot.windows)
        state = windows.isEmpty ? .empty : .ready
        // Normally long since done; this covers the quick list being refused.
        scheduleReveal()

        // Side by side, so neither waits for the other.
        async let thumbnails: Void = captureThumbnails()
        if needsDesktopPicture { await captureDesktopPicture(from: snapshot) }
        await thumbnails
    }

    /// Takes in a window list: merge, place, and keep the selection valid.
    /// Returns true for the first list of a session.
    @discardableResult
    func ingest(_ fresh: [ManagedWindow]) -> Bool {
        let isFirstLoad = !hasLoadedOnce
        let selectionCenter = selectedWindow?.normalizedCenter
        reconcile(with: fresh)
        resolvePositions(arrangingAll: isFirstLoad)
        hasLoadedOnce = true
        ensureValidSelection(near: selectionCenter)
        return isFirstLoad
    }

    /// Merges a fresh snapshot into the current list, keeping each tile's
    /// placement: known windows hold their position, vanished ones drop out,
    /// and genuinely new ones arrive without a position for `resolvePositions`
    /// to fill in.
    private func reconcile(with snapshot: [ManagedWindow]) {
        let now = Date()
        departed = departed.filter { $0.value > now }
        let fresh = snapshot.filter { departed[$0.id] == nil }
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
        // A dragged tile whose window vanished takes its gesture with it.
        if let draggingID, !windows.contains(where: { $0.id == draggingID }) {
            dragStart = nil
            self.draggingID = nil
        }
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
        let size = overlaySize

        // Saved slots belonging to tiles already on screen are spoken for.
        // Without this, a second window sharing a title was handed the same
        // slot and landed exactly on top of the first.
        var consumed: Set<Int> = []
        for window in windows where window.normalizedCenter != nil {
            _ = layoutStore.entry(for: window.layoutKey, consumed: &consumed)
        }

        // Saved positions go first, so tiles placed automatically work around
        // the user's arrangement rather than the other way round.
        var unplaced: [Int] = []
        var displaced: [Int] = []
        for index in windows.indices where windows[index].normalizedCenter == nil {
            let id = windows[index].id
            guard let saved = layoutStore.entry(for: windows[index].layoutKey, consumed: &consumed) else {
                unplaced.append(index)
                continue
            }
            if let order = saved.stackOrder {
                stackOrder[id] = order
                stackCounter = max(stackCounter, order)
            }
            // Tiles may be bigger now than when this was saved.
            windows[index].normalizedCenter = OverlayLayout.clampCenter(
                saved.center, tile: windows[index].tileSize(with: metrics), in: size
            )
            // Tiles arranged together go back exactly, overlaps included —
            // the user put them that way. A position remembered from some
            // other arrangement never took these neighbours into account.
            if !arrangingAll || hasOutgrownSavedLayout || saved.isFromEarlierArrangement {
                displaced.append(index)
            }
        }

        for index in displaced {
            let frame = tileFrame(of: windows[index], in: size)
            // Those still waiting their turn don't count as in the way.
            let waiting = Set(displaced.drop { $0 != index })
            let others = windows.indices
                .filter { !waiting.contains($0) && windows[$0].normalizedCenter != nil }
                .map { tileFrame(of: windows[$0], in: size) }
            guard OverlayLayout.isCrowded(frame, by: others) else { continue }
            let center = OverlayLayout.openCenter(
                for: frame.size, near: CGPoint(x: frame.midX, y: frame.midY), avoiding: others, in: size
            )
            windows[index].normalizedCenter = CGPoint(x: center.x / size.width, y: center.y / size.height)
        }
        guard !unplaced.isEmpty else { return }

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
    ///
    /// That only holds while the two are comparable. Holding on to a scale from
    /// a far more crowded overview left a couple of windows drawn as stamps —
    /// permanently, since each drag saved the small scale again. Past that
    /// point tiles grow back, and any that now collide are nudged apart.
    private func sessionMetrics() -> TileMetrics {
        hasOutgrownSavedLayout = false
        let fitted = OverlayLayout.metrics(for: windows, in: overlaySize)
        guard let saved = layoutStore.scale,
              saved < fitted.scale,
              windows.contains(where: { layoutStore.contains($0.layoutKey) })
        else { return fitted }
        if saved < fitted.scale * Self.smallestReusableScale {
            hasOutgrownSavedLayout = true
            return fitted
        }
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
        // Closed, and possibly reopened, while that was in flight: this
        // session's results must not land in the next one.
        guard !Task.isCancelled else { return }
        needsDesktopPicture = false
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

    /// - Parameter origin: where the previous selection was, so that when its
    ///   window goes away the highlight moves to the tile beside it. Jumping
    ///   back to the first tile meant a second ⌘W hit a window across the
    ///   screen from the one being looked at.
    private func ensureValidSelection(near origin: CGPoint? = nil) {
        guard !windows.isEmpty else {
            selectedID = nil
            return
        }
        if let selectedID, windows.contains(where: { $0.id == selectedID }) { return }
        // Edge case: the selected window went away. Land on a real tile rather
        // than pointing at nothing.
        selectedID = (origin.flatMap(closest) ?? readingOrder().first)?.id
    }

    private func closest(to origin: CGPoint) -> ManagedWindow? {
        func distance(_ window: ManagedWindow) -> CGFloat {
            guard let center = window.normalizedCenter else { return .greatestFiniteMagnitude }
            // Normalised units are stretched by the screen's shape; undo that
            // so "closest" means closest to the eye.
            return hypot((center.x - origin.x) * overlaySize.width, (center.y - origin.y) * overlaySize.height)
        }
        return windows.min { distance($0) < distance($1) }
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

    /// Tiles are only dropped once the window is really gone.
    ///
    /// Pressing a close button succeeds even when the app answers with "Save
    /// changes?", so success alone proves nothing. Dropping the tile then hid
    /// the window whose prompt was waiting behind the overview, until the next
    /// refresh put it back somewhere else.
    func close(_ window: ManagedWindow) {
        guard !closing.contains(window.id), !quitting.contains(window.pid) else { return }
        guard succeeded(WindowActions.close(window), .close, window) else { return }
        closing.insert(window.id)
        awaitDeparture(
            isGone: { !WindowEnumerator.isOnScreen(window.id) },
            limit: .milliseconds(1500),
            then: { model in
                model.closing.remove(window.id)
                model.remove(id: window.id)
            },
            otherwise: { model in
                model.closing.remove(window.id)
                model.flash("\(window.appName) hasn\u{2019}t closed that window \u{2014} it may be asking about unsaved work")
            }
        )
    }

    func minimize(_ window: ManagedWindow) {
        guard succeeded(WindowActions.minimize(window), .minimize, window) else { return }
        remove(id: window.id)
    }

    func quitApp(of window: ManagedWindow) {
        guard !quitting.contains(window.pid) else { return }
        guard WindowActions.quitApp(window) else {
            reportFailure(.quit, window)
            return
        }
        awaitQuit(of: window)
    }

    /// The green button. The tile stays — the window is still open, just a
    /// different size — and the next refresh picks up its new shape.
    func zoom(_ window: ManagedWindow) {
        _ = succeeded(WindowActions.zoom(window), .zoom, window)
    }

    func forceQuitApp(of window: ManagedWindow) {
        guard WindowActions.forceQuitApp(window) else {
            reportFailure(.forceQuit, window)
            return
        }
        flash("Force quit \(window.appName)")
        awaitQuit(of: window)
    }

    /// Leaves the tiles up until the app has exited. An app with unsaved work
    /// accepts the request and then asks, which is not the same as quitting.
    private func awaitQuit(of window: ManagedWindow) {
        let pid = window.pid
        quitting.insert(pid)
        awaitDeparture(
            isGone: { NSRunningApplication(processIdentifier: pid)?.isTerminated ?? true },
            limit: .milliseconds(2500),
            then: { model in
                model.quitting.remove(pid)
                model.removeWindows(ofPID: pid)
            },
            otherwise: { model in
                model.quitting.remove(pid)
                model.flash("\(window.appName) hasn\u{2019}t quit \u{2014} it may be asking about unsaved work")
            }
        )
    }

    /// Checks often enough to feel immediate, rather than waiting for the next
    /// refresh, and gives up when something is evidently holding things up.
    private func awaitDeparture(
        isGone: @escaping () -> Bool,
        limit: Duration,
        then gone: @escaping (OverviewModel) -> Void,
        otherwise stuck: @escaping (OverviewModel) -> Void
    ) {
        departureTasks.append(Task { [weak self] in
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                if isGone() {
                    if let self { gone(self) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
                // Dismissed meanwhile; there are no tiles left to update.
                guard !Task.isCancelled else { return }
            }
            if let self { stuck(self) }
        })
    }

    /// Topmost tile under a point, for hit-testing clicks the SwiftUI view
    /// doesn't handle itself — a middle click, for instance.
    func window(at point: CGPoint, in size: CGSize) -> ManagedWindow? {
        windows
            .sorted { zIndex(for: $0) > zIndex(for: $1) }
            .first { tileFrame(of: $0, in: size).contains(point) }
    }

    enum Action: String {
        case close, minimize, zoom, quit
        case forceQuit = "force quit"

        var pastTense: String {
            switch self {
            case .close: return "closed"
            case .minimize: return "minimized"
            case .zoom: return "zoomed"
            case .quit: return "quit"
            case .forceQuit: return "force quit"
            }
        }
    }

    private func succeeded(
        _ outcome: WindowActions.Outcome,
        _ action: Action,
        _ window: ManagedWindow
    ) -> Bool {
        if outcome != .done { reportFailure(action, window, ambiguous: outcome == .ambiguous) }
        return outcome == .done
    }

    private func reportFailure(_ action: Action, _ window: ManagedWindow, ambiguous: Bool = false) {
        flash(Self.failureMessage(
            action, appName: window.appName, ambiguous: ambiguous,
            accessibilityGranted: PermissionsManager.isGranted(.accessibility)
        ))
    }

    static func failureMessage(
        _ action: Action, appName: String, ambiguous: Bool, accessibilityGranted: Bool
    ) -> String {
        switch action {
        case .quit, .forceQuit:
            // Quitting doesn't go through Accessibility, so never blame it.
            return "\(appName) couldn\u{2019}t be \(action.pastTense)"
        case .close, .minimize, .zoom:
            if !accessibilityGranted {
                return "Can\u{2019}t \(action.rawValue) \u{2014} Accessibility permission not granted"
            }
            if ambiguous {
                return "\(appName) has identical windows \u{2014} click this one to \(action.rawValue) it there"
            }
            return "\(appName) wouldn\u{2019}t let that window be \(action.pastTense)"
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

    func remove(id: CGWindowID) {
        removeWindows { $0.id == id }
    }

    private func removeWindows(ofPID pid: pid_t) {
        removeWindows { $0.pid == pid }
    }

    private func removeWindows(where matches: (ManagedWindow) -> Bool) {
        let origin = selectedWindow?.normalizedCenter
        let leaving = windows.filter(matches).map(\.id)
        guard !leaving.isEmpty else { return }
        for id in leaving { departed[id] = Date().addingTimeInterval(2) }

        if let draggingID, leaving.contains(draggingID) {
            dragStart = nil
            self.draggingID = nil
        }
        windows.removeAll(where: matches)
        if windows.isEmpty { state = .empty }
        ensureValidSelection(near: origin)
    }
}
