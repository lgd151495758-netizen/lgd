import Combine
import UIKit

/// Provides frames of the active document area (strictly below the toolbar) for projection.
protocol PresentationContentSource: AnyObject {
    var presentationView: UIView { get }
    /// `true` for interactive HTML pages that may run JS/CSS/canvas animations; `false` for static PDFs.
    var prefersContinuousProjectionRefresh: Bool { get }
    /// `true` while the source is in a sensitive interactive state (e.g. active `WKWebView`
    /// pinch-to-zoom) where dispatching cross-process snapshots can stall the rendering engine.
    var shouldDeferProjectionCapture: Bool { get }
    /// Minimum interval (seconds) between consecutive captures for this source (`0` uses loop default).
    var minimumProjectionCaptureInterval: TimeInterval { get }
    /// Hard floor (seconds) between captures that even forced refreshes must respect, derived from the
    /// measured render cost of this source (`0` = forced refreshes are never delayed).
    var minimumForcedProjectionCaptureInterval: TimeInterval { get }
    /// GPU preview transform (in `captureRect`-point coordinates) mapping the last captured snapshot
    /// onto the live scroll/zoom viewport while snapshots are deferred or in flight.
    var currentProjectionPreviewTransform: CGAffineTransform { get }
    /// Snapshot viewport matching the latest captured frame (`nil` for PDFs / non-scroll-tiled sources).
    var lastCapturedProjectionViewport: ProjectionViewportSnapshot? { get }
    /// Current live scroll/zoom viewport (`nil` for PDFs / non-scroll-tiled sources).
    var liveProjectionViewport: ProjectionViewportSnapshot? { get }
    /// Document backdrop color used behind uncovered edges while scrolling (matches HTML page theme).
    var projectionBackdropColor: UIColor { get }
    /// Called when the external display connects, disconnects, resizes, or changes fill mode.
    func presentationViewportDidChange()
    /// Optional fast localized patch capture (e.g. animating SVG 3D diagram) that updates only the
    /// changing sub-rectangle without re-snapshotting the full 1080p page. Return `true` if handled.
    func capturePresentationPatch(completion: @escaping (LiveMediaOverlayFrame?) -> Void) -> Bool
    /// Captures the visible document content asynchronously on the main thread.
    func capturePresentationFrame(completion: @escaping (UIImage?, CGSize) -> Void)
}

extension PresentationContentSource {
    var prefersContinuousProjectionRefresh: Bool { false }
    var shouldDeferProjectionCapture: Bool { false }
    var minimumProjectionCaptureInterval: TimeInterval { 0 }
    var minimumForcedProjectionCaptureInterval: TimeInterval { 0 }
    var currentProjectionPreviewTransform: CGAffineTransform { .identity }
    var lastCapturedProjectionViewport: ProjectionViewportSnapshot? { nil }
    var liveProjectionViewport: ProjectionViewportSnapshot? { nil }
    var projectionBackdropColor: UIColor { .white }
    func capturePresentationPatch(completion: @escaping (LiveMediaOverlayFrame?) -> Void) -> Bool { false }
}

/// Adaptive backpressure for external-display frame captures so slow `WKWebView.takeSnapshot`
/// calls never pile up inside WebKit's GPU/IPC queue and freeze the page.
enum ProjectionCaptureBackpressure {
    /// Hard watchdog (seconds) in case WebContent terminates without firing the snapshot callback.
    static let inFlightWatchdogSeconds: TimeInterval = 6.0
    /// Captures slower than this threshold insert a proportional cooldown before the next capture.
    static let slowCaptureThreshold: TimeInterval = 0.08
    /// Upper bound on cooldown after a slow snapshot so the external display still stays responsive.
    static let maxCooldownSeconds: TimeInterval = 0.75

    static func cooldown(forCaptureDuration duration: TimeInterval) -> TimeInterval {
        guard duration >= slowCaptureThreshold else { return 0 }
        return min(duration * 1.5, maxCooldownSeconds)
    }

    static func canStartCapture(isCapturing: Bool,
                                inFlightElapsed: TimeInterval,
                                now: TimeInterval,
                                nextAllowedCaptureAt: TimeInterval,
                                sourceMinInterval: TimeInterval,
                                sinceLastDispatch: TimeInterval,
                                shouldDefer: Bool,
                                force: Bool,
                                forcedMinInterval: TimeInterval = 0) -> Bool {
        if shouldDefer {
            return false
        }
        if isCapturing {
            return inFlightElapsed >= inFlightWatchdogSeconds
        }
        if !force {
            if now < nextAllowedCaptureAt {
                return false
            }
            if sourceMinInterval > 0 && sinceLastDispatch < sourceMinInterval {
                return false
            }
        } else if forcedMinInterval > 0 && sinceLastDispatch < forcedMinInterval {
            // Forced refreshes stay queued (`needsFrameCapture`) and fire on the first tick the
            // render-server budget allows, so no frame is lost, only coalesced.
            return false
        }
        return true
    }
}

/// Render-server duty-cycle budget for live HTML projection.
///
/// On iPadOS, `WKWebView.takeSnapshot` for an on-screen web view is a *synchronous* re-render of the
/// whole WebKit layer tree inside the system render server (backboardd), on the main thread. That same
/// render server composites the iPad panel and produces every AirPlay / HDMI output frame. On large,
/// deeply zoomed HTML (Base64 images, KaTeX, SVG/3D canvases) one snapshot can cost 40–150 ms; firing
/// them at 12–24 fps saturates the render server, starves the AirPlay encoder and the TV receiver tears
/// the mirroring session down. (A zero-copy `_UIPortalView` passthrough was tried in v1.6.0/1.6.1:
/// iPadOS does not composite portals across displays, so snapshots remain the only option.) This
/// budget caps snapshots to a bounded fraction of wall time (adaptive to measured cost) and shrinks
/// their pixel size while the page is moving, expensive, or under memory pressure.
enum ProjectionRenderBudget {
    /// Maximum fraction of wall time synchronous snapshots may occupy.
    static let maxDutyCycle: Double = 0.25
    /// Slowest steady-state capture interval (expensive pages still refresh at least ~1 fps).
    static let maxIntervalSeconds: TimeInterval = 1.0
    static let heavyCaptureSeconds: TimeInterval = 0.045
    static let veryHeavyCaptureSeconds: TimeInterval = 0.09
    /// AirPlay mirroring streams at 1080p anyway; rendering wider snapshots only burns GPU and memory.
    static let maxProjectionPixelWidth: Double = 1920
    static let minSnapshotWidthPoints: Double = 480

    /// Fast-attack / slow-decay moving average of capture cost so a sudden expensive zoom level is
    /// throttled within one or two frames, while one cheap frame does not immediately unthrottle.
    static func updatedAverage(_ previous: TimeInterval, sample: TimeInterval) -> TimeInterval {
        let s = max(0, sample)
        guard previous > 0 else { return s }
        let alpha = s > previous ? 0.6 : 0.2
        return previous + (s - previous) * alpha
    }

    /// Minimum spacing between captures so `averageCaptureDuration / interval <= maxDutyCycle`,
    /// tightened at higher `zoomScale` so deep-zoom WebKit tiles never collide with AirPlay encoding.
    static func minimumInterval(averageCaptureDuration avg: TimeInterval,
                                zoomScale: Double = 1.0) -> TimeInterval {
        let dutyInterval = avg > 0 ? min(avg / maxDutyCycle, maxIntervalSeconds) : 0
        let zoomFloor: TimeInterval
        if zoomScale > 2.2 {
            zoomFloor = 0.45
        } else if zoomScale > 1.25 {
            zoomFloor = 0.28
        } else {
            zoomFloor = 0
        }
        return max(dutyInterval, zoomFloor)
    }

    /// Fraction of the preferred snapshot width to render (sharp at rest, lighter while moving/heavy/zoomed).
    static func snapshotWidthScale(averageCaptureDuration avg: TimeInterval,
                                   isMoving: Bool,
                                   memoryPressure: Bool,
                                   zoomScale: Double = 1.0) -> Double {
        var scale = 1.0
        if avg >= veryHeavyCaptureSeconds {
            scale = 0.6
        } else if avg >= heavyCaptureSeconds {
            scale = 0.75
        }
        if zoomScale >= 2.5 {
            scale = min(scale, 0.75)
        } else if zoomScale >= 1.5 {
            scale = min(scale, 0.85)
        }
        if isMoving {
            if zoomScale >= 2.5 {
                scale = min(scale, 0.55)
            } else if zoomScale >= 1.5 {
                scale = min(scale, 0.60)
            } else {
                scale = min(scale, 0.67)
            }
        }
        if memoryPressure {
            scale = min(scale, zoomScale >= 1.5 ? 0.55 : 0.6)
        }
        return scale
    }

    /// Cooldown after pinch-to-zoom ends so WebKit finishes high-DPI tile re-rasterization before
    /// `WKWebView.takeSnapshot` touches the shared render server.
    static func postZoomSettleDelay(forZoomScale zoomScale: Double) -> TimeInterval {
        if zoomScale >= 2.2 { return 0.50 }
        if zoomScale > 1.25 { return 0.38 }
        return 0.22
    }

    /// Coalescing window after Apple Pencil ink commits so multi-stroke writing triggers a single
    /// settled snapshot instead of one full-screen snapshot per stroke.
    static func inkCoalesceDelay(forZoomScale zoomScale: Double) -> TimeInterval {
        zoomScale > 1.25 ? 0.42 : 0.25
    }

    /// Lighter snapshot width scale during active HTML scrolling so each moving frame rasterizes
    /// faster (smaller IOSurface & GPU copy); the post-scroll settle frame immediately restores full
    /// sharpness via `snapshotWidthScale(..., isMoving: false)`.
    static func scrollMotionSnapshotWidthScale(averageCaptureDuration avg: TimeInterval,
                                               memoryPressure: Bool,
                                               zoomScale: Double = 1.0) -> Double {
        var scale = snapshotWidthScale(
            averageCaptureDuration: avg,
            isMoving: true,
            memoryPressure: memoryPressure,
            zoomScale: zoomScale
        )
        if zoomScale >= 2.2 {
            scale = min(scale, 0.50)
        } else if zoomScale >= 1.35 {
            scale = min(scale, 0.55)
        } else {
            scale = min(scale, 0.58)
        }
        return scale
    }

