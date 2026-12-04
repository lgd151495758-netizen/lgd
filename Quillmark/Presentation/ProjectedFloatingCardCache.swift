import UIKit

/// Pre-rendered projected floating scratchpad card (soft elevation shadow + rounded white paper + clean
/// sticky-note content + hairline border).
///
/// The card used to be re-drawn on every projection frame with `setShadow(blur: 12)`, i.e. a software
/// Gaussian blur over the card area on the main thread at up to 24 fps. It is now rendered once into a
/// transparent image (keyed by the content image identity — `ScratchpadCanvasView.renderCleanImage`
/// returns the same cached instance until the sticky content/size/paper changes — plus card size and
/// scale), so each frame only composites one image. Source-over compositing is associative, so drawing the
/// pre-composited card over the page yields the same pixels as drawing its parts directly.
final class ProjectedFloatingCardCache {
    /// Transparent margin around the card that holds the shadow (blur 12 + y-offset 4, with headroom).
    static let margin: CGFloat = 24

    private var cachedContent: UIImage?
    private var cachedSize: CGSize = .zero
    private var cachedScale: CGFloat = 0
    private var cachedImage: UIImage?

    /// Draws the card so its paper area lands exactly on `cardRect` in the current UIKit graphics context.
    /// `scale` is the backing scale the card (and its shadow) is rasterized at.
    func draw(content: UIImage, in cardRect: CGRect, scale: CGFloat) {
        guard cardRect.width > 0, cardRect.height > 0 else { return }
        let image = cardImage(content: content, cardSize: cardRect.size, scale: scale)
        image.draw(in: cardRect.insetBy(dx: -Self.margin, dy: -Self.margin))
    }

    func invalidate() {
        cachedContent = nil
        cachedImage = nil
    }

    /// The cached transparent card image; its paper area is inset by `margin` on every side.
    func cardImage(content: UIImage, cardSize: CGSize, scale: CGFloat) -> UIImage {
        if let cachedImage, let cachedContent, cachedContent === content,
           cachedSize == cardSize, cachedScale == scale {
            return cachedImage
        }
        let m = Self.margin
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: cardSize.width + 2 * m,
                                                            height: cardSize.height + 2 * m),
                                               format: format)
        let image = renderer.image { rendererCtx in
            let cardRect = CGRect(x: m, y: m, width: cardSize.width, height: cardSize.height)
            Self.drawCard(content: content, in: cardRect, ctx: rendererCtx.cgContext)
        }
        cachedContent = content
        cachedSize = cardSize
        cachedScale = scale
        cachedImage = image
        return image
    }

    /// The original per-frame card drawing (unchanged look).
    static func drawCard(content: UIImage, in cardRect: CGRect, ctx: CGContext) {
        let rounded = UIBezierPath(roundedRect: cardRect, cornerRadius: 10)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12,
                      color: UIColor.black.withAlphaComponent(0.18).cgColor)
        UIColor.white.setFill()
        rounded.fill()
        ctx.restoreGState()

        ctx.saveGState()
        rounded.addClip()
        content.draw(in: cardRect)
        ctx.restoreGState()

        UIColor(red: 0.78, green: 0.70, blue: 0.52, alpha: 0.75).setStroke()
        rounded.lineWidth = 1.0
        rounded.stroke()
    }
}
