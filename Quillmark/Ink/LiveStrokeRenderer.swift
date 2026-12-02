import CoreGraphics
import QuartzCore
import UIKit

/// Incremental renderer for the in-progress freehand stroke.
///
/// Rebuilding the whole outline on every Apple Pencil event is O(N) per event (O(N²) per stroke).
/// `StrokeSampleFilter` is causal — a new input point only appends samples — so this renderer keeps the
/// filter state between events, processes only new points, and periodically "freezes" a stable prefix
/// of the outline into `frozenLayer` (a sublayer of the live layer, same fill). Per event only the tail
/// (unfrozen samples + predicted touches) is outlined and assigned to the live layer itself.
///
/// The tail outline starts `overlap` samples before the end of the frozen prefix, so the two filled
/// pieces (both round-capped, same opaque color) join without a seam: the frozen outline is exact up to
/// sample `frozenEnd - 2` and the tail outline is exact from sample `tailStart + 2`.
///
/// Only solid, fully opaque, non-highlighter/non-tape strokes are rendered incrementally (overlapping
/// translucent pieces would double-darken); `render` returns `nil` for everything else and callers fall
/// back to the original full rebuild.
final class LiveStrokeRenderer {
    /// Minimum number of newly stable samples before the frozen prefix is rebuilt.
    static let freezeChunk = 64
    /// Most recent input points kept re-processable, because Apple Pencil may still refine their force.
    static let freezeLagPoints = 48
    /// Samples shared by the frozen prefix and the tail outline (must be >= 3 for full coverage).
    static let overlap = 4

    /// Shape layer holding the frozen prefix. Attached lazily as a sublayer of the live layer.
    let frozenLayer = CAShapeLayer()

    private struct Config: Equatable {
        var pen: PenKind
        var width: Float
        var smoothing: Float
        var highlighter: Bool
        var transform: CGAffineTransform
    }

    private struct Checkpoint {
        /// Filter state *before* the point with the same index was processed.
        var state: StrokeSampleFilter.State
        /// Number of samples that existed before that point was processed.
        var sampleCount: Int
    }

    private var config: Config?
    private var filter: StrokeSampleFilter?
    private var state: StrokeSampleFilter.State?
    private var samples: [StrokeSample] = []
    private var checkpoints: [Checkpoint] = []
    private var processedCount = 0
    private var frozenPath: CGPath?
    /// Index of the last sample covered by `frozenPath` (`-1` = nothing frozen).
    private var frozenEnd = -1

    init() {
        frozenLayer.fillRule = .nonZero
        frozenLayer.actions = [
            "path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(),
            "position": NSNull(), "hidden": NSNull(), "opacity": NSNull()
        ]
    }

    /// Frozen prefix currently displayed (in the live layer's coordinates), for presentation mirroring.
    var displayedFrozenPath: CGPath? { frozenLayer.path }

