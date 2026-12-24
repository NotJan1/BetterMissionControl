import CoreGraphics
import Foundation

/// How tiles are sized for one session of the overview.
///
/// Every window is drawn at the *same* scale, which is what makes a big window
/// read as big and a small one as small — the way Mission Control shows them.
/// Fitting each window into a uniform box instead made every tile the same
/// size, differing only in shape.
struct TileMetrics: Equatable {
    /// Points of tile per point of real window.
    let scale: CGFloat
    /// App icon size, the same on every tile.
    let iconSize: CGFloat

    /// Used only before the overlay knows its own size.
    static let fallback = TileMetrics(scale: 0.3, iconSize: 48)
}

/// Geometry for the overview.
///
/// Tiles are placed freely (R4), but they still need a sensible *starting*
/// arrangement, and windows that appear later need somewhere clear to land.
enum OverlayLayout {
    static let spacing: CGFloat = 26
    static let outerPadding: CGFloat = 72
    /// Height of the title line under a tile.
    static let titleHeight: CGFloat = 20
    /// Gap between a tile's thumbnail and its title.
    static let labelSpacing: CGFloat = 4
    static let cornerRadius: CGFloat = 10

    /// Largest a window is ever drawn relative to its real size. Mission
    /// Control never shows a window at full size even when it's the only one
    /// open — past this the overview stops reading as an overview.
    static let maximumScale: CGFloat = 0.7
    /// Narrowest a thumbnail may be, so even a tiny window keeps room for its
    /// four controls. The only place relative size gives way.
    static let minimumThumbnailWidth: CGFloat = 120

    // MARK: - Tile size

    /// Mission Control shows a large icon straddling the bottom edge of each
    /// thumbnail — at a glance you pick windows out by app, not by squinting
    /// at a scaled-down screenshot. It's one size for the whole overview,
    /// following how big a typical tile is so a crowded overview doesn't
    /// drown in icons.
    static func iconSize(typicalWidth: CGFloat) -> CGFloat {
        min(max(typicalWidth * 0.15, 34), 60)
    }

    /// Vertical room a tile needs below its thumbnail: the half of the icon
    /// that hangs past the edge, plus the title.
    static func labelHeight(iconSize: CGFloat) -> CGFloat {
        iconSize / 2 + titleHeight
    }

    /// The exact size a window's thumbnail is drawn at.
    ///
    /// Width comes from the window's real width at the session's scale;
    /// height follows from the aspect ratio, so the thumbnail can never be
    /// stretched out of the window's proportions.
    static func thumbnailSize(window: CGSize, aspect: CGFloat, metrics: TileMetrics) -> CGSize {
        let width = max(window.width * metrics.scale, minimumThumbnailWidth)
        return CGSize(width: width, height: width / max(aspect, 0.01))
    }

    /// Thumbnail plus its label: the tile's real bounds.
    ///
    /// Tiles are framed to this, so a tile's clickable and draggable area
    /// matches what's actually drawn instead of spilling over its neighbours.
    static func tileSize(thumbnail: CGSize, metrics: TileMetrics) -> CGSize {
        CGSize(
            width: thumbnail.width,
            height: thumbnail.height + labelSpacing + labelHeight(iconSize: metrics.iconSize)
        )
    }

    /// Tile sizing at a given scale. The icon follows the median tile, so one
    /// unusually large or small window doesn't set it for everything.
    static func metrics(scale: CGFloat, for windows: [ManagedWindow]) -> TileMetrics {
        let widths = windows
            .map { max($0.layoutFrame.width * scale, minimumThumbnailWidth) }
            .sorted()
        let typical = widths.isEmpty ? 300 : widths[widths.count / 2]
        return TileMetrics(scale: scale, iconSize: iconSize(typicalWidth: typical))
    }

    /// The largest shared scale at which every window fits on screen in the
    /// automatic arrangement.
    static func metrics(for windows: [ManagedWindow], in overlay: CGSize) -> TileMetrics {
        guard !windows.isEmpty, overlay.width > 0, overlay.height > 0 else { return .fallback }

        func fits(_ metrics: TileMetrics) -> Bool {
            rowLayout(tileSizes(windows, metrics), in: overlay).fits
        }

        let largest = metrics(scale: maximumScale, for: windows)
        if fits(largest) { return largest }

        // Packing isn't perfectly monotonic in scale, but the search only
        // ever keeps a scale it has seen fit, so the answer is always valid.
        var low: CGFloat = 0.02
        var high = maximumScale
        for _ in 0 ..< 24 {
            let mid = (low + high) / 2
            if fits(metrics(scale: mid, for: windows)) {
                low = mid
            } else {
                high = mid
            }
        }
        return metrics(scale: low, for: windows)
    }