    /// Adaptive capture spacing while actively scrolling an HTML page.
    ///
    /// When unseen content enters the viewport (`hasUncoveredEdge == true`), spacing tracks actual
    /// measured snapshot duration at a bounded render-server duty cycle rather than an artificial
    /// 280–650 ms floor — keeping normal 1x scrolling at ~10–16 fps while automatically backing off
    /// on heavy or deeply zoomed pages so AirPlay never disconnects.
    static func scrollMotionMinimumInterval(averageCaptureDuration avg: TimeInterval,
                                            zoomScale: Double = 1.0,
                                            hasUncoveredEdge: Bool = true,
                                            memoryPressure: Bool = false) -> TimeInterval {
        if memoryPressure {
            let duty = avg > 0 ? min(avg / 0.20, maxIntervalSeconds) : 0
            return max(0.26, duty)
        }
        if !hasUncoveredEdge {
            // Cached scroll backdrop already covers 100% of the viewport (zero white edge);
            // only refresh gently to keep sticky headers and sharpness up to date.
            let duty = avg > 0 ? min(avg / maxDutyCycle, maxIntervalSeconds) : 0
            let floor: TimeInterval = zoomScale > 2.2 ? 0.45 : (zoomScale > 1.35 ? 0.30 : 0.18)
            return max(floor, duty)
        }
        if zoomScale <= 1.35 {
            let duty = avg > 0 ? min(avg / 0.35, 0.45) : 0
            return max(0.055, duty)
        } else if zoomScale <= 2.2 {
            let duty = avg > 0 ? min(avg / 0.28, 0.65) : 0
            return max(0.11, duty)
        } else {
            let duty = avg > 0 ? min(avg / maxDutyCycle, maxIntervalSeconds) : 0
            return max(0.24, duty)
        }
    }

    /// Capture spacing during active SVG/DOM 3D animations. Localized sub-rect patches snapshot a
    /// small fraction of the screen so they can run smoothly (~15-22 fps) without stalling AirPlay.
    static func animationRegionMinimumInterval(averageCaptureDuration avg: TimeInterval,
                                               zoomScale: Double = 1.0,
                                               isLocalizedRegion: Bool) -> TimeInterval {
        if isLocalizedRegion {
            let duty = avg > 0 ? min(avg / 0.35, 0.50) : 0
            let base: TimeInterval = zoomScale > 2.2 ? 0.065 : (zoomScale > 1.25 ? 0.055 : 0.045)
            return max(base, duty)
        }
        let duty = avg > 0 ? min(avg / maxDutyCycle, maxIntervalSeconds) : 0
        let base: TimeInterval = zoomScale > 2.2 ? 0.16 : (zoomScale > 1.25 ? 0.11 : 0.055)
        return max(base, duty)
    }

    static func snapshotWidthPoints(captureWidth: Double, preferredMaxWidth: Double, scale: Double) -> Double {
        guard captureWidth > 0 else { return 0 }
        let target = max(minSnapshotWidthPoints, preferredMaxWidth * max(0.1, min(scale, 1.0)))
        return min(captureWidth, target)
    }
}

/// Scroll & zoom state at the instant a projection snapshot was dispatched.
struct ProjectionViewportSnapshot: Equatable {
    var contentOffset: CGPoint
    var zoomScale: CGFloat
    var captureRect: CGRect
}

/// Pure GPU preview math that maps the last captured snapshot onto the live scroll/zoom viewport
/// at 60 fps (zero `WKWebView.takeSnapshot` during pinch-zoom or zoomed panning) and computes how
/// much of the viewport is still covered by the cached image.
enum ProjectionViewportPreview {
    /// Affine transform in `captureRect`-point coordinates (top-left origin) mapping pixels from
    /// `captured` into the current `live` viewport.
    static func transformInCapturePoints(from captured: ProjectionViewportSnapshot,
                                         to live: ProjectionViewportSnapshot) -> CGAffineTransform {
        guard captured.zoomScale > 0.01, live.zoomScale > 0.01,
              captured.captureRect.width > 1, captured.captureRect.height > 1,
              live.captureRect.width > 1, live.captureRect.height > 1 else {
            return .identity
        }
        if abs(captured.captureRect.width - live.captureRect.width) > 2
            || abs(captured.captureRect.height - live.captureRect.height) > 2 {
            return .identity
        }
        let relScale = live.zoomScale / captured.zoomScale
        guard relScale.isFinite, relScale > 0.05, relScale < 20 else { return .identity }
        let tx = relScale * (captured.contentOffset.x + captured.captureRect.minX)
            - (live.contentOffset.x + live.captureRect.minX)
        let ty = relScale * (captured.contentOffset.y + captured.captureRect.minY)
            - (live.contentOffset.y + live.captureRect.minY)
        guard tx.isFinite, ty.isFinite else { return .identity }
        return CGAffineTransform(a: relScale, b: 0, c: 0, d: relScale, tx: tx, ty: ty)
    }

    /// Fraction in `[0, 1]` of `live.captureRect` still covered by the transformed `captured` image.
    static func coverageRatio(from captured: ProjectionViewportSnapshot,
                              to live: ProjectionViewportSnapshot) -> CGFloat {
        let t = transformInCapturePoints(from: captured, to: live)
        let liveBox = CGRect(origin: .zero, size: live.captureRect.size)
        let liveArea = liveBox.width * liveBox.height
        guard liveArea > 1 else { return 1 }
        let mapped = CGRect(
            x: t.tx,
            y: t.ty,
            width: captured.captureRect.width * t.a,
            height: captured.captureRect.height * t.d
        )
        let overlap = liveBox.intersection(mapped)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return 0 }
        return min(1, max(0, (overlap.width * overlap.height) / liveArea))
    }

    /// Exact fraction in `[0, 1]` of `live.captureRect` covered by the union of `snapshots`
    /// (primary + cached scroll backdrop tiles). Exact for 1D vertical/horizontal scroll and 2D
    /// zoomed panning via an X-strip interval sweep (`snapshots.count <= 6`, O(1) cost).
    static func combinedCoverageRatio(from snapshots: [ProjectionViewportSnapshot],
                                      to live: ProjectionViewportSnapshot) -> CGFloat {
        let liveBox = CGRect(origin: .zero, size: live.captureRect.size)
        let liveArea = liveBox.width * liveBox.height
        guard liveArea > 1 else { return 1 }

        var clipped: [CGRect] = []
        clipped.reserveCapacity(snapshots.count)
        for snap in snapshots {
            if abs(snap.captureRect.width - live.captureRect.width) > 2
                || abs(snap.captureRect.height - live.captureRect.height) > 2 {
                continue
            }
            let t = transformInCapturePoints(from: snap, to: live)
            let mapped = CGRect(
                x: t.tx,
                y: t.ty,
                width: snap.captureRect.width * t.a,
                height: snap.captureRect.height * t.d
            )
            let overlap = liveBox.intersection(mapped)
            if !overlap.isNull, overlap.width > 0.01, overlap.height > 0.01 {
                if (overlap.width * overlap.height) >= liveArea * 0.999 {
                    return 1
                }
                clipped.append(overlap)
            }
        }
        guard !clipped.isEmpty else { return 0 }
        if clipped.count == 1 {
            return min(1, max(0, (clipped[0].width * clipped[0].height) / liveArea))
        }

        var xs: [CGFloat] = []
        xs.reserveCapacity(clipped.count * 2)
        for r in clipped {
            xs.append(r.minX)
            xs.append(r.maxX)
        }
        xs.sort()

        var coveredArea: CGFloat = 0
        for i in 0..<(xs.count - 1) {
            let x0 = xs[i]
            let x1 = xs[i + 1]
            let dx = x1 - x0
            guard dx > 0.01 else { continue }
            let midX = (x0 + x1) * 0.5
            var intervals: [(CGFloat, CGFloat)] = []
            for r in clipped where r.minX <= midX && r.maxX >= midX {
                intervals.append((r.minY, r.maxY))
            }
            guard !intervals.isEmpty else { continue }
            intervals.sort { $0.0 < $1.0 }
            var curStart = intervals[0].0
            var curEnd = intervals[0].1
            var ySum: CGFloat = 0
            for j in 1..<intervals.count {
                let next = intervals[j]
                if next.0 <= curEnd {
                    curEnd = max(curEnd, next.1)
                } else {
                    ySum += curEnd - curStart
                    curStart = next.0
                    curEnd = next.1
                }
            }
            ySum += curEnd - curStart
            coveredArea += dx * ySum
        }
        return min(1, max(0, coveredArea / liveArea))
    }

    /// Converts a capture-point transform into the external display container's coordinate space.
    static func transformForDisplay(captureTransform: CGAffineTransform,
                                    captureSize: CGSize,
                                    displaySize: CGSize) -> CGAffineTransform {
        guard captureSize.width > 0, captureSize.height > 0,
              displaySize.width > 0, displaySize.height > 0 else {
            return .identity
        }
        let sx = displaySize.width / captureSize.width
        let sy = displaySize.height / captureSize.height
        return CGAffineTransform(
            a: captureTransform.a,
            b: captureTransform.b,
            c: captureTransform.c,
            d: captureTransform.d,
            tx: captureTransform.tx * sx,
            ty: captureTransform.ty * sy
        )
    }
}

/// Pure retention & deduplication policy for the bounded scroll-history backdrop cache.
/// Keeps recently captured HTML viewports behind the active snapshot so scrolling back and forth
/// renders at 60 fps with zero white edges while strictly bounding iPad RAM usage.
enum ProjectionScrollBackdropPolicy {
    static let maxTilesNormal: Int = 5
    static let maxTilesZoomed: Int = 3

    static func maxTileCount(zoomScale: CGFloat, memoryPressure: Bool) -> Int {
        if memoryPressure { return 0 }
        return zoomScale > 1.35 ? maxTilesZoomed : maxTilesNormal
    }

    static func isCompatible(_ a: ProjectionViewportSnapshot, with b: ProjectionViewportSnapshot) -> Bool {
        guard a.zoomScale > 0.01, b.zoomScale > 0.01 else { return false }
        if abs(a.zoomScale - b.zoomScale) > 0.015 { return false }
        if abs(a.captureRect.width - b.captureRect.width) > 2
            || abs(a.captureRect.height - b.captureRect.height) > 2 {
            return false
        }
        return true
    }

    /// Returns `true` when two snapshots at the same zoom cover nearly the same region, so the
    /// newer snapshot replaces the older one in place instead of consuming an extra cache slot.
    static func isNearDuplicate(_ existing: ProjectionViewportSnapshot,
                                of candidate: ProjectionViewportSnapshot) -> Bool {
        guard isCompatible(existing, with: candidate) else { return false }
        let dx = abs(existing.contentOffset.x - candidate.contentOffset.x)
        let dy = abs(existing.contentOffset.y - candidate.contentOffset.y)
        return dx < candidate.captureRect.width * 0.22 && dy < candidate.captureRect.height * 0.22
    }

