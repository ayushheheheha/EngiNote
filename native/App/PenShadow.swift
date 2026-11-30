import CoreImage
import UIKit

/// The shadow of the Apple Pencil on the page, while it hovers and while it writes: the pen's own shape, lying
/// from the tip back the way the pen leans. Upright it is short; the higher the tip, the further off, softer and
/// paler; rolling a Pencil Pro slides the line of its flat side across it.
final class PenShadow: UIView {
    private static let length: CGFloat = 230, barrel: CGFloat = 15, pad: CGFloat = 22
    private static let box = CGSize(width: length + pad * 2, height: barrel + pad * 2)

    private let near = UIImageView(), far = UIImageView()
    private let flat = CAShapeLayer()
    private var dark: Bool?

    init() {
        super.init(frame: CGRect(origin: .zero, size: PenShadow.box))
        isUserInteractionEnabled = false
        isHidden = true
        layer.zPosition = 10_000   // above whatever the PDF view puts in itself, before or after this
        // the view turns and stretches about the pen's tip
        layer.anchorPoint = CGPoint(x: PenShadow.pad / PenShadow.box.width, y: 0.5)
        for v in [near, far] {
            v.frame = CGRect(origin: .zero, size: PenShadow.box)
            addSubview(v)
        }
        let line = UIBezierPath()
        line.move(to: CGPoint(x: PenShadow.pad + 40, y: PenShadow.box.height / 2))
        line.addLine(to: CGPoint(x: PenShadow.pad + PenShadow.length - 18, y: PenShadow.box.height / 2))
        flat.path = line.cgPath
        flat.lineWidth = 2.4
        flat.lineCap = .round
        layer.addSublayer(flat)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The pen's outline: a point, the cone widening to the barrel, and the barrel's rounded end.
    private static func outline() -> UIBezierPath {
        let x = pad, y = box.height / 2, half = barrel / 2
        let p = UIBezierPath()
        p.move(to: CGPoint(x: x, y: y))
        p.addLine(to: CGPoint(x: x + 22, y: y - half * 0.7))
        p.addLine(to: CGPoint(x: x + 32, y: y - half))
        p.addLine(to: CGPoint(x: x + length - half, y: y - half))
        p.addArc(withCenter: CGPoint(x: x + length - half, y: y), radius: half, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: x + 32, y: y + half))
        p.addLine(to: CGPoint(x: x + 22, y: y + half * 0.7))
        p.close()
        return p
    }

    private static func picture(_ color: UIColor, blur: CGFloat) -> UIImage {
        let sharp = UIGraphicsImageRenderer(size: box).image { ctx in
            let c = ctx.cgContext
            c.addPath(outline().cgPath)
            c.clip()
            let shades = [color.withAlphaComponent(0.36).cgColor, color.withAlphaComponent(0.2).cgColor, color.withAlphaComponent(0.04).cgColor]
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: shades as CFArray, locations: [0, 0.45, 1]) {
                c.drawLinearGradient(g, start: CGPoint(x: pad, y: 0), end: CGPoint(x: pad + length, y: 0), options: [])
            }
        }
        guard let source = CIImage(image: sharp) else { return sharp }
        let soft = source.applyingGaussianBlur(sigma: Double(blur * sharp.scale)).cropped(to: source.extent)
        guard let cg = CIContext().createCGImage(soft, from: source.extent) else { return sharp }
        return UIImage(cgImage: cg, scale: sharp.scale, orientation: .up)
    }

    /// `tip`: where the pen's point is, in the superview. `azimuth`: which way its far end points. `altitude`:
    /// π/2 upright, 0 lying flat. `roll`: the barrel roll. `lift`: 0 touching, 1 as high as it hovers.
    func show(tip: CGPoint, azimuth: CGFloat, altitude: CGFloat, roll: CGFloat, lift: CGFloat, onDark: Bool) {
        if dark != onDark {
            dark = onDark
            let color: UIColor = onDark ? .white : .black
            near.image = PenShadow.picture(color, blur: 1.4)
            far.image = PenShadow.picture(color, blur: 6)
            flat.strokeColor = color.withAlphaComponent(0.18).cgColor
        }
        let high = min(max(lift, 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isHidden = false
        near.alpha = 1 - high
        far.alpha = high
        alpha = 1 - 0.4 * high
        center = CGPoint(x: tip.x + 8 * high, y: tip.y + 13 * high)
        transform = CGAffineTransform(rotationAngle: azimuth).scaledBy(x: 0.4 + 0.6 * cos(altitude), y: 1)
        flat.setAffineTransform(CGAffineTransform(translationX: 0, y: sin(roll) * PenShadow.barrel * 0.3))
        CATransaction.commit()
    }

    func hide() { isHidden = true }
}
