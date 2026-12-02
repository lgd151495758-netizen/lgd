import UIKit

/// Pre-rendered translucent protractor dial disc together with its soft drop shadow.
///
/// The disc is rotation-invariant (it only depends on the radius), so the expensive CPU Gaussian
/// shadow blur runs once per (radius, scale) instead of on every pencil event while the protractor
/// is dragged or its rays are aimed. Compositing `shadow + fill` as one image over the destination is
/// equivalent to Core Graphics drawing the shadow and then the fill (source-over is associative).
final class GeometryDialShadowCache {
    /// Room around the disc for the shadow (blur 10 + 2pt y-offset).
    static let padding: CGFloat = 16
    /// Above this backing-store side length the disc is drawn live instead of cached.
    private static let maxPixelSide: CGFloat = 4096

    private var cachedRadius: CGFloat = -1
    private var cachedScale: CGFloat = -1
    private var cachedImage: UIImage?

    init() {}

    /// Square image (side = `image.size.width` points) with the disc of `radius` exactly centered,
    /// rasterized at `scale`. Returns `nil` for invalid inputs or very large radii (caller draws live).
    func image(radius: CGFloat, scale: CGFloat) -> UIImage? {
        guard radius.isFinite, radius > 0, scale.isFinite, scale > 0 else { return nil }
        if let cached = cachedImage, cachedRadius == radius, cachedScale == scale {
            return cached
        }
        // Integral pixel side so the image is never resampled by a fractional size mismatch.
        let pixelSide = ((radius + Self.padding) * 2 * scale).rounded(.up)
        guard pixelSide <= Self.maxPixelSide else { return nil }
        let side = pixelSide / scale
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let rendered = renderer.image { rendererContext in
            let mid = side / 2
            Self.drawDialDisc(in: rendererContext.cgContext,
                              rect: CGRect(x: mid - radius, y: mid - radius, width: radius * 2, height: radius * 2))
        }
        cachedRadius = radius
        cachedScale = scale
        cachedImage = rendered
        return rendered
    }

    /// Live drawing of the frosted dial disc with its drop shadow (original protractor step 1).
    static func drawDialDisc(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10,
                      color: UIColor.black.withAlphaComponent(0.14).cgColor)
        ctx.setFillColor(UIColor(white: 0.98, alpha: 0.78).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.restoreGState()
    }
}