    /// Inserts `outgoing` into `existing` (ordered oldest -> newest), discarding incompatible tiles,
    /// replacing near-duplicates in place, and evicting the tile farthest from `live` past `maxCount`.
    static func updatedEntries<T>(_ existing: [(viewport: ProjectionViewportSnapshot, payload: T)],
                                  adding outgoing: (viewport: ProjectionViewportSnapshot, payload: T),
                                  relativeTo live: ProjectionViewportSnapshot,
                                  maxCount: Int) -> [(viewport: ProjectionViewportSnapshot, payload: T)] {
        guard maxCount > 0, isCompatible(outgoing.viewport, with: live) else { return [] }
        var kept = existing.filter { item in
            isCompatible(item.viewport, with: live) && !isNearDuplicate(item.viewport, of: outgoing.viewport)
        }
        kept.append(outgoing)
        while kept.count > maxCount {
            var farthestIndex = 0
            var farthestDistSq: CGFloat = -1
            for (i, item) in kept.enumerated() {
                let dx = item.viewport.contentOffset.x - live.contentOffset.x
                let dy = item.viewport.contentOffset.y - live.contentOffset.y
                let distSq = dx * dx + dy * dy
                if distSq > farthestDistSq {
                    farthestDistSq = distSq
                    farthestIndex = i
                }
            }
            kept.remove(at: farthestIndex)
        }
        return kept
    }
}

/// Pure decision policy for adaptive projection capture rate so iPad Air 4 stays cool during
/// long lectures while keeping interactive HTML animations and PDF scrolling silky smooth.
struct ProjectionRefreshDecision: Equatable {
    enum Mode: Equatable {
        /// Display link paused (0 fps background captures; 60fps vector ink/laser still runs live).
        case paused
        /// Full 24 fps capture during active scrolling, zooming, DOM changes, or ink commit.
        case active
        /// Low-power 6 fps keepalive pulse for idle interactive HTML courseware animations.
        case lowPowerPulse
    }

    var mode: Mode
    var shouldCaptureImmediately: Bool
}

enum ProjectionRefreshPolicy {
    static let staticBurstWindow: TimeInterval = 0.65
    static let interactiveActiveWindow: TimeInterval = 2.5
    static let mirrorActiveWindow: TimeInterval = 2.0

    static func decide(isFrozen: Bool,
                       smartPowerSaving: Bool,
                       isShowingContentOnly: Bool,
                       prefersContinuous: Bool,
                       secondsSinceActivity: TimeInterval) -> ProjectionRefreshDecision {
        if isFrozen {
            return ProjectionRefreshDecision(mode: .paused, shouldCaptureImmediately: false)
        }
        guard smartPowerSaving else {
            return ProjectionRefreshDecision(mode: .active, shouldCaptureImmediately: true)
        }
        if !isShowingContentOnly {
            if secondsSinceActivity < mirrorActiveWindow {
                return ProjectionRefreshDecision(mode: .active, shouldCaptureImmediately: true)
            }
            return ProjectionRefreshDecision(mode: .lowPowerPulse, shouldCaptureImmediately: false)
        }
        if prefersContinuous {
            if secondsSinceActivity < interactiveActiveWindow {
                return ProjectionRefreshDecision(mode: .active, shouldCaptureImmediately: true)
            }
            return ProjectionRefreshDecision(mode: .lowPowerPulse, shouldCaptureImmediately: false)
        } else {
            if secondsSinceActivity < staticBurstWindow {
                return ProjectionRefreshDecision(mode: .active, shouldCaptureImmediately: true)
            }
            return ProjectionRefreshDecision(mode: .paused, shouldCaptureImmediately: false)
        }
    }
}

struct PendingOverlayStroke {
    var path: CGPath
    var color: CGColor?
    var opacity: Float
    var isHighlighter: Bool
    var fillPath: CGPath? = nil
    var fillColor: CGColor? = nil
}

/// Chrome-free geometry tool state mirrored onto the external display when the teacher enables
/// "大屏显示尺规", so students can watch compass constructions and protractor angle measurements live.
enum ProjectedGeometryAid {
    case none
    case compass(CompassState, sweep: CompassSweep?, strokeColor: CGColor)
    case protractor(ProtractorState)
}

/// Hardware-composited live media patch (streamed 2D/WebGL `<canvas>` or localized SVG region
/// snapshot) drawn above the cached full-page image and below the native ink/laser overlay.
struct LiveMediaOverlayFrame {
    let id: String
    let image: CGImage
    /// Bounding rectangle in `captureRect`-point coordinates (origin = top-left of `captureRect`).
    let rectInCapture: CGRect
    /// Reference `captureRect.size` matching `rectInCapture`.
    let sourceSize: CGSize
    /// Corner radius in `captureRect` points.
    let cornerRadius: CGFloat
}

/// Real-time vector ink state mirrored directly onto the external display at 60 fps while drawing,
/// erasing, or using the laser pointer, so marks appear immediately without waiting for a snapshot.
struct LiveOverlayState {
    /// Size of the captured rectangle (matches the image passed to `PresentationViewController`).
    var sourceSize: CGSize = .zero
    /// Vertical offset of the captured rectangle inside the editor view (`0` in most cases).
    var captureOriginY: CGFloat = 0
    var strokePath: CGPath?
    var strokeColor: CGColor?
    var strokeOpacity: Float = 1
    var isHighlighter: Bool = false
    var fillPath: CGPath? = nil
    var fillColor: CGColor? = nil
    var pendingStrokes: [PendingOverlayStroke] = []
    var cursorPath: CGPath?
    var laserGlowPath: CGPath?
    var laserCorePath: CGPath?
    var laserColor: CGColor?
    var laserOpacity: Float = 1
    var geometryAid: ProjectedGeometryAid = .none
    /// Frozen prefix of the live stroke (same color/opacity as `strokePath`, which then only holds the
    /// tail). Changes rarely, so the external display re-transforms it only when it changes.
    var strokeFrozenPath: CGPath? = nil

    static let empty = LiveOverlayState()
}

enum PresentationFillMode: String, Codable, CaseIterable, Identifiable {
    /// Matches the external screen's exact aspect ratio by adjusting the captured page height
    /// (extending downward on taller displays like 16:10 / 3:2 / 4:3, or slicing vertically on
    /// wider 16:9 displays) — fills all four edges with no black bars and no distortion.
    case fillScreen
    /// Shows the exact iPad content area centered on the external screen (letterboxed if needed).
    case aspectFit

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fillScreen: return "全屏无黑边"
        case .aspectFit: return "适应屏幕"
        }
    }
}

/// Geometry that adapts the editor's scrollable viewport to fill any external monitor aspect ratio.
struct PresentationViewport: Equatable {
    /// Height to give the scrollable content view (`>= visibleSize.height`).
    var contentHeight: CGFloat
    /// Extra height extending past the bottom of the iPad editor view (added to `contentInset.bottom`).
    var extraBottomInset: CGFloat
    /// Sub-rect of the content view to snapshot for the external display.
    var captureRect: CGRect

    static func compute(visibleSize: CGSize,
                        externalSize: CGSize?,
                        fillMode: PresentationFillMode,
                        focusY: CGFloat? = nil,
                        currentOriginY: CGFloat = 0) -> PresentationViewport {
        let w = visibleSize.width
        let h = visibleSize.height
        guard w > 0, h > 0 else {
            return PresentationViewport(contentHeight: 0, extraBottomInset: 0, captureRect: .zero)
        }
        guard fillMode == .fillScreen,
              let externalSize, externalSize.width > 0, externalSize.height > 0 else {
            return PresentationViewport(contentHeight: h, extraBottomInset: 0,
                                        captureRect: CGRect(x: 0, y: 0, width: w, height: h))
        }

        let externalAspect = externalSize.width / externalSize.height
        let desiredHeight = w / externalAspect

        if desiredHeight >= h {
            // External display is taller/squarer than the iPad content strip (e.g. 16:10, 3:2,
            // 1.44 AirPlay, 4:3 projector). Extend the scrollable view downward so the snapshot
            // includes the extra lines below and fills the external screen edge-to-edge.
            let maxHeight = max(h, w * 1.6)
            let targetHeight = min(ceil(desiredHeight), maxHeight)
            return PresentationViewport(contentHeight: targetHeight,
                                        extraBottomInset: max(0, targetHeight - h),
                                        captureRect: CGRect(x: 0, y: 0, width: w, height: targetHeight))
        } else {
            // External display is wider than the iPad content strip (e.g. 16:9 monitor, or iPad
            // in portrait projecting to a landscape screen). Capture a full-width slice matching
            // the external aspect ratio and keep the active pen position inside it.
            let captureHeight = max(1, min(h, floor(desiredHeight)))
            let maxOriginY = max(0, h - captureHeight)
            var originY = min(max(0, currentOriginY), maxOriginY)
            if let focusY {
                let margin = min(48, captureHeight * 0.15)
                if focusY < originY + margin {
                    originY = max(0, focusY - margin)
                } else if focusY > originY + captureHeight - margin {
                    originY = min(maxOriginY, focusY - captureHeight + margin)
                }
            }
            return PresentationViewport(contentHeight: h,
                                        extraBottomInset: 0,
                                        captureRect: CGRect(x: 0, y: originY, width: w, height: captureHeight))
        }
    }
}

enum PresentationLayout {
    /// Target frame in `bounds` for a captured image of `size`.
    static func frame(for size: CGSize, in bounds: CGRect, mode: PresentationFillMode) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let fitted = aspectFit(size, in: bounds)
        if mode == .fillScreen,
           abs(fitted.width - bounds.width) <= 3,
           abs(fitted.height - bounds.height) <= 3 {
            // Eliminate 1–2 px rounding seams when the captured rect already matches the screen aspect.
            return bounds
        }
        return fitted
    }

    /// Largest rect with the aspect ratio of `size` centered in `bounds`.
    static func aspectFit(_ size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }
}

/// Bridges UIKit's iPadOS 27+ `UISceneAccessory` API dynamically via Objective-C runtime so the app
/// compiles cleanly on Xcode 26 SDK while still registering external display accessories on iPadOS 27+.
enum SceneAccessoryBridge {
    private static let accessoryClassName = "UISceneAccessory"
    private static let makeWithUserInfoSelector = NSSelectorFromString("externalNonInteractiveSceneAccessoryWithConfiguration:userInfo:")
    private static let makeSelector = NSSelectorFromString("externalNonInteractiveSceneAccessoryWithConfiguration:")
    private static let registerSelector = NSSelectorFromString("registerSceneAccessory:")
    private static let unregisterSelector = NSSelectorFromString("unregisterSceneAccessory:")