    // MARK: - Automatic arrangement (R3)

    /// Starting centres, normalised to 0...1, for every window in order —
    /// the app-grouped arrangement of R3.
    static func automaticCenters(
        for windows: [ManagedWindow],
        metrics: TileMetrics,
        in overlay: CGSize
    ) -> [CGPoint] {
        guard overlay.width > 0, overlay.height > 0 else { return [] }
        return rowLayout(tileSizes(windows, metrics), in: overlay).centers.map {
            CGPoint(x: $0.x / overlay.width, y: $0.y / overlay.height)
        }
    }

    private static func tileSizes(_ windows: [ManagedWindow], _ metrics: TileMetrics) -> [CGSize] {
        windows.map { $0.tileSize(with: metrics) }
    }

    /// The area tiles are arranged within: clear of the screen edges, the
    /// menu bar and the Dock.
    ///
    /// The Dock is revealed *over* the overlay while it's open, so a flat
    /// margin wasn't enough: a tile placed low in the free space had its title
    /// drawn underneath the Dock.
    private static func arrangementArea(in overlay: CGSize) -> CGRect {
        let dock = dockFootprint()
        let clearance = max(outerPadding, dock.depth + 20)
        var area = CGRect(origin: .zero, size: overlay).insetBy(dx: outerPadding, dy: outerPadding)
        switch dock.edge {
        case "left":
            area.origin.x = clearance
            area.size.width = overlay.width - clearance - outerPadding
        case "right":
            area.size.width = overlay.width - clearance - outerPadding
        default:
            area.size.height = overlay.height - clearance - outerPadding
        }
        return area
    }

    /// Room to leave at the bottom of the screen for the Dock, when it's there.
    static var bottomClearance: CGFloat {
        let dock = dockFootprint()
        return dock.edge == "bottom" ? dock.depth + 20 : 46
    }

    /// Which edge the Dock is on and how far it reaches in. Measured here, a
    /// 66pt icon size takes 92pt of screen, hence icon size + 26.
    private static func dockFootprint() -> (edge: String, depth: CGFloat) {
        let dock = UserDefaults(suiteName: "com.apple.dock")
        let tileSize = CGFloat(dock?.double(forKey: "tilesize") ?? 0)
        let edge = dock?.string(forKey: "orientation") ?? "bottom"
        return (edge, (tileSize > 0 ? tileSize : 48) + 26)
    }

    /// Tiles flow left to right, wrapping into rows, in the order given — so
    /// the app grouping of the input survives. Each row is centred on its own
    /// contents, the block of rows is centred on screen, and tiles of
    /// different heights sit on their row's centre line.
    private static func rowLayout(_ sizes: [CGSize], in overlay: CGSize) -> (centers: [CGPoint], fits: Bool) {
        let area = arrangementArea(in: overlay)

        var rows: [Range<Int>] = []
        var start = 0
        var rowWidth: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let widened = rowWidth + spacing + size.width
            if index > start, widened > area.width {
                rows.append(start ..< index)
                start = index
                rowWidth = size.width
            } else {
                rowWidth = index == start ? size.width : widened
            }
        }
        if start < sizes.count { rows.append(start ..< sizes.count) }

        let rowHeights = rows.map { row in sizes[row].map(\.height).max() ?? 0 }
        let blockHeight = rowHeights.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let widest = sizes.map(\.width).max() ?? 0
        let fits = blockHeight <= area.height && widest <= area.width

