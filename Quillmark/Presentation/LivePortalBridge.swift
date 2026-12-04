import UIKit

/// Describes which region of a live source view the external display should show through a
/// zero-copy render-server portal ("实时直通投屏").
struct PresentationPortalDescriptor {
    /// The live view to mirror (e.g. the `WKWebView`). Only borrowed for the duration of one update.
    let sourceView: UIView
    /// Region of `sourceView` (in its own coordinates) that maps onto the projected capture rect.
    let sourceRect: CGRect
    /// Size of the projected capture rect (same coordinate space as `LiveOverlayState.sourceSize`).
    let captureSize: CGSize
}

/// Native, chrome-free accessory drawn above the portal (e.g. the floating sticky-note card).
struct PresentationPortalAccessory {
    let image: UIImage
    /// Frame in capture-rect coordinates (origin = top-left of the projected region).
    let frame: CGRect
}

/// Pure geometry for placing a portal of `sourceBounds` so that `sourceRect` fills a host of `hostSize`.
enum PresentationPortalLayout {
    struct Placement: Equatable {
        var bounds: CGRect
        var center: CGPoint
        var scale: CGFloat
    }

    static func placement(sourceBounds: CGSize, sourceRect: CGRect, captureSize: CGSize,
                          hostSize: CGSize) -> Placement? {
        guard sourceBounds.width > 0, sourceBounds.height > 0,
              captureSize.width > 0, captureSize.height > 0,
              hostSize.width > 0, hostSize.height > 0 else { return nil }
        let scale = hostSize.width / captureSize.width
        // With the default (0.5, 0.5) anchor, `center` positions the scaled source so that
        // `sourceRect.origin` lands exactly on the host's top-left corner.
        let center = CGPoint(x: (sourceBounds.width / 2 - sourceRect.minX) * scale,
                             y: (sourceBounds.height / 2 - sourceRect.minY) * scale)
        return Placement(bounds: CGRect(origin: .zero, size: sourceBounds),
                         center: center, scale: scale)
    }
}

/// Bridges UIKit's private `_UIPortalView` via the Objective-C runtime.
///
/// A portal asks the system render server to composite the *live* layer tree of `sourceView` a second
/// time inside the portal's own layer — on the external display in our case. Nothing is rasterized in
/// the app, no snapshot is read back, and HTML animations / 3D canvases / CSS transitions stay in sync
/// at the display refresh rate. This is the same mechanism UIKit uses internally for live previews.
/// Every selector is checked with `responds(to:)` so a future iPadOS that renames the class simply
/// reports "unsupported" and Quillmark falls back to the budgeted snapshot projection.
enum LivePortalBridge {
    private static let className = "_UIPortalView"

    static var isAvailable: Bool {
        guard let cls = NSClassFromString(className) as? UIView.Type else { return false }
        return cls.instancesRespond(to: NSSelectorFromString("setSourceView:"))
    }

    static func makePortal(source: UIView) -> UIView? {
        guard isAvailable, let cls = NSClassFromString(className) as? UIView.Type else { return nil }
        let portal = cls.init(frame: CGRect(origin: .zero, size: source.bounds.size))
        portal.isUserInteractionEnabled = false
        set(portal, "hidesSourceView", false)
        set(portal, "matchesAlpha", false)
        set(portal, "matchesTransform", false)
        set(portal, "matchesPosition", false)
        set(portal, "allowsHitTesting", false)
        set(portal, "forwardsClientHitTestingToSourceView", false)
        guard set(portal, "sourceView", source) else { return nil }
        return portal
    }

    static func setSource(_ source: UIView?, on portal: UIView) {
        set(portal, "sourceView", source)
    }

    @discardableResult
    private static func set(_ object: NSObject, _ key: String, _ value: Any?) -> Bool {
        let setter = NSSelectorFromString("set" + key.prefix(1).uppercased() + key.dropFirst() + ":")
        guard object.responds(to: setter) else { return false }
        object.setValue(value, forKey: key)
        return true
    }
}