    static var isSupportedByOS: Bool {
        NSClassFromString(accessoryClassName) != nil
    }

    static func registerExternalDisplay(on viewController: UIViewController) -> AnyObject? {
        guard let accessoryClass: AnyClass = NSClassFromString(accessoryClassName) else { return nil }
        guard viewController.responds(to: registerSelector) else { return nil }

        let config = UISceneConfiguration(name: "External Display", sessionRole: .windowExternalDisplayNonInteractive)
        config.delegateClass = ExternalDisplaySceneDelegate.self

        let clsObject = accessoryClass as AnyObject
        let accessory: AnyObject?
        if clsObject.responds(to: makeWithUserInfoSelector) {
            accessory = clsObject.perform(makeWithUserInfoSelector, with: config, with: nil)?.takeUnretainedValue()
        } else if clsObject.responds(to: makeSelector) {
            accessory = clsObject.perform(makeSelector, with: config)?.takeUnretainedValue()
        } else {
            return nil
        }
        guard let accessory else { return nil }
        return viewController.perform(registerSelector, with: accessory)?.takeUnretainedValue()
    }

    static func unregister(_ token: AnyObject?, from viewController: UIViewController?) {
        guard let token, let viewController, viewController.responds(to: unregisterSelector) else { return }
        _ = viewController.perform(unregisterSelector, with: token)
    }
}

/// Manages AirPlay / cable external display presentation ("投屏仅显示内容").
final class PresentationCenter: ObservableObject {
    static let shared = PresentationCenter()

    enum AttachmentKind: String {
        case none = "未连接"
        case sceneDelegate = "SceneDelegate"
        case connectedScene = "ConnectedScene"
        case screenFallback = "ScreenFallback"
    }

    @Published private(set) var isExternalDisplayConnected = false
    @Published private(set) var connectionSummary = "未检测到外接屏幕"

    /// On: external screen shows only the document content (below the toolbar).
    /// Off: external screen shows the entire iPad window.
    @Published var contentOnly: Bool {
        didSet {
            defaults.set(contentOnly, forKey: Self.contentOnlyKey)
            notifyViewportChanged()
            updateOverlayVisibility()
            requestFrameRefresh()
        }
    }

    @Published var fillMode: PresentationFillMode {
        didSet {
            defaults.set(fillMode.rawValue, forKey: Self.fillModeKey)
            presenter?.fillMode = fillMode
            notifyViewportChanged()
            requestFrameRefresh()
        }
    }

    /// On: freezes the external display on its current frame so the teacher can scroll or look up
    /// answers on the iPad privately, then unfreeze to resume live projection immediately.
    @Published var isFrozen: Bool = false {
        didSet {
            guard isFrozen != oldValue else { return }
            if isFrozen {
                displayLink?.isPaused = true
                presenter?.resetScrollBackdropState()
                presenter?.updateLiveMediaOverlays([])
                presenter?.updateLiveOverlay(.empty)
            } else {
                updateOverlayVisibility()
                requestFrameRefresh()
            }
        }
    }

    /// On: pauses static PDF background screenshots when idle (0 fps) and steps idle HTML capture
    /// down to 6 fps to dramatically reduce heat and battery drain on iPad Air 4.
    @Published var smartPowerSaving: Bool {
        didSet {
            defaults.set(smartPowerSaving, forKey: Self.smartPowerSavingKey)
            markContentActive()
        }
    }

    /// On (default): mirrors the virtual Compass and Protractor (dial, rays & degree readout,
    /// without iPad control buttons) onto the big screen so students can watch demonstrations live.
    @Published var showGeometryToolsOnExternalDisplay: Bool {
        didSet {
            defaults.set(showGeometryToolsOnExternalDisplay, forKey: Self.showGeometryToolsKey)
            updateOverlayVisibility()
        }
    }

    static let framesPerSecond: Float = 24
    static let idlePulseFramesPerSecond: Float = 6
    private static let contentOnlyKey = "presentation.contentOnly"
    private static let fillModeKey = "presentation.fillMode.v2"
    private static let smartPowerSavingKey = "presentation.smartPowerSaving.v1"
    private static let showGeometryToolsKey = "presentation.showGeometryTools.v1"

    private let defaults: UserDefaults
    private var externalWindow: UIWindow?
    private weak var externalScene: UIWindowScene?
    private weak var externalScreen: UIScreen?
    private weak var presenter: PresentationViewController?
    private var attachmentKind: AttachmentKind = .none

    private weak var contentSource: PresentationContentSource?
    private var liveOverlay: LiveOverlayState = .empty
    private var previewTransform: CGAffineTransform = .identity

