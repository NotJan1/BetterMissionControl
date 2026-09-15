import CoreGraphics
import Foundation

/// One remembered tile placement.
struct LayoutEntry: Codable {
    let key: LayoutKey
    /// Tile centre as a fraction of the overlay's size (0...1).
    ///
    /// Normalised rather than absolute so a layout saved on one display still
    /// makes sense on another, and survives a resolution change.
    let center: CGPoint
    /// Where this tile sat in the stack. Optional so layouts written before
    /// stacking existed still decode.
    var stackOrder: Double?
}

/// What's written to disk.
private struct SavedLayout: Codable {
    /// Layouts written before tiles were drawn to scale were a bare array of
    /// entries. Those are deliberately not read: their positions were arranged
    /// around tiles that were all one size, and at true relative sizes the same
    /// centres run into each other.
    var version = 2
    /// The tile scale the layout was arranged at, so reopening reproduces the
    /// same tile sizes and not just the same centres.
    var scale: Double?
    var entries: [LayoutEntry]
}

/// Remembers where the user put each tile (R4).
///
/// Stored as JSON in Application Support — small, inspectable, and easy to
/// delete if it ever gets into a bad state.
@MainActor
final class LayoutStore {
    private let fileURL: URL
    private var entries: [LayoutEntry]
    private(set) var scale: CGFloat?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BetterMissionControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("layout.json")

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(SavedLayout.self, from: data) {
            entries = decoded.entries
            scale = decoded.scale.map { CGFloat($0) }
        } else {
            entries = []
            scale = nil
        }
    }

    var isEmpty: Bool { entries.isEmpty }

    /// Whether any saved placement exists for this window.
    func contains(_ key: LayoutKey) -> Bool {
        entries.contains { $0.key == key }
    }

    /// Saved placement for a window, if one was stored.
    ///
    /// `consumed` lets the caller resolve several windows that share a layout
    /// key — two untitled windows of one app, say — by handing each a
    /// different saved slot instead of stacking them all in one place.
    func entry(for key: LayoutKey, consumed: inout Set<Int>) -> LayoutEntry? {
        for (index, entry) in entries.enumerated()
        where entry.key == key && !consumed.contains(index) {
            consumed.insert(index)
            return entry
        }
        return nil
    }

    func save(_ windows: [ManagedWindow], stackOrder: [CGWindowID: Double], scale: CGFloat) {
        entries = windows.compactMap { window in
            window.normalizedCenter.map {
                LayoutEntry(key: window.layoutKey, center: $0, stackOrder: stackOrder[window.id])
            }
        }
        self.scale = scale
        let layout = SavedLayout(scale: Double(scale), entries: entries)
        guard let data = try? JSONEncoder().encode(layout) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func reset() {
        entries = []
        scale = nil
        try? FileManager.default.removeItem(at: fileURL)
    }
}