        var centers = Array(repeating: CGPoint.zero, count: sizes.count)
        var y = area.midY - blockHeight / 2
        for (row, height) in zip(rows, rowHeights) {
            let width = sizes[row].map(\.width).reduce(0, +) + spacing * CGFloat(row.count - 1)
            var x = area.midX - width / 2
            for index in row {
                centers[index] = CGPoint(x: x + sizes[index].width / 2, y: y + height / 2)
                x += sizes[index].width + spacing
            }
            y += height + spacing
        }
        return (centers, fits)
    }

    // MARK: - Placing a tile among others

    /// Where a tile should land when others are already placed: the spot it
    /// overlaps least, and among spots that are equally clear, the one nearest
    /// `preferred`. Both in overlay points.
    ///
    /// Without this, a window opened while the overview was up took whatever
    /// slot the automatic arrangement assigned it — ignoring that the tiles
    /// already on screen had long since been placed — and routinely landed
    /// squarely on top of one.
    static func openCenter(
        for tile: CGSize,
        near preferred: CGPoint,
        avoiding placed: [CGRect],
        in overlay: CGSize
    ) -> CGPoint {
        let area = arrangementArea(in: overlay)
        let xRange = centerRange(area.minX, area.maxX, half: tile.width / 2)
        let yRange = centerRange(area.minY, area.maxY, half: tile.height / 2)
        // Keep a gutter around each tile, so clear means "clear with room to
        // spare" rather than edges touching.
        let obstacles = placed.map { $0.insetBy(dx: -spacing / 2, dy: -spacing / 2) }
        let tileArea = max(tile.width * tile.height, 1)

        func overlapBucket(at center: CGPoint) -> Int {
            let rect = CGRect(
                x: center.x - tile.width / 2,
                y: center.y - tile.height / 2,
                width: tile.width,
                height: tile.height
            )
            let overlap = obstacles.reduce(CGFloat(0)) { total, obstacle in
                let shared = rect.intersection(obstacle)
                return shared.isNull ? total : total + shared.width * shared.height
            }
            // Coarse steps (2% of the tile), so a spot that's marginally
            // clearer but across the screen doesn't beat one right there.
            return Int((overlap / tileArea * 50).rounded(.up))
        }

        func distance(_ point: CGPoint) -> CGFloat {
            hypot(point.x - preferred.x, point.y - preferred.y)
        }

        var best = CGPoint(
            x: min(max(preferred.x, xRange.lowerBound), xRange.upperBound),
            y: min(max(preferred.y, yRange.lowerBound), yRange.upperBound)
        )
        var bestBucket = overlapBucket(at: best)
        guard bestBucket > 0 else { return best }

        let step: CGFloat = 12
        for x in stride(from: xRange.lowerBound, through: xRange.upperBound, by: step) {
            for y in stride(from: yRange.lowerBound, through: yRange.upperBound, by: step) {
                let candidate = CGPoint(x: x, y: y)
                let bucket = overlapBucket(at: candidate)
                if bucket < bestBucket || (bucket == bestBucket && distance(candidate) < distance(best)) {
                    best = candidate
                    bestBucket = bucket
                }
            }
        }
        return best
    }

    /// Whether enough of a tile is covered to matter. Tiles that merely brush
    /// past each other are fine where they are.
    static func isCrowded(_ tile: CGRect, by others: [CGRect]) -> Bool {
        let limit = tile.width * tile.height * 0.05
        return others.contains { other in
            let shared = tile.intersection(other)
            return !shared.isNull && shared.width * shared.height > limit
        }
    }

    /// The span a centre can move within while its tile stays inside
    /// `min...max`; a tile too big for the span is simply centred.
    private static func centerRange(_ min: CGFloat, _ max: CGFloat, half: CGFloat) -> ClosedRange<CGFloat> {
        let low = min + half
        let high = max - half
        return low <= high ? low ... high : (min + max) / 2 ... (min + max) / 2
    }

    /// Keeps a tile fully inside the overlay, so a tile can't be stranded
    /// half off-screen where its close button is unreachable.
    static func clampCenter(_ center: CGPoint, tile: CGSize, in size: CGSize) -> CGPoint {
        guard size.width > 0, size.height > 0 else { return center }
        let halfWidth = tile.width / 2
        let halfHeight = tile.height / 2
        let minX = halfWidth / size.width
        let maxX = 1 - halfWidth / size.width
        let minY = halfHeight / size.height
        let maxY = 1 - halfHeight / size.height
        return CGPoint(
            x: min(max(center.x, min(minX, 0.5)), max(maxX, 0.5)),
            y: min(max(center.y, min(minY, 0.5)), max(maxY, 0.5))
        )
    }
}