    private var accessoryTokens: [ObjectIdentifier: (host: WeakViewController, token: AnyObject)] = [:]
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var currentLoopMode: ProjectionRefreshDecision.Mode = .active
    private var lastActivityAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var lastCaptureDispatchedAt: CFAbsoluteTime = 0
    private var nextAllowedCaptureAt: CFAbsoluteTime = 0
    private var needsFrameCapture = false
    private var isCapturingFrame = false
    private var captureStartedAt: CFAbsoluteTime = 0
    private var captureRequestToken: UInt64 = 0
    private var memoryPressureUntil: CFAbsoluteTime = 0
    private var observers: [NSObjectProtocol] = []
    private var isObserving = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        contentOnly = defaults.object(forKey: Self.contentOnlyKey) as? Bool ?? true
        smartPowerSaving = defaults.object(forKey: Self.smartPowerSavingKey) as? Bool ?? true
        showGeometryToolsOnExternalDisplay = defaults.object(forKey: Self.showGeometryToolsKey) as? Bool ?? true
        if let raw = defaults.string(forKey: Self.fillModeKey), let saved = PresentationFillMode(rawValue: raw) {
            fillMode = saved
        } else {
            fillMode = .fillScreen
        }
    }

    deinit {
        stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Whether the external screen currently shows document content only.
    var isShowingContentOnly: Bool {
        isExternalDisplayConnected && contentOnly && contentSource?.presentationView.window != nil
    }

    /// Current logical size of the external display canvas (points), or `nil` when disconnected.
    var externalDisplaySize: CGSize? {
        guard isExternalDisplayConnected else { return nil }
        if let bounds = presenter?.view.bounds, bounds.width > 0, bounds.height > 0 {
            return bounds.size
        }
        if let bounds = externalScreen?.bounds, bounds.width > 0, bounds.height > 0 {
            return bounds.size
        }
        return nil
    }

    /// Target width in points for `WKSnapshotConfiguration.snapshotWidth` so snapshots stay sharp
    /// at the external monitor's resolution without oversampling.
    var preferredSnapshotMaxWidthPoints: Double {
        guard let screen = externalScreen else { return 960 }
        let extPixelWidth = min(Double(screen.bounds.width * screen.scale), ProjectionRenderBudget.maxProjectionPixelWidth)
        let mainScale = Double(max(UIScreen.main.scale, 1))
        return min(max(extPixelWidth / mainScale, 640), 1280)
    }

    /// `true` for a few seconds after a system memory warning; sources render lighter snapshots meanwhile.
    var isUnderMemoryPressure: Bool {
        CFAbsoluteTimeGetCurrent() < memoryPressureUntil
    }

    /// Backs off projection capture after a memory warning so the AirPlay encoder and WebKit keep
    /// headroom instead of the system tearing down the mirroring session or the WebContent process.
    func handleMemoryWarning() {
        let now = CFAbsoluteTimeGetCurrent()
        memoryPressureUntil = now + 8.0
        nextAllowedCaptureAt = max(nextAllowedCaptureAt, now + 0.6)
        presenter?.clearBackdropTiles()
    }

    /// Optimal backing scale factor for PDF projection capture matching the external display's actual
    /// pixel width (avoids rendering wasteful 15 MB 2x bitmaps for a 1080p classroom projector).
    func preferredPDFCaptureScale(forCaptureWidth width: CGFloat, screenScale: CGFloat) -> CGFloat {
        guard width > 0 else { return min(max(screenScale, 1), 2) }
        let extPixelWidth: CGFloat
        if let screen = externalScreen {
            extPixelWidth = screen.bounds.width * screen.scale
        } else {
            extPixelWidth = 1920
        }
        let needed = extPixelWidth / width
        return min(max(needed, 1.0), min(max(screenScale, 1.0), 2.0))
    }

    // MARK: Observation & Discovery

    func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIScene.willConnectNotification,
            UIScene.didDisconnectNotification,
            UIScreen.didConnectNotification,
            UIScreen.didDisconnectNotification,
            UIScreen.modeDidChangeNotification,
            UIScreen.capturedDidChangeNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scanDisplays()
            }
            observers.append(token)
        }
        let memoryToken = center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                             object: nil, queue: .main) { [weak self] _ in
            self?.handleMemoryWarning()
        }
        observers.append(memoryToken)
        scanDisplays()
    }

    func registerSceneAccessory(on viewController: UIViewController) {
        let key = ObjectIdentifier(viewController)
        guard accessoryTokens[key] == nil else { return }
        if let token = SceneAccessoryBridge.registerExternalDisplay(on: viewController) {
            accessoryTokens[key] = (WeakViewController(viewController), token)
            updateSummary()
        }
    }

    func unregisterSceneAccessory(from viewController: UIViewController) {
        let key = ObjectIdentifier(viewController)
        guard let entry = accessoryTokens.removeValue(forKey: key) else { return }
        SceneAccessoryBridge.unregister(entry.token, from: entry.host.value ?? viewController)
        updateSummary()
    }

    /// Scans connected `UIWindowScene`s and `UIScreen`s to attach or detach automatically.
    func scanDisplays() {
        let connectedScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let externalWindowScene = connectedScenes.first { scene in
            scene.session.role == .windowExternalDisplayNonInteractive || scene.screen !== UIScreen.main
        }

        if let externalWindowScene {
            if externalScene !== externalWindowScene {
                attach(windowScene: externalWindowScene, kind: .connectedScene)
            } else {
                externalWindowScene.screen.overscanCompensation = .none
                notifyViewportChanged()
            }
            updateSummary()
            return
        }

        if let secondaryScreen = UIScreen.screens.first(where: { $0 !== UIScreen.main }) {
            if externalScreen !== secondaryScreen || externalWindow == nil {
                attachFallback(screen: secondaryScreen)
            } else {
                secondaryScreen.overscanCompensation = .none
                notifyViewportChanged()
            }
            updateSummary()
            return
        }

        if externalWindow != nil || isExternalDisplayConnected {
            detach()
        } else {
            updateSummary()
        }
    }

    // MARK: External Display Lifecycle

    @discardableResult
    func attach(windowScene: UIWindowScene, kind: AttachmentKind) -> UIWindow {
        if let existing = externalWindow, externalScene === windowScene {
            windowScene.screen.overscanCompensation = .none
            return existing
        }
        detach()
        // Remove TV/AirPlay overscan margins so content reaches all four edges of the monitor.
        windowScene.screen.overscanCompensation = .none
        let presenter = PresentationViewController()
        presenter.fillMode = fillMode
        presenter.onBoundsChanged = { [weak self] in
            self?.notifyViewportChanged()
            self?.updateSummary()
        }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        self.externalWindow = window
        self.externalScene = windowScene
        self.externalScreen = windowScene.screen
        self.presenter = presenter
        self.attachmentKind = kind
        isExternalDisplayConnected = true
        updateSummary()
        notifyViewportChanged()
        updateOverlayVisibility()
        start()
        requestFrameRefresh()
        return window
    }

    private func attachFallback(screen: UIScreen) {
        detach()
        screen.overscanCompensation = .none
        let presenter = PresentationViewController()
        presenter.fillMode = fillMode
        presenter.onBoundsChanged = { [weak self] in
            self?.notifyViewportChanged()
            self?.updateSummary()
        }
        let window = UIWindow(frame: screen.bounds)
        let setScreenSelector = NSSelectorFromString("setScreen:")
        if window.responds(to: setScreenSelector) {
            window.perform(setScreenSelector, with: screen)
        }
        window.rootViewController = presenter
        window.isHidden = false
        self.externalWindow = window
        self.externalScene = nil
        self.externalScreen = screen
        self.presenter = presenter
        self.attachmentKind = .screenFallback
        isExternalDisplayConnected = true
        updateSummary()
        notifyViewportChanged()
        updateOverlayVisibility()
        start()
        requestFrameRefresh()
    }

    func detach(scene: UIWindowScene? = nil) {
        if let scene, externalScene != nil, externalScene !== scene {
            return
        }
        stop()
        externalWindow?.isHidden = true
        externalWindow = nil
        externalScene = nil
        externalScreen = nil
        presenter = nil
        attachmentKind = .none
        previewTransform = .identity
        cancelInFlightCapture()
        isExternalDisplayConnected = false
        if isFrozen {
            isFrozen = false
        }
        updateSummary()
        notifyViewportChanged()
    }

    // MARK: Content Source & Live Ink

    func setContentSource(_ source: PresentationContentSource) {
        contentSource = source
        previewTransform = .identity
        presenter?.resetScrollBackdropState()
        presenter?.updatePreviewTransform(.identity)
        presenter?.updateLiveMediaOverlays([])
        cancelInFlightCapture()
        scanDisplays()
        source.presentationViewportDidChange()
        updateOverlayVisibility()
        if !isFrozen {
            presenter?.setStandbyVisible(false)
            requestFrameRefresh()
        }
    }

    func clearContentSource(_ source: PresentationContentSource) {
        guard contentSource === source else { return }
        contentSource = nil
        previewTransform = .identity
        presenter?.resetScrollBackdropState()
        presenter?.updatePreviewTransform(.identity)
        presenter?.updateLiveMediaOverlays([])
        cancelInFlightCapture()
        liveOverlay = .empty
        presenter?.updateLiveOverlay(.empty)
        // CRITICAL: Never auto-unfreeze when returning to the Library! Teachers freeze the big
        // screen specifically so they can return to the Library to open answer keys or switch files.
        guard !isFrozen else { return }
        if contentOnly {
            // Never leak the Library grid or private document titles onto the projector in content-only mode.
            presenter?.setStandbyVisible(true)
            if let link = displayLink {
                applyLoopMode(.paused, to: link)
            }
        } else {
            presenter?.setStandbyVisible(false)
            requestFrameRefresh()
        }
    }

    func updateLiveOverlay(_ state: LiveOverlayState) {
        liveOverlay = state
        guard isShowingContentOnly, !isFrozen else { return }
        presenter?.updateLiveOverlay(filteredOverlay(state))
    }

    /// Updates the GPU preview transform on the external display image layer (60 fps pan/zoom
    /// feedback without issuing `WKWebView.takeSnapshot` during interactive gestures).
    func updatePreviewTransform(_ transform: CGAffineTransform) {
        previewTransform = transform
        guard isShowingContentOnly, !isFrozen else { return }
        presenter?.updatePreviewTransform(transform)
    }

    /// Updates both the primary image and any cached scroll-history backdrop tiles on the external
    /// display at 60 fps as the user scrolls or zooms.
    func updateLiveViewport(_ live: ProjectionViewportSnapshot, primaryTransform: CGAffineTransform) {
        previewTransform = primaryTransform
        guard isShowingContentOnly, !isFrozen else { return }
        presenter?.updateLiveViewport(live, primaryTransform: primaryTransform)
    }

    /// Drops cached scroll-history backdrop tiles (e.g. after DOM mutation, ink change, or zoom).
    func invalidateScrollBackdrop() {
        presenter?.clearBackdropTiles()
    }

    /// Viewports currently backed on the external display (primary snapshot + cached scroll tiles).
    var activeScrollTileViewports: [ProjectionViewportSnapshot] {
        presenter?.activeScrollTileViewports ?? []
    }

    /// Pushes hardware-composited live `<canvas>` or localized SVG animation frames directly onto
    /// the external display without touching `WKWebView.takeSnapshot` on the full page.
    func updateLiveMediaOverlays(_ frames: [LiveMediaOverlayFrame]) {
        guard isShowingContentOnly, !isFrozen else {
            if frames.isEmpty {
                presenter?.updateLiveMediaOverlays([])
            }
            return
        }
        presenter?.updateLiveMediaOverlays(frames)
    }

    /// Wakes the projection loop immediately to full 24 fps when scrolling, zooming, flipping pages,
    /// interacting with HTML widgets, or committing ink.
    func markContentActive() {
        lastActivityAt = CFAbsoluteTimeGetCurrent()
        guard presenter != nil, !isFrozen else { return }
        if let link = displayLink {
            if link.isPaused || currentLoopMode != .active {
                applyLoopMode(.active, to: link)
            }
        }
    }

    /// Wakes the projection loop and immediately dispatches a budgeted motion capture when
    /// backpressure allows it, avoiding up to 42 ms of DisplayLink tick wait when scrolling
    /// exposes unseen HTML content.
    func requestMotionCaptureIfReady() {
        markContentActive()
        guard presenter != nil, !isFrozen else { return }
        captureNextFrame(force: false)
    }

    /// Coalesces refresh requests onto the next DisplayLink tick instead of triggering synchronous
    /// `drawHierarchy` bursts on every single drag/ink event.
    func requestFrameRefresh() {
        guard presenter != nil, !isFrozen else { return }
        needsFrameCapture = true
        markContentActive()
    }

    /// Resets in-flight capture tracking (e.g. after WebKit WebContent termination or tab switch)
    /// so stale callbacks are ignored and subsequent refreshes are never blocked.
    func cancelInFlightCapture() {
        captureRequestToken &+= 1
        isCapturingFrame = false
        nextAllowedCaptureAt = 0
    }

    private func filteredOverlay(_ state: LiveOverlayState) -> LiveOverlayState {
        guard !showGeometryToolsOnExternalDisplay else { return state }
        var filtered = state
        filtered.geometryAid = .none
        return filtered
    }

    private func notifyViewportChanged() {
        contentSource?.presentationViewportDidChange()
    }

    private func updateOverlayVisibility() {
        presenter?.updateLiveOverlay((isShowingContentOnly && !isFrozen) ? filteredOverlay(liveOverlay) : .empty)
    }

    private func updateSummary() {
        let nextSummary: String
        if isExternalDisplayConnected, let screen = externalScreen {
            let w = Int(screen.bounds.width * screen.scale)
            let h = Int(screen.bounds.height * screen.scale)
            nextSummary = "已连接外接屏幕（\(w)×\(h)）"
        } else if UIScreen.main.isCaptured {
            nextSummary = "检测到系统镜像模式（如需「仅投内容」，请在支持扩展屏的 AirPlay 或有线连接下使用）"
        } else {
            nextSummary = "未连接独立外接屏 · 请在控制中心选择「屏幕镜像」或接入 HDMI 投屏"
        }
        if connectionSummary != nextSummary {
            connectionSummary = nextSummary
        }
    }

    // MARK: Frame Loop

    private func start() {
        guard displayLink == nil else { return }
        lastActivityAt = CFAbsoluteTimeGetCurrent()
        let proxy = DisplayLinkProxy { [weak self] in
            self?.displayLinkTick()
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
        applyLoopMode(.active, to: link)
        link.add(to: .main, forMode: .common)
        displayLinkProxy = proxy
        displayLink = link
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        currentLoopMode = .paused
    }

    private func applyLoopMode(_ mode: ProjectionRefreshDecision.Mode, to link: CADisplayLink) {
        currentLoopMode = mode
        switch mode {
        case .paused:
            link.isPaused = true
        case .active:
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 12,
                maximum: Self.framesPerSecond,
                preferred: Self.framesPerSecond
            )
            link.isPaused = false
        case .lowPowerPulse:
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 4,
                maximum: Self.idlePulseFramesPerSecond,
                preferred: Self.idlePulseFramesPerSecond
            )
            link.isPaused = false
        }
    }

    private func displayLinkTick() {
        guard let link = displayLink else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let forceNeeded = needsFrameCapture
        let decision = ProjectionRefreshPolicy.decide(
            isFrozen: isFrozen,
            smartPowerSaving: smartPowerSaving,
            isShowingContentOnly: isShowingContentOnly,
            prefersContinuous: contentSource?.prefersContinuousProjectionRefresh ?? false,
            secondsSinceActivity: max(0, now - lastActivityAt)
        )
        if decision.mode != currentLoopMode && !forceNeeded {
            applyLoopMode(decision.mode, to: link)
        }
        if forceNeeded {
            needsFrameCapture = false
            captureNextFrame(force: true)
            return
        }
        switch decision.mode {
        case .paused:
            return
        case .lowPowerPulse:
            let minInterval: TimeInterval = isShowingContentOnly
                ? (1.0 / Double(Self.idlePulseFramesPerSecond + 0.5))
                : 0.5
            guard now - lastCaptureDispatchedAt >= minInterval else { return }
            captureNextFrame(force: false)
        case .active:
            captureNextFrame(force: false)
        }
    }

    private func captureNextFrame(force: Bool = false) {
        guard let presenter, !isFrozen else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let shouldDefer = contentSource?.shouldDeferProjectionCapture ?? false
        let sourceMinInterval = contentSource?.minimumProjectionCaptureInterval ?? 0
        let forcedMinInterval = contentSource?.minimumForcedProjectionCaptureInterval ?? 0
        let canStart = ProjectionCaptureBackpressure.canStartCapture(
            isCapturing: isCapturingFrame,
            inFlightElapsed: max(0, now - captureStartedAt),
            now: now,
            nextAllowedCaptureAt: nextAllowedCaptureAt,
            sourceMinInterval: sourceMinInterval,
            sinceLastDispatch: max(0, now - lastCaptureDispatchedAt),
            shouldDefer: shouldDefer,
            force: force,
            forcedMinInterval: forcedMinInterval
        )
        if !canStart {
            if force {
                // Keep explicit refresh requests queued so the very next tick after pinch ends or
                // the in-flight snapshot completes captures the latest state without IPC pileup.
                needsFrameCapture = true
            }
            return
        }
        if isCapturingFrame {
            // Hard watchdog expired (e.g. WebContent process died without invoking completion).
            isCapturingFrame = false
        }
        lastCaptureDispatchedAt = now

        if contentOnly {
            guard let source = contentSource, source.presentationView.window != nil else {
                // Content-only privacy guard: never fall back to mirroring the Library window.
                presenter.setStandbyVisible(true)
                return
            }
            presenter.setStandbyVisible(false)
            captureRequestToken &+= 1
            let token = captureRequestToken
            let startedAt = now
            isCapturingFrame = true
            captureStartedAt = startedAt
            if !force && source.capturePresentationPatch(completion: { [weak self] patch in
                guard let self else { return }
                guard self.captureRequestToken == token else { return }
                let finishedAt = CFAbsoluteTimeGetCurrent()
                self.isCapturingFrame = false
                let cd = ProjectionCaptureBackpressure.cooldown(forCaptureDuration: max(0, finishedAt - startedAt))
                self.nextAllowedCaptureAt = cd > 0 ? (finishedAt + cd) : 0
                if self.needsFrameCapture && !self.isFrozen {
                    self.markContentActive()
                }
                guard !self.isFrozen, self.isShowingContentOnly else { return }
                if let patch {
                    self.presenter?.updateLiveMediaOverlays([patch])
                }
            }) {
                return
            }
            source.capturePresentationFrame { [weak self] image, size in
                guard let self else { return }
                guard self.captureRequestToken == token else { return }
                let finishedAt = CFAbsoluteTimeGetCurrent()
                self.isCapturingFrame = false
                let cd = ProjectionCaptureBackpressure.cooldown(forCaptureDuration: max(0, finishedAt - startedAt))
                self.nextAllowedCaptureAt = cd > 0 ? (finishedAt + cd) : 0
                if self.needsFrameCapture && !self.isFrozen {
                    self.markContentActive()
                }
                guard !self.isFrozen else { return }
                guard let image, size.width > 0, size.height > 0 else { return }
                guard self.isShowingContentOnly else { return }
                let capturedViewport = self.contentSource?.lastCapturedProjectionViewport
                let liveViewport = self.contentSource?.liveProjectionViewport
                let nextTransform = self.contentSource?.currentProjectionPreviewTransform ?? .identity
                let backdropColor = self.contentSource?.projectionBackdropColor ?? .white
                let maxBackdrop = liveViewport.map {
                    ProjectionScrollBackdropPolicy.maxTileCount(
                        zoomScale: $0.zoomScale,
                        memoryPressure: self.isUnderMemoryPressure
                    )
                } ?? 0
                self.previewTransform = nextTransform
                self.presenter?.show(
                    image: image,
                    sourceSize: size,
                    previewTransform: nextTransform,
                    capturedViewport: capturedViewport,
                    liveViewport: liveViewport,
                    maxBackdropTiles: maxBackdrop,
                    backdropColor: backdropColor
                )
            }
            return
        }

        presenter.setStandbyVisible(false)
        // Explicit full-mirror mode (when contentOnly is off).
        guard let mainWindow = Self.mainWindow(),
              mainWindow.bounds.width > 0, mainWindow.bounds.height > 0 else { return }
        if let source = contentSource, source.presentationView.window === mainWindow {
            captureRequestToken &+= 1
            let token = captureRequestToken
            let startedAt = now
            isCapturingFrame = true
            captureStartedAt = startedAt
            let contentFrame = source.presentationView.convert(source.presentationView.bounds, to: mainWindow)
            source.capturePresentationFrame { [weak self] contentImage, _ in
                guard let self else { return }
                guard self.captureRequestToken == token else { return }
                let finishedAt = CFAbsoluteTimeGetCurrent()
                self.isCapturingFrame = false
                let cd = ProjectionCaptureBackpressure.cooldown(forCaptureDuration: max(0, finishedAt - startedAt))
                self.nextAllowedCaptureAt = cd > 0 ? (finishedAt + cd) : 0
                if self.needsFrameCapture && !self.isFrozen {
                    self.markContentActive()
                }
                guard !self.isFrozen else { return }
                let composite = Self.renderWindow(mainWindow, replacing: contentFrame, with: contentImage)
                self.presenter?.show(image: composite, sourceSize: mainWindow.bounds.size)
            }
        } else {
            let image = Self.renderWindow(mainWindow, replacing: .zero, with: nil)
            presenter.show(image: image, sourceSize: mainWindow.bounds.size)
        }
    }

    private static func renderWindow(_ window: UIWindow, replacing rect: CGRect, with contentImage: UIImage?) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(window.screen.scale, 1.5)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: window.bounds.size, format: format)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            if let contentImage, rect.width > 0, rect.height > 0 {
                contentImage.draw(in: rect)
            }
        }
    }

    private static func mainWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let windows = scenes.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }
}

