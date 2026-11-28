import UIKit

/// Print borders around the finished picture: instant print, white border, 35mm strip, movie gate.
enum FilmFrame {
    static func apply(_ name: String?, to image: CGImage, number: Int) -> CGImage {
        guard let name = name, name != "none" else { return image }
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let land = W >= H
        var l: CGFloat = 0, t: CGFloat = 0, r: CGFloat = 0, b: CGFloat = 0
        switch name {
        case "white":
            let k = (min(W, H) * 0.05).rounded(); l = k; t = k; r = k; b = k
        case "instant":
            l = (W * 0.065).rounded(); t = (W * 0.075).rounded(); r = l; b = (W * 0.27).rounded()
        case "film":
            if land { l = (W * 0.015).rounded(); r = l; t = (H * 0.15).rounded(); b = t }
            else { t = (H * 0.015).rounded(); b = t; l = (W * 0.15).rounded(); r = l }
        case "gate":
            break
        default:
            return image
        }
        let size = CGSize(width: W + l + r, height: H + t + b)
        let photo = CGRect(x: l, y: t, width: W, height: H)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        fmt.preferredRange = .standard
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            let all = CGRect(origin: .zero, size: size)
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            switch name {
            case "white":
                UIColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1).setFill(); c.fill(all)
            case "instant":
                if let g = CGGradient(colorsSpace: cs, colors: [UIColor(red: 0.965, green: 0.953, blue: 0.918, alpha: 1).cgColor,
                                                               UIColor(red: 0.922, green: 0.906, blue: 0.859, alpha: 1).cgColor] as CFArray,
                                      locations: [0, 1]) {
                    c.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                }
            case "film":
                UIColor(red: 0.04, green: 0.035, blue: 0.03, alpha: 1).setFill(); c.fill(all)
            default:
                break
            }
            UIImage(cgImage: image).draw(in: photo)

            switch name {
            case "instant":
                c.setStrokeColor(UIColor.black.withAlphaComponent(0.22).cgColor)
                c.setLineWidth(max(1, W * 0.004))
                c.stroke(photo)
                if let g = CGGradient(colorsSpace: cs, colors: [UIColor.black.withAlphaComponent(0.18).cgColor,
                                                               UIColor.black.withAlphaComponent(0).cgColor] as CFArray,
                                      locations: [0, 1]) {
                    c.saveGState()
                    c.clip(to: CGRect(x: photo.minX, y: photo.minY, width: W, height: H * 0.08))
                    c.drawLinearGradient(g, start: CGPoint(x: 0, y: photo.minY), end: CGPoint(x: 0, y: photo.minY + H * 0.08), options: [])
                    c.restoreGState()
                }
            case "film":
                let strip = land ? t : l
                let length = land ? size.width : size.height
                let pitch = (land ? W : H) / 8
                let hw = pitch * 0.44, hh = strip * 0.46, off = strip * 0.12
                UIColor(red: 0.914, green: 0.898, blue: 0.855, alpha: 1).setFill()
                for side in 0..<2 {
                    var x = pitch * 0.28
                    while x < length - hw * 0.5 {
                        let rect = land
                            ? CGRect(x: x, y: side == 1 ? size.height - off - hh : off, width: hw, height: hh)
                            : CGRect(x: side == 1 ? size.width - off - hh : off, y: x, width: hh, height: hw)
                        UIBezierPath(roundedRect: rect, cornerRadius: hh * 0.22).fill()
                        x += pitch
                    }
                }
                let fs = strip * 0.24
                let font = UIFont.systemFont(ofSize: fs, weight: .semibold)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(red: 0.94, green: 0.635, blue: 0.227, alpha: 1)]
                c.saveGState()
                if land { c.translateBy(x: 0, y: size.height - strip * 0.79) }
                else { c.translateBy(x: strip * 0.79, y: size.height); c.rotate(by: -.pi / 2) }
                let texts: [(String, CGFloat, Int)] = [("GRAIN CLUB 400", 0.06, 0), ("\u{25B8} \(number)", 0.5, 1), ("\(number)A", 0.94, 2)]
                for (s, at, align) in texts {
                    let str = NSAttributedString(string: s, attributes: attrs)
                    let w = str.size().width
                    let x = length * at - (align == 0 ? 0 : align == 1 ? w / 2 : w)
                    str.draw(at: CGPoint(x: x, y: -fs * 0.6))
                }
                c.restoreGState()
            case "gate":
                let s = min(size.width, size.height), i = s * 0.03
                for k in 0..<3 {
                    let e = i * (1.5 - CGFloat(k) * 0.25)
                    let path = UIBezierPath(rect: all)
                    path.append(UIBezierPath(roundedRect: CGRect(x: e, y: e * 0.9, width: size.width - e * 2, height: size.height - e * 1.8),
                                             cornerRadius: s * 0.07))
                    path.usesEvenOddFillRule = true
                    UIColor(red: 0.02, green: 0.016, blue: 0.016, alpha: k == 2 ? 1 : 0.35).setFill()
                    path.fill()
                }
            default:
                break
            }
        }
        return out.cgImage ?? image
    }
}
