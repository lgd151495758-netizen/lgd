import UIKit
import WebKit

/// Owns the WKWebView of a live document and talks to the injected ink runtime (`qm-runtime.js`).
final class WebInkBridge: NSObject, WKScriptMessageHandler {
    struct Placement: Equatable {
        /// Document position (CSS px) of the stroke's anchor element.
        var origin: CGPoint
        var visible: Bool
    }

    struct AnchorPick: Equatable {
        var anchor: WebAnchor
        /// Document position (CSS px) of the anchor element's top-left corner.
        var origin: CGPoint
    }

    struct LiveCanvasFramePayload {
        let id: String
        /// Canvas bounding box in document CSS px.
        let docRect: CGRect
        /// CSS border-radius in document CSS px.
        let cornerRadius: CGFloat
        /// Base64-encoded JPEG bytes ready for background decoding.
        let base64JPEG: String
    }

    let webView: WKWebView
    private(set) var isReady = false
    private(set) var placements: [UUID: Placement] = [:]
    private(set) var pageBackgroundColor: UIColor = .white
    private var liveCanvasStreamingEnabled = false
    var onReady: (() -> Void)?
    var onPlacementsChanged: (() -> Void)?
    var onToggleTape: ((UUID) -> Void)?
    var onUserActivity: (() -> Void)?
    /// Fired when the live DOM, CSS animations, `<video>`, or page `requestAnimationFrame`
    /// indicates actual visual changes (`continuous == true` during active animations/3D drags;
    /// optional `dirtyDocRect` gives the localized animated SVG/DOM bounding box in CSS px).
    var onPageVisualActivity: ((_ continuous: Bool, _ dirtyDocRect: CGRect?) -> Void)?
    /// Fired at up to 30 fps while an HTML `<canvas>` (2D/WebGL 3D model) renders live frames.
    var onCanvasFrames: (([LiveCanvasFramePayload]) -> Void)?
    var onImageTapGuarded: (() -> Void)?

    /// What the page currently shows, to send only differences.
    private var rendered: [UUID: InkStroke] = [:]
    private var renderedOrder: [UUID] = []
    /// Coalesces rapid `sync()` calls (e.g. 60Hz precise erasing) so at most one WebKit IPC is in flight.
    private var isSyncInFlight = false
    private var syncEpoch: UInt64 = 0
    private var pendingSync: (strokes: [InkStroke], completions: [() -> Void])?

    static let runtimeSource: String = {
        guard let url = Bundle.main.url(forResource: "qm-runtime", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            assertionFailure("qm-runtime.js missing from the app bundle")
            return ""
        }
        return source
    }()

    /// Safe upper bound for pinch-to-zoom on live HTML pages so heavy SVG/Canvas courseware
    /// stays crisp without exploding WebKit tile/GPU memory on 4GB iPads.
    static let maxAllowedZoomScale: CGFloat = 4.0
    /// Stricter zoom ceiling while an external AirPlay/HDMI display is connected: 3.0x cuts
    /// worst-case `@2x` WebKit tile pixel area nearly in half (36x vs 64x) while keeping text huge on TVs.
    static let maxProjectionZoomScale: CGFloat = 3.0

    /// The page always lays out at the iPad's width (requested by the user), whatever it declares.
    static let viewportSource = """
    (function () {
      var meta = document.querySelector('meta[name="viewport"]');
      if (!meta) {
        meta = document.createElement('meta');
        meta.name = 'viewport';
        (document.head || document.documentElement).appendChild(meta);
      }
      meta.setAttribute('content', 'width=device-width, initial-scale=1, maximum-scale=4');
    })();
    """