private final class WeakViewController {
    weak var value: UIViewController?
    init(_ value: UIViewController) { self.value = value }
}

private final class DisplayLinkProxy: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func tick() { handler() }
}

/// Root view controller of the external display window.
final class PresentationViewController: UIViewController {
    var fillMode: PresentationFillMode = .fillScreen {
        didSet { updateContentGeometry() }
    }
    var onBoundsChanged: (() -> Void)?

    private struct ScrollBackdropEntry {
        let viewport: ProjectionViewportSnapshot
        let image: CGImage
        let layer: CALayer
    }

    private let imageClipContainer = UIView()
    private let backdropContainer = CALayer()
    private var backdropEntries: [ScrollBackdropEntry] = []
    private var primaryViewport: ProjectionViewportSnapshot?
    private var lastLiveViewport: ProjectionViewportSnapshot?
    private var allowArchivingCurrentPrimary: Bool = false
    private let imageView = UIImageView()
    private let liveMediaContainer = CALayer()
    private var liveMediaLayers: [String: CALayer] = [:]
    private var lastLiveMediaFrames: [LiveMediaOverlayFrame] = []
    private let overlayContainer = CALayer()
    private let geometryOverlayView = ProjectedGeometryOverlayView()
    private let standbyView = UIView()
    private let pendingFillContainer = CALayer()
    private let pendingContainer = CALayer()
    private var pendingFillLayers: [CAShapeLayer] = []
    private var pendingLayers: [CAShapeLayer] = []
    private let liveFillLayer = CAShapeLayer()
    private let liveFrozenStrokeLayer = CAShapeLayer()
    private let liveStrokeLayer = CAShapeLayer()
    private let eraserCursorLayer = CAShapeLayer()
    private let laserGlowLayer = CAShapeLayer()
    private let laserCoreLayer = CAShapeLayer()

    private var sourceSize: CGSize = .zero
    private var lastBoundsSize: CGSize = .zero
    private var lastTargetFrame: CGRect = .zero
    private var currentPreviewCaptureTransform: CGAffineTransform = .identity
    private var lastOverlay: LiveOverlayState = .empty
    /// Per shape layer: the source path + transform its current (transformed) `path` was produced from, so
    /// unchanged paths (frozen live-stroke prefix, pending strokes) are not re-copied on every pencil event.
    private var transformedPathSources: [ObjectIdentifier: (source: CGPath, transform: CGAffineTransform)] = [:]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        imageClipContainer.backgroundColor = .white
        imageClipContainer.clipsToBounds = true
        imageClipContainer.isHidden = true
        view.addSubview(imageClipContainer)

        backdropContainer.masksToBounds = true
        imageClipContainer.layer.addSublayer(backdropContainer)

        imageView.contentMode = .scaleToFill
        imageView.backgroundColor = .white
        imageView.layer.anchorPoint = .zero
        imageView.layer.position = .zero
        imageClipContainer.addSubview(imageView)

        liveMediaContainer.masksToBounds = true
        view.layer.addSublayer(liveMediaContainer)

        overlayContainer.masksToBounds = true
        view.layer.addSublayer(overlayContainer)

        geometryOverlayView.backgroundColor = .clear
        geometryOverlayView.isOpaque = false
        geometryOverlayView.isHidden = true
        geometryOverlayView.clipsToBounds = true
        view.addSubview(geometryOverlayView)

        setupStandbyView()

        liveFillLayer.fillRule = .nonZero
        liveFillLayer.opacity = 0.18
        liveStrokeLayer.fillRule = .nonZero
        liveFrozenStrokeLayer.fillRule = .nonZero
        eraserCursorLayer.fillColor = UIColor.systemGray.withAlphaComponent(0.18).cgColor
        eraserCursorLayer.strokeColor = UIColor.systemGray.cgColor
        eraserCursorLayer.lineWidth = 1.5

        laserGlowLayer.fillRule = .nonZero
        laserGlowLayer.shadowOffset = .zero
        laserGlowLayer.shadowRadius = 10
        laserGlowLayer.shadowOpacity = 0.9
        laserCoreLayer.fillRule = .nonZero
        laserCoreLayer.fillColor = UIColor.white.cgColor

