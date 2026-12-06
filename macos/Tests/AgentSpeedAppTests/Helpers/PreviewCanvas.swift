import AppKit

/// A bitmap for composing offscreen orb preview frames in points (y down, @2x).
@MainActor
final class PreviewCanvas {
    let size: CGSize
    let scale: CGFloat
    let context: CGContext

    init?(size: CGSize, scale: CGFloat = 2, background: NSColor) {
        self.size = size
        self.scale = scale
        guard let context = CGContext(
            data: nil,
            width: Int((size.width * scale).rounded()),
            height: Int((size.height * scale).rounded()),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        self.context = context
        context.translateBy(x: 0, y: size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(background.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
    }

    /// Draws `image` (pixels at `scale`) with its top-left corner at `origin`.
    func draw(_ image: CGImage, at origin: CGPoint, size: CGSize? = nil) {
        let size = size ?? CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y + size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }

    var image: CGImage? { context.makeImage() }
}