    /// Clears all stroke state and hides the frozen prefix. Call on stroke begin/end/cancel and whenever the
    /// live layer shows anything other than the incremental live stroke.
    func reset() {
        discardState()
        if frozenLayer.path != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frozenLayer.path = nil
            CATransaction.commit()
        }
    }

    /// Notifies the renderer that `points[index]` changed (e.g. a late force estimate). Rewinds the filter
    /// to that point; if the change reaches into the frozen prefix, everything is rebuilt on the next render.
    func invalidate(fromPointIndex index: Int) {
        guard index < processedCount else { return }
        guard index >= 1, index < checkpoints.count else {
            discardState()
            return
        }
        let checkpoint = checkpoints[index]
        if frozenEnd >= checkpoint.sampleCount || checkpoint.sampleCount > samples.count {
            discardState()
            return
        }
        state = checkpoint.state
        samples.removeSubrange(checkpoint.sampleCount..<samples.count)
        checkpoints.removeSubrange(index..<checkpoints.count)
        processedCount = index
    }

    /// Renders the live stroke for `points` (+ `predicted`). Updates `frozenLayer` (attaching it to
    /// `liveLayer` if needed) and returns the tail outline to assign to `liveLayer.path`.
    /// Returns `nil` when incremental rendering does not apply; the caller must then render the full stroke
    /// as before and call `reset()`.
    func render(points: [InkPoint], predicted: [InkPoint], template: InkStroke,
                transform: CGAffineTransform, liveLayer: CAShapeLayer) -> CGPath? {
        guard !points.isEmpty, Self.isEligible(template, liveLayer: liveLayer) else { return nil }
        let highlighter = template.isHighlighter || template.isTape
        let newConfig = Config(pen: template.pen, width: template.width, smoothing: template.smoothing,
                               highlighter: highlighter, transform: transform)
        if config != newConfig || points.count < processedCount {
            discardState()
        }
        config = newConfig

        if filter == nil || state == nil {
            let newFilter = StrokeSampleFilter(pen: template.pen, width: template.width,
                                               smoothing: template.smoothing, highlighter: highlighter)
            let start = newFilter.start(points[0])
            filter = newFilter
            state = start.state
            samples.removeAll(keepingCapacity: true)
            samples.append(start.sample)
            checkpoints.removeAll(keepingCapacity: true)
            // Placeholder for point 0 (never rewound to; a change of point 0 rebuilds everything).
            checkpoints.append(Checkpoint(state: start.state, sampleCount: 0))
            processedCount = 1
        }
        guard let filter = filter, var current = state else { return nil }

        if processedCount < points.count {
            for i in processedCount..<points.count {
                checkpoints.append(Checkpoint(state: current, sampleCount: samples.count))
                if let sample = filter.step(points[i], state: &current) {
                    samples.append(sample)
                }
            }
            processedCount = points.count
            state = current
        }

        freezeIfPossible(pen: template.pen, highlighter: highlighter, transform: transform)
        syncFrozenLayer(with: liveLayer)

        // Tail: unfrozen samples (+ overlap) followed by the predicted touches, exactly as the full
        // `StrokeProcessor.samples(finished: false)` would produce them.
        let tailStart = frozenEnd >= 0 ? max(0, frozenEnd - Self.overlap) : 0
        var tail = Array(samples[tailStart..<samples.count])
        var tailState = current
        for point in predicted {
            if let sample = filter.step(point, state: &tailState) {
                tail.append(sample)
            }
        }
        if points.count + predicted.count > 1, let last = predicted.last ?? points.last {
            StrokeSampleFilter.pullTail(&tail, to: last.location, state: tailState, precedingCount: tailStart)
        }
        if tailStart == 0, !highlighter {
            StrokeProcessor.applyTaper(&tail, pen: template.pen, finished: false)
        }
        return StrokeOutline.path(for: tail, lineStyle: .solid, transform: transform)
    }

    // MARK: Private

    private static func isEligible(_ stroke: InkStroke, liveLayer: CAShapeLayer) -> Bool {
        guard stroke.geometry == nil, stroke.baked == nil,
              !stroke.isTape, !stroke.isHighlighter,
              stroke.resolvedLineStyle == .solid,
              stroke.color.a >= 1 else { return false }
        guard liveLayer.opacity >= 1,
              liveLayer.compositingFilter == nil,
              liveLayer.strokeColor == nil,
              let fill = liveLayer.fillColor, fill.alpha >= 1 else { return false }
        return true
    }

    private func discardState() {
        config = nil
        filter = nil
        state = nil
        samples.removeAll(keepingCapacity: true)
        checkpoints.removeAll(keepingCapacity: true)
        processedCount = 0
        frozenPath = nil
        frozenEnd = -1
    }

    private func freezeIfPossible(pen: PenKind, highlighter: Bool, transform: CGAffineTransform) {
        let lagIndex = processedCount - Self.freezeLagPoints
        guard lagIndex >= 1, lagIndex < checkpoints.count else { return }
        // Samples emitted before point `lagIndex` are final; the very last loop sample is also excluded
        // because the tail pull may still move it.
        let candidate = min(checkpoints[lagIndex].sampleCount - 1, samples.count - 2)
        guard candidate - frozenEnd >= Self.freezeChunk else { return }
        // Re-outline the whole stable prefix as ONE subpath (no overlapping subpaths inside the frozen
        // path, so the non-zero fill never sees opposite windings). Amortized O(N / freezeChunk) per sample.
        var prefix = Array(samples[0...candidate])
        if !highlighter {
            // Matches `applyTaper(finished: false)` on the full array (count >= 4 is guaranteed here).
            StrokeProcessor.applyTaper(&prefix, pen: pen, finished: false)
        }
        frozenPath = StrokeOutline.path(for: prefix, lineStyle: .solid, transform: transform)
        frozenEnd = candidate
    }

    private func syncFrozenLayer(with liveLayer: CAShapeLayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if frozenLayer.superlayer !== liveLayer {
            frozenLayer.removeFromSuperlayer()
            liveLayer.addSublayer(frozenLayer)
        }
        if frozenLayer.frame != liveLayer.bounds {
            frozenLayer.frame = liveLayer.bounds
        }
        frozenLayer.fillColor = liveLayer.fillColor
        if frozenLayer.path !== frozenPath {
            frozenLayer.path = frozenPath
        }
        CATransaction.commit()
    }
}

/// Caches the translated copy of a (rarely changing) path so per-event presentation mirroring of a long
/// frozen live-stroke prefix does not copy it on every Apple Pencil event.
final class TranslatedPathCache {
    private var source: CGPath?
    private var offset: CGPoint = .zero
    private var result: CGPath?

    func translated(_ path: CGPath?, by offset: CGPoint) -> CGPath? {
        guard let path else {
            source = nil
            result = nil
            return nil
        }
        if offset == .zero { return path }
        if let source, source === path, self.offset == offset, let result {
            return result
        }
        var t = CGAffineTransform(translationX: offset.x, y: offset.y)
        let moved = path.copy(using: &t) ?? path
        source = path
        self.offset = offset
        result = moved
        return moved
    }
}