        overlayContainer.addSublayer(pendingFillContainer)
        overlayContainer.addSublayer(pendingContainer)
        overlayContainer.addSublayer(liveFillLayer)
        overlayContainer.addSublayer(liveFrozenStrokeLayer)
        overlayContainer.addSublayer(liveStrokeLayer)
        overlayContainer.addSublayer(eraserCursorLayer)
        overlayContainer.addSublayer(laserGlowLayer)
        overlayContainer.addSublayer(laserCoreLayer)
    }

    private func setupStandbyView() {
        standbyView.backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1)
        standbyView.isHidden = true
        standbyView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(standbyView)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "doc.richtext"))
        icon.tintColor = UIColor.white.withAlphaComponent(0.65)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 44, weight: .light)

        let title = UILabel()
        title.text = "羽签 · 课堂投屏"
        title.font = .systemFont(ofSize: 28, weight: .semibold)
        title.textColor = UIColor.white.withAlphaComponent(0.92)

        let subtitle = UILabel()
        subtitle.text = "老师正在准备或切换课件，请稍候…"
        subtitle.font = .systemFont(ofSize: 17, weight: .regular)
        subtitle.textColor = UIColor.white.withAlphaComponent(0.60)

        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(subtitle)
        standbyView.addSubview(stack)

        NSLayoutConstraint.activate([
            standbyView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            standbyView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            standbyView.topAnchor.constraint(equalTo: view.topAnchor),
            standbyView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: standbyView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: standbyView.centerYAnchor),
        ])
    }

    func setStandbyVisible(_ visible: Bool) {
        standbyView.isHidden = !visible
        if visible {
            geometryOverlayView.isHidden = true
            view.bringSubviewToFront(standbyView)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.bounds.size != lastBoundsSize {
            lastBoundsSize = view.bounds.size
            onBoundsChanged?()
        }
        updateContentGeometry()
    }

    var activeScrollTileViewports: [ProjectionViewportSnapshot] {
        var result: [ProjectionViewportSnapshot] = []
        if let primary = primaryViewport {
            result.append(primary)
        }
        result.append(contentsOf: backdropEntries.map(\.viewport))
        return result
    }

    func clearBackdropTiles() {
        allowArchivingCurrentPrimary = false
        guard !backdropEntries.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearBackdropTilesInTransaction()
        CATransaction.commit()
    }

    func resetScrollBackdropState() {
        primaryViewport = nil
        lastLiveViewport = nil
        clearBackdropTiles()
    }

    private func clearBackdropTilesInTransaction() {
        for entry in backdropEntries {
            entry.layer.removeFromSuperlayer()
        }
        backdropEntries.removeAll()
    }

    func show(image: UIImage, sourceSize: CGSize, previewTransform: CGAffineTransform = .identity,
              clearLiveMedia: Bool = true,
              capturedViewport: ProjectionViewportSnapshot? = nil,
              liveViewport: ProjectionViewportSnapshot? = nil,
              maxBackdropTiles: Int = 0,
              backdropColor: UIColor = .white) {
        let sizeChanged = abs(self.sourceSize.width - sourceSize.width) > 0.5
            || abs(self.sourceSize.height - sourceSize.height) > 0.5
        let outgoingImage = allowArchivingCurrentPrimary ? imageView.image?.cgImage : nil
        let outgoingViewport = allowArchivingCurrentPrimary ? primaryViewport : nil
        self.sourceSize = sourceSize
        self.currentPreviewCaptureTransform = previewTransform
        self.primaryViewport = capturedViewport
        self.lastLiveViewport = liveViewport ?? capturedViewport
        self.allowArchivingCurrentPrimary = (capturedViewport != nil)
        let target = PresentationLayout.frame(for: sourceSize, in: view.bounds, mode: fillMode)
        let geometryChanged = sizeChanged || lastTargetFrame != target || lastTargetFrame.isEmpty

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if imageClipContainer.backgroundColor != backdropColor {
            imageClipContainer.backgroundColor = backdropColor
        }
        if imageView.backgroundColor != backdropColor {
            imageView.backgroundColor = backdropColor
        }
        updateBackdropCacheInTransaction(
            outgoingImage: outgoingImage,
            outgoingViewport: outgoingViewport,
            nextViewport: capturedViewport,
            liveViewport: self.lastLiveViewport,
            maxBackdropTiles: maxBackdropTiles,
            targetSize: target.size
        )
        imageView.image = image
        imageClipContainer.isHidden = false
        if clearLiveMedia && !lastLiveMediaFrames.isEmpty {
            clearLiveMediaInTransaction()
        }
        if geometryChanged {
            updateContentGeometryInTransaction(target: target)
        } else {
            applyPreviewTransformInTransaction()
        }
        CATransaction.commit()

        if geometryChanged {
            applyOverlay()
        }
    }

    private func updateBackdropCacheInTransaction(outgoingImage: CGImage?,
                                                  outgoingViewport: ProjectionViewportSnapshot?,
                                                  nextViewport: ProjectionViewportSnapshot?,
                                                  liveViewport: ProjectionViewportSnapshot?,
                                                  maxBackdropTiles: Int,
                                                  targetSize: CGSize) {
        guard let nextViewport, let liveViewport, maxBackdropTiles > 0,
              targetSize.width > 0, targetSize.height > 0 else {
            if !backdropEntries.isEmpty {
                clearBackdropTilesInTransaction()
            }
            return
        }
        // Drop cached tiles whenever the new snapshot has a different zoom scale or capture size.
        if !backdropEntries.isEmpty,
           !backdropEntries.allSatisfy({ ProjectionScrollBackdropPolicy.isCompatible($0.viewport, with: liveViewport) }) {
            clearBackdropTilesInTransaction()
        }
        guard let outgoingImage, let outgoingViewport,
              outgoingViewport != nextViewport,
              ProjectionScrollBackdropPolicy.isCompatible(outgoingViewport, with: liveViewport) else {
            return
        }
        let existingPairs: [(viewport: ProjectionViewportSnapshot, payload: ScrollBackdropEntry)] =
            backdropEntries.map { ($0.viewport, $0) }
        let newLayer = CALayer()
        newLayer.anchorPoint = .zero
        newLayer.position = .zero
        newLayer.bounds = CGRect(origin: .zero, size: targetSize)
        newLayer.contentsGravity = .resize
        newLayer.contents = outgoingImage
        newLayer.isHidden = true
        let newEntry = ScrollBackdropEntry(viewport: outgoingViewport, image: outgoingImage, layer: newLayer)
        let updated = ProjectionScrollBackdropPolicy.updatedEntries(
            existingPairs,
            adding: (outgoingViewport, newEntry),
            relativeTo: liveViewport,
            maxCount: maxBackdropTiles
        )
        let keptLayerIDs = Set(updated.map { ObjectIdentifier($0.payload.layer) })
        for old in backdropEntries where !keptLayerIDs.contains(ObjectIdentifier(old.layer)) {
            old.layer.removeFromSuperlayer()
        }
        backdropEntries = updated.map(\.payload)
        for entry in backdropEntries {
            if entry.layer.superlayer !== backdropContainer {
                backdropContainer.addSublayer(entry.layer)
            }
        }
    }

    func updateLiveMediaOverlays(_ frames: [LiveMediaOverlayFrame]) {
        lastLiveMediaFrames = frames
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyLiveMediaInTransaction()
        CATransaction.commit()
    }

    private func clearLiveMediaInTransaction() {
        lastLiveMediaFrames.removeAll()
        for layer in liveMediaLayers.values {
            layer.isHidden = true
            layer.contents = nil
        }
    }

    private func applyLiveMediaInTransaction() {
        guard !lastLiveMediaFrames.isEmpty,
              liveMediaContainer.bounds.width > 0,
              liveMediaContainer.bounds.height > 0 else {
            for layer in liveMediaLayers.values {
                layer.isHidden = true
                layer.contents = nil
            }
            return
        }
        var activeIDs = Set<String>()
        for frame in lastLiveMediaFrames {
            guard frame.sourceSize.width > 0, frame.sourceSize.height > 0,
                  frame.rectInCapture.width > 0.5, frame.rectInCapture.height > 0.5 else { continue }
            activeIDs.insert(frame.id)
            let layer: CALayer
            if let existing = liveMediaLayers[frame.id] {
                layer = existing
            } else {
                let created = CALayer()
                created.contentsGravity = .resize
                created.masksToBounds = true
                liveMediaContainer.addSublayer(created)
                liveMediaLayers[frame.id] = created
                layer = created
            }
            let sx = liveMediaContainer.bounds.width / frame.sourceSize.width
            let sy = liveMediaContainer.bounds.height / frame.sourceSize.height
            layer.frame = CGRect(
                x: frame.rectInCapture.minX * sx,
                y: frame.rectInCapture.minY * sy,
                width: frame.rectInCapture.width * sx,
                height: frame.rectInCapture.height * sy
            )
            layer.cornerRadius = frame.cornerRadius * sx
            layer.contents = frame.image
            layer.isHidden = false
        }
        for (id, layer) in liveMediaLayers where !activeIDs.contains(id) {
            layer.isHidden = true
            layer.contents = nil
        }
    }

    func updatePreviewTransform(_ captureTransform: CGAffineTransform) {
        guard currentPreviewCaptureTransform != captureTransform else { return }
        currentPreviewCaptureTransform = captureTransform
        guard !imageClipContainer.isHidden, lastTargetFrame.width > 0, lastTargetFrame.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyPreviewTransformInTransaction()
        CATransaction.commit()
    }

    func updateLiveViewport(_ live: ProjectionViewportSnapshot, primaryTransform: CGAffineTransform) {
        let changed = (lastLiveViewport != live) || (currentPreviewCaptureTransform != primaryTransform)
        guard changed else { return }
        lastLiveViewport = live
        currentPreviewCaptureTransform = primaryTransform
        guard !imageClipContainer.isHidden, lastTargetFrame.width > 0, lastTargetFrame.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyPreviewTransformInTransaction()
        CATransaction.commit()
    }

    func updateLiveOverlay(_ state: LiveOverlayState) {
        lastOverlay = state
        applyOverlay()
    }

    private func updateContentGeometry() {
        let target = PresentationLayout.frame(for: sourceSize, in: view.bounds, mode: fillMode)
        guard target.width > 0, target.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateContentGeometryInTransaction(target: target)
        CATransaction.commit()
        applyOverlay()
    }

    private func updateContentGeometryInTransaction(target: CGRect) {
        guard target.width > 0, target.height > 0 else { return }
        lastTargetFrame = target
        imageClipContainer.frame = target
        backdropContainer.frame = CGRect(origin: .zero, size: target.size)
        for entry in backdropEntries {
            entry.layer.setAffineTransform(.identity)
            entry.layer.bounds = CGRect(origin: .zero, size: target.size)
            entry.layer.position = .zero
        }
        imageView.layer.setAffineTransform(.identity)
        imageView.layer.bounds = CGRect(origin: .zero, size: target.size)
        imageView.layer.position = .zero
        applyPreviewTransformInTransaction()
        liveMediaContainer.frame = target
        applyLiveMediaInTransaction()
        overlayContainer.frame = target
        geometryOverlayView.frame = target
        pendingFillContainer.frame = overlayContainer.bounds
        pendingContainer.frame = overlayContainer.bounds
        for layer in pendingFillLayers { layer.frame = pendingFillContainer.bounds }
        for layer in pendingLayers { layer.frame = pendingContainer.bounds }
        liveFillLayer.frame = overlayContainer.bounds
        liveFrozenStrokeLayer.frame = overlayContainer.bounds
        liveStrokeLayer.frame = overlayContainer.bounds
        eraserCursorLayer.frame = overlayContainer.bounds
        laserGlowLayer.frame = overlayContainer.bounds
        laserCoreLayer.frame = overlayContainer.bounds
    }

    private func applyPreviewTransformInTransaction() {
        let displayTransform = ProjectionViewportPreview.transformForDisplay(
            captureTransform: currentPreviewCaptureTransform,
            captureSize: sourceSize,
            displaySize: imageClipContainer.bounds.size
        )
        imageView.layer.setAffineTransform(displayTransform)

        guard !backdropEntries.isEmpty else { return }
        guard let live = lastLiveViewport,
              live.captureRect.width > 1, live.captureRect.height > 1 else {
            for entry in backdropEntries {
                entry.layer.isHidden = true
            }
            return
        }
        let liveBox = CGRect(origin: .zero, size: live.captureRect.size)
        let primaryMapped = CGRect(
            x: currentPreviewCaptureTransform.tx,
            y: currentPreviewCaptureTransform.ty,
            width: sourceSize.width * currentPreviewCaptureTransform.a,
            height: sourceSize.height * currentPreviewCaptureTransform.d
        )
        // When the primary snapshot covers the entire live viewport, hide all backdrop layers (zero overdraw).
        if primaryMapped.contains(liveBox.insetBy(dx: 0.5, dy: 0.5)) {
            for entry in backdropEntries {
                entry.layer.isHidden = true
            }
            return
        }
        for entry in backdropEntries {
            guard ProjectionScrollBackdropPolicy.isCompatible(entry.viewport, with: live) else {
                entry.layer.isHidden = true
                continue
            }
            let tileCaptureT = ProjectionViewportPreview.transformInCapturePoints(from: entry.viewport, to: live)
            let tileMapped = CGRect(
                x: tileCaptureT.tx,
                y: tileCaptureT.ty,
                width: entry.viewport.captureRect.width * tileCaptureT.a,
                height: entry.viewport.captureRect.height * tileCaptureT.d
            )
            let visiblePart = tileMapped.intersection(liveBox)
            if visiblePart.isNull || visiblePart.width < 0.5 || visiblePart.height < 0.5
                || primaryMapped.contains(visiblePart) {
                entry.layer.isHidden = true
                continue
            }
            let tileDisplayT = ProjectionViewportPreview.transformForDisplay(
                captureTransform: tileCaptureT,
                captureSize: sourceSize,
                displaySize: imageClipContainer.bounds.size
            )
            entry.layer.setAffineTransform(tileDisplayT)
            entry.layer.isHidden = false
        }
    }

    private func applyOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let refSize = lastOverlay.sourceSize.width > 0 ? lastOverlay.sourceSize : sourceSize
        guard refSize.width > 0, overlayContainer.bounds.width > 0 else {
            liveFillLayer.path = nil
            liveFrozenStrokeLayer.path = nil
            liveStrokeLayer.path = nil
            transformedPathSources.removeAll()
            eraserCursorLayer.path = nil
            laserGlowLayer.path = nil
            laserGlowLayer.shadowPath = nil
            laserCoreLayer.path = nil
            for layer in pendingFillLayers { layer.path = nil }
            for layer in pendingLayers { layer.path = nil }
            geometryOverlayView.update(aid: .none, scale: 1, captureOriginY: 0, sourceSize: .zero)
            CATransaction.commit()
            return
        }
        let scale = overlayContainer.bounds.width / refSize.width
        var transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: 0, ty: -lastOverlay.captureOriginY * scale)

        // Reuse or add shape layers for all pending strokes being committed to WebKit.
        while pendingLayers.count < lastOverlay.pendingStrokes.count {
            let fillLayer = CAShapeLayer()
            fillLayer.fillRule = .nonZero
            fillLayer.opacity = 0.18
            fillLayer.frame = pendingFillContainer.bounds
            pendingFillContainer.addSublayer(fillLayer)
            pendingFillLayers.append(fillLayer)

            let layer = CAShapeLayer()
            layer.fillRule = .nonZero
            layer.frame = pendingContainer.bounds
            pendingContainer.addSublayer(layer)
            pendingLayers.append(layer)
        }
        for i in 0..<pendingLayers.count {
            if i < lastOverlay.pendingStrokes.count {
                let item = lastOverlay.pendingStrokes[i]
                applyShape(layer: pendingFillLayers[i], path: item.fillPath, color: item.fillColor,
                           opacity: 0.18, isHighlighter: false, transform: &transform)
                applyShape(layer: pendingLayers[i], path: item.path, color: item.color,
                           opacity: item.opacity, isHighlighter: item.isHighlighter, transform: &transform)
            } else {
                pendingFillLayers[i].path = nil
                pendingLayers[i].path = nil
            }
        }

        applyShape(layer: liveFillLayer, path: lastOverlay.fillPath, color: lastOverlay.fillColor,
                   opacity: 0.18, isHighlighter: false, transform: &transform)
        // Frozen prefix + tail of the live stroke. Both pieces are opaque-only (translucent strokes are never
        // split), so drawing them as two layers with the same color/opacity matches the iPad live layer.
        applyShape(layer: liveFrozenStrokeLayer,
                   path: lastOverlay.strokePath == nil ? nil : lastOverlay.strokeFrozenPath,
                   color: lastOverlay.strokeColor,
                   opacity: lastOverlay.strokeOpacity, isHighlighter: lastOverlay.isHighlighter,
                   transform: &transform)
        applyShape(layer: liveStrokeLayer, path: lastOverlay.strokePath, color: lastOverlay.strokeColor,
                   opacity: lastOverlay.strokeOpacity, isHighlighter: lastOverlay.isHighlighter,
                   transform: &transform)

        if let cursorPath = lastOverlay.cursorPath {
            eraserCursorLayer.path = cursorPath.copy(using: &transform)
            eraserCursorLayer.isHidden = false
        } else {
            eraserCursorLayer.path = nil
            eraserCursorLayer.isHidden = true
        }

        if let glowPath = lastOverlay.laserGlowPath {
            let scaledGlow = glowPath.copy(using: &transform)
            laserGlowLayer.fillColor = lastOverlay.laserColor
            laserGlowLayer.shadowColor = lastOverlay.laserColor
            laserGlowLayer.opacity = lastOverlay.laserOpacity
            laserGlowLayer.path = scaledGlow
            laserGlowLayer.shadowPath = scaledGlow
            laserCoreLayer.opacity = lastOverlay.laserOpacity
            laserCoreLayer.path = lastOverlay.laserCorePath?.copy(using: &transform)
        } else {
            laserGlowLayer.path = nil
            laserGlowLayer.shadowPath = nil
            laserCoreLayer.path = nil
        }

        geometryOverlayView.update(
            aid: lastOverlay.geometryAid,
            scale: scale,
            captureOriginY: lastOverlay.captureOriginY,
            sourceSize: refSize
        )
        CATransaction.commit()
    }

    private func applyShape(layer: CAShapeLayer, path: CGPath?, color: CGColor?, opacity: Float,
                            isHighlighter: Bool, transform: inout CGAffineTransform) {
        let key = ObjectIdentifier(layer)
        guard let path else {
            layer.path = nil
            transformedPathSources[key] = nil
            return
        }
        layer.fillColor = color
        layer.opacity = opacity
        layer.compositingFilter = isHighlighter ? "multiplyBlendMode" : nil
        // Paths handed to the overlay are immutable snapshots, so identity + transform equality means the
        // already transformed copy on the layer is still exact.
        if let cached = transformedPathSources[key], cached.source === path, cached.transform == transform,
           layer.path != nil {
            return
        }
        layer.path = path.copy(using: &transform)
        transformedPathSources[key] = (source: path, transform: transform)
    }
}

