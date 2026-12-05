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

// MARK: - Live Portal Diagnostics

/// Which source the live portal mirrors, so a white external screen can be narrowed down on-device:
/// - `off`: the WKWebView (normal operation).
/// - `editor`: the whole editor content view (native UIKit views + the web view).
/// - `testPattern`: a plain native, blinking colour block (no WebKit involved at all).
enum LivePortalDiagnostic: String, CaseIterable, Identifiable {
    case off
    case editor
    case testPattern

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "网页"
        case .editor: return "整个编辑区"
        case .testPattern: return "测试色块"
        }
    }
}

/// iPad-side diagnostic card: left = blinking native colour block (portal source in `testPattern`
/// mode), right = a *same-display* portal preview of the web view. Together with what the external
/// display shows this tells whether portals fail across displays, or only for WebKit content.
final class PortalDiagnosticPanel: UIView {
    let testBlock = UIView()
    private let counterLabel = UILabel()
    private let localPortalHost = UIView()
    private let localEmptyLabel = UILabel()
    private let captionLabel = UILabel()
    private var localPortal: UIView?
    private weak var localSource: UIView?
    private var timer: Timer?
    private var tick = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.12, alpha: 0.9)
        layer.cornerRadius = 10
        clipsToBounds = true
        isUserInteractionEnabled = false

        testBlock.backgroundColor = .systemRed
        counterLabel.font = .monospacedDigitSystemFont(ofSize: 30, weight: .bold)
        counterLabel.textColor = .white
        counterLabel.textAlignment = .center
        counterLabel.text = "0"
        testBlock.addSubview(counterLabel)

        localPortalHost.backgroundColor = UIColor(white: 0.55, alpha: 1)
        localPortalHost.clipsToBounds = true
        localEmptyLabel.text = "传送门为空"
        localEmptyLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        localEmptyLabel.textColor = .white
        localEmptyLabel.textAlignment = .center
        localPortalHost.addSubview(localEmptyLabel)

        captionLabel.text = "左：测试色块（每 0.25 秒变色计数）  右：本机传送门预览网页"
        captionLabel.font = .systemFont(ofSize: 11)
        captionLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        captionLabel.numberOfLines = 2

        addSubview(testBlock)
        addSubview(localPortalHost)
        addSubview(captionLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad: CGFloat = 8
        let captionHeight: CGFloat = 30
        let w = max(1, (bounds.width - pad * 3) / 2)
        let h = max(1, bounds.height - pad * 2 - captionHeight)
        testBlock.frame = CGRect(x: pad, y: pad, width: w, height: h)
        counterLabel.frame = testBlock.bounds
        localPortalHost.frame = CGRect(x: pad * 2 + w, y: pad, width: w, height: h)
        localEmptyLabel.frame = localPortalHost.bounds
        captionLabel.frame = CGRect(x: pad, y: pad + h + 2, width: bounds.width - pad * 2, height: captionHeight)
        layoutLocalPortal()
    }

    func setLocalSource(_ source: UIView?) {
        if source === localSource, localPortal != nil {
            layoutLocalPortal()
            return
        }
        localPortal?.removeFromSuperview()
        localPortal = nil
        localSource = source
        guard let source, let portal = LivePortalBridge.makePortal(source: source) else { return }
        localPortalHost.addSubview(portal)
        localPortal = portal
        layoutLocalPortal()
    }

    private func layoutLocalPortal() {
        guard let portal = localPortal, let source = localSource,
              let p = PresentationPortalLayout.placement(
                  sourceBounds: source.bounds.size,
                  sourceRect: source.bounds,
                  captureSize: source.bounds.size,
                  hostSize: localPortalHost.bounds.size
              ) else { return }
        portal.transform = .identity
        portal.bounds = p.bounds
        portal.center = p.center
        portal.transform = CGAffineTransform(scaleX: p.scale, y: p.scale)
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.advance()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func advance() {
        tick += 1
        counterLabel.text = "\(tick)"
        testBlock.backgroundColor = tick % 2 == 0 ? .systemRed : .systemBlue
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
    }
}