    init(frame: CGRect = .zero) {
        let configuration = WKWebViewConfiguration()
        configuration.ignoresViewportScaleLimits = true
        configuration.dataDetectorTypes = []
        configuration.allowsInlineMediaPlayback = true
        let controller = WKUserContentController()
        configuration.userContentController = controller
        webView = WKWebView(frame: frame, configuration: configuration)
        webView.overrideUserInterfaceStyle = .light
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.maximumZoomScale = Self.maxAllowedZoomScale
        super.init()
        controller.add(WeakScriptMessageHandler(self), name: "qm")
        controller.addUserScript(WKUserScript(source: Self.viewportSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: Self.runtimeSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    deinit {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "qm")
    }

    /// Call before loading a new page.
    func resetForNavigation() {
        isReady = false
        syncEpoch &+= 1
        isSyncInFlight = false
        let queued = pendingSync?.completions ?? []
        pendingSync = nil
        rendered.removeAll()
        renderedOrder.removeAll()
        placements.removeAll()
        pageBackgroundColor = .white
        for done in queued { done() }
    }

    // MARK: Coordinates

    /// WKWebView point → document CSS px.
    func documentPoint(fromView point: CGPoint) -> CGPoint {
        let scrollView = webView.scrollView
        let zoom = max(scrollView.zoomScale, 0.0001)
        return CGPoint(x: (point.x + scrollView.contentOffset.x) / zoom,
                       y: (point.y + scrollView.contentOffset.y) / zoom)
    }

    /// Document CSS px → WKWebView coordinates.
    var documentToView: CGAffineTransform {
        let scrollView = webView.scrollView
        let zoom = scrollView.zoomScale
        return CGAffineTransform(a: zoom, b: 0, c: 0, d: zoom,
                                 tx: -scrollView.contentOffset.x, ty: -scrollView.contentOffset.y)
    }

    // MARK: Runtime calls

    func pickAnchor(at documentPoint: CGPoint) async -> AnchorPick? {
        guard isReady else { return nil }
        let script = "return window.__qm ? window.__qm.pickAnchor(x, y) : null;"
        guard let value = try? await webView.callAsyncJavaScript(script,
                                                                 arguments: ["x": Double(documentPoint.x), "y": Double(documentPoint.y)],
                                                                 in: nil, contentWorld: .page),
              let dictionary = value as? [String: Any],
              let selector = dictionary["selector"] as? String else {
            return nil
        }
        let anchor = WebAnchor(selector: selector,
                               fingerprint: dictionary["fingerprint"] as? String ?? "",
                               tag: dictionary["tag"] as? String ?? "")
        let x = (dictionary["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (dictionary["y"] as? NSNumber)?.doubleValue ?? 0
        return AnchorPick(anchor: anchor, origin: CGPoint(x: x, y: y))
    }

    /// Makes the page show exactly `strokes` (in this z-order). Calls `completion` once the page
    /// has applied the DOM update. Coalesces overlapping rapid calls so WebKit IPC never queues up.
    func sync(_ strokes: [InkStroke], completion: (() -> Void)? = nil) {
        guard isReady else {
            completion?()
            return
        }
        if isSyncInFlight {
            var completions = pendingSync?.completions ?? []
            if let completion {
                completions.append(completion)
            }
            pendingSync = (strokes, completions)
            return
        }
        dispatchSync(strokes, completions: completion.map { [$0] } ?? [])
    }

    private func dispatchSync(_ strokes: [InkStroke], completions: [() -> Void]) {
        guard isReady else {
            for done in completions { done() }
            return
        }
        var add: [[String: Any]] = []
        var seen = Set<UUID>()
        for stroke in strokes {
            seen.insert(stroke.id)
            if rendered[stroke.id] != stroke {
                add.append(Self.payload(for: stroke))
                rendered[stroke.id] = stroke
            }
        }
        let remove = rendered.keys.filter { !seen.contains($0) }
        for id in remove {
            rendered[id] = nil
            placements[id] = nil
        }
        let order = strokes.map(\.id)
        let orderChanged = order != renderedOrder
        renderedOrder = order
        guard !add.isEmpty || !remove.isEmpty || orderChanged else {
            for done in completions { done() }
            return
        }

        var ops: [String: Any] = ["add": add, "remove": remove.map(\.uuidString)]
        if orderChanged {
            ops["order"] = order.map(\.uuidString)
        }
        isSyncInFlight = true
        let epoch = syncEpoch
        webView.callAsyncJavaScript("return window.__qm ? window.__qm.apply(ops) : -1;", arguments: ["ops": ops],
                                    in: nil, in: .page) { [weak self] _ in
            guard let self else {
                for done in completions { done() }
                return
            }
            guard self.syncEpoch == epoch else {
                for done in completions { done() }
                return
            }
            self.isSyncInFlight = false
            for done in completions { done() }
            if let next = self.pendingSync {
                self.pendingSync = nil
                self.dispatchSync(next.strokes, completions: next.completions)
            }
        }
    }

    static func payload(for stroke: InkStroke) -> [String: Any] {
        let anchor = stroke.anchor ?? .body
        var dict: [String: Any] = [
            "id": stroke.id.uuidString,
            "d": SVGPath.string(from: stroke.outlinePath()),
            "color": stroke.color.cssString,
            "hl": stroke.isHighlighter,
            "tape": stroke.isTape,
            "revealed": stroke.isRevealed,
            "anchor": ["selector": anchor.selector, "fingerprint": anchor.fingerprint, "tag": anchor.tag],
        ]
        if let fillColor = stroke.fillColor, let fillPath = stroke.fillPath() {
            dict["fillD"] = SVGPath.string(from: fillPath)
            dict["fillColor"] = fillColor.cssString
        }
        return dict
    }

    // MARK: Live Canvas Streaming Control

    func setLiveCanvasStreaming(_ enabled: Bool) {
        liveCanvasStreamingEnabled = enabled
        guard isReady else { return }
        let js = enabled
            ? "if (window.__qm) { window.__qm.setLiveCanvasStreaming(true); }"
            : "if (window.__qm) { window.__qm.setLiveCanvasStreaming(false); }"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func ackCanvasFrame() {
        guard isReady, liveCanvasStreamingEnabled else { return }
        webView.evaluateJavaScript("if (window.__qm) { window.__qm.ackCanvasFrame(); }", completionHandler: nil)
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            isReady = true
            syncEpoch &+= 1
            isSyncInFlight = false
            pendingSync = nil
            rendered.removeAll()
            renderedOrder.removeAll()
            placements.removeAll()
            if let rawBg = body["bg"] as? String, let parsed = Self.parseOpaqueCSSColor(rawBg) {
                pageBackgroundColor = parsed
            } else {
                pageBackgroundColor = .white
            }
            if liveCanvasStreamingEnabled {
                setLiveCanvasStreaming(true)
            }
            onReady?()
        case "layout":
            guard let strokes = body["strokes"] as? [String: Any] else { return }
            var updated: [UUID: Placement] = [:]
            for (key, value) in strokes {
                guard let id = UUID(uuidString: key), let numbers = value as? [NSNumber], numbers.count >= 3 else { continue }
                updated[id] = Placement(origin: CGPoint(x: numbers[0].doubleValue, y: numbers[1].doubleValue),
                                        visible: numbers[2].intValue != 0)
            }
            placements = updated
            onPlacementsChanged?()
        case "toggleTape":
            if let raw = body["id"] as? String, let id = UUID(uuidString: raw) {
                onToggleTape?(id)
            }
        case "activity":
            onUserActivity?()
        case "pageDirty":
            let continuous = (body["continuous"] as? Bool) ?? ((body["continuous"] as? NSNumber)?.boolValue ?? false)
            var dirtyRect: CGRect?
            if let r = body["rect"] as? [String: Any],
               let x = (r["x"] as? NSNumber)?.doubleValue,
               let y = (r["y"] as? NSNumber)?.doubleValue,
               let w = (r["w"] as? NSNumber)?.doubleValue,
               let h = (r["h"] as? NSNumber)?.doubleValue,
               w > 1, h > 1 {
                dirtyRect = CGRect(x: x, y: y, width: w, height: h)
            }
            onPageVisualActivity?(continuous, dirtyRect)
        case "canvasFrames":
            guard let rawFrames = body["frames"] as? [[String: Any]], !rawFrames.isEmpty else { return }
            var payloads: [LiveCanvasFramePayload] = []
            payloads.reserveCapacity(rawFrames.count)
            for item in rawFrames {
                guard let id = item["id"] as? String,
                      let data = item["data"] as? String, !data.isEmpty,
                      let x = (item["x"] as? NSNumber)?.doubleValue,
                      let y = (item["y"] as? NSNumber)?.doubleValue,
                      let w = (item["w"] as? NSNumber)?.doubleValue,
                      let h = (item["h"] as? NSNumber)?.doubleValue,
                      w > 1, h > 1 else { continue }
                let radius = (item["r"] as? NSNumber)?.doubleValue ?? 0
                payloads.append(LiveCanvasFramePayload(
                    id: id,
                    docRect: CGRect(x: x, y: y, width: w, height: h),
                    cornerRadius: CGFloat(max(0, radius)),
                    base64JPEG: data
                ))
            }
            if !payloads.isEmpty {
                onCanvasFrames?(payloads)
            }
        case "imageTapGuarded":
            onImageTapGuarded?()
        default:
            break
        }
    }

    /// Parses CSS `rgb(r, g, b)` / `rgba(r, g, b, a)` / `#rrggbb` computed background strings into
    /// an opaque `UIColor` so uncovered scroll edges match dark or tinted HTML pages cleanly.
    static func parseOpaqueCSSColor(_ css: String) -> UIColor? {
        let trimmed = css.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("#") {
            let hex = String(trimmed.dropFirst())
            if hex.count == 6, let val = UInt32(hex, radix: 16) {
                let r = CGFloat((val >> 16) & 0xFF) / 255.0
                let g = CGFloat((val >> 8) & 0xFF) / 255.0
                let b = CGFloat(val & 0xFF) / 255.0
                return UIColor(red: r, green: g, blue: b, alpha: 1.0)
            }
            if hex.count == 3, let val = UInt32(hex, radix: 16) {
                let r = CGFloat(((val >> 8) & 0xF) * 17) / 255.0
                let g = CGFloat(((val >> 4) & 0xF) * 17) / 255.0
                let b = CGFloat((val & 0xF) * 17) / 255.0
                return UIColor(red: r, green: g, blue: b, alpha: 1.0)
            }
            return nil
        }
        guard (trimmed.hasPrefix("rgb(") || trimmed.hasPrefix("rgba(")),
              let open = trimmed.firstIndex(of: "("),
              let close = trimmed.lastIndex(of: ")"),
              open < close else {
            return nil
        }
        let inner = trimmed[trimmed.index(after: open)..<close]
        let parts = inner
            .replacingOccurrences(of: "/", with: " ")
            .split { $0 == "," || $0 == " " }
            .compactMap { Double($0) }
        guard parts.count >= 3 else { return nil }
        if parts.count >= 4, parts[3] < 0.05 {
            return nil
        }
        let r = CGFloat(min(max(parts[0], 0), 255)) / 255.0
        let g = CGFloat(min(max(parts[1], 0), 255)) / 255.0
        let b = CGFloat(min(max(parts[2], 0), 255)) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: 1.0)
    }
}

/// Breaks the retain cycle WKUserContentController → handler → web view.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