/// Renders a crisp, chrome-free Compass or Smart Protractor on the external classroom display
/// (scaled cleanly from iPad coordinates, hiding all iPad floating control bars & resize knobs).
private final class ProjectedGeometryOverlayView: UIView {
    private var aid: ProjectedGeometryAid = .none
    private var scale: CGFloat = 1
    private var captureOriginY: CGFloat = 0
    private var sourceSize: CGSize = .zero
    private var lastUpdateBoundsSize: CGSize = .zero

    func update(aid: ProjectedGeometryAid, scale: CGFloat, captureOriginY: CGFloat, sourceSize: CGSize) {
        // `applyOverlay` runs on every ink event; only redraw the (expensive) compass/protractor when its
        // projected state or geometry actually changed.
        let unchanged = Self.isSameAid(aid, self.aid)
            && scale == self.scale
            && captureOriginY == self.captureOriginY
            && sourceSize == self.sourceSize
            && bounds.size == lastUpdateBoundsSize
        self.aid = aid
        self.scale = scale
        self.captureOriginY = captureOriginY
        self.sourceSize = sourceSize
        lastUpdateBoundsSize = bounds.size
        switch aid {
        case .none:
            if !isHidden { isHidden = true }
        case .compass, .protractor:
            if isHidden { isHidden = false }
            if !unchanged {
                setNeedsDisplay()
            }
        }
    }

    private static func isSameAid(_ a: ProjectedGeometryAid, _ b: ProjectedGeometryAid) -> Bool {
        switch (a, b) {
        case (.none, .none):
            return true
        case let (.compass(c1, s1, k1), .compass(c2, s2, k2)):
            return c1 == c2 && s1 == s2 && CFEqual(k1, k2)
        case let (.protractor(p1), .protractor(p2)):
            return p1 == p2
        default:
            return false
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: -captureOriginY)
        let virtualBounds = CGRect(x: 0, y: captureOriginY, width: sourceSize.width, height: sourceSize.height)
        switch aid {
        case .none:
            break
        case let .compass(compass, sweep, strokeColor):
            GeometryToolOverlayView.drawCompassBody(
                compass,
                sweep: sweep,
                isResizing: false,
                activeStrokeColor: UIColor(cgColor: strokeColor),
                in: virtualBounds,
                ctx: ctx,
                includeControls: false
            )
        case let .protractor(protractor):
            GeometryToolOverlayView.drawProtractorBody(
                protractor,
                in: virtualBounds,
                ctx: ctx,
                includeControls: false
            )
        }
        ctx.restoreGState()
    }
}

/// Scene delegate declared in `Info.plist` for `UIWindowSceneSessionRoleExternalDisplayNonInteractive`.
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        window = PresentationCenter.shared.attach(windowScene: windowScene, kind: .sceneDelegate)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        PresentationCenter.shared.detach(scene: scene as? UIWindowScene)
        window = nil
    }
}
