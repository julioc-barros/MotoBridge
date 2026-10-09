import UIKit

/// Entrada 40 — modo "painel independente do app".
///
/// Com a chave ligada (padrão), o painel da moto NÃO espelha mais a tela do iPhone (ReplayKit):
/// o app desenha os quadros sozinho, em CPU (Core Graphics puro, sem GPU/Metal — o mesmo caminho
/// do mapa em segundo plano, que já provou funcionar com o celular bloqueado) e os entrega ao
/// `MirrorVideoPipeline`. Resultado: o painel mostra a página inicial (este arquivo) ou o mapa
/// (`MapFrameSource`) mesmo que você esteja em outro app, em outra aba ou com a tela bloqueada.
enum PanelMode {
    private static let key = "motobridge.panel.independent"

    /// true (padrão) = quadros desenhados pelo app; false = espelha a tela do app (ReplayKit),
    /// comportamento das entradas anteriores.
    static var independent: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// Dados da página inicial da moto (montados pelo `MapFrameSource` a cada quadro).
struct HomeFrameData {
    var speedKmh: Int?
    var maxSpeedKmh: Int
    var headingDegrees: Double?
    var altitudeMeters: Double?
    var batteryPercent: Int?
    var charging: Bool
    var tripKm: Double
    var odometerKm: Double
    var rangeKm: Double?
    var kmPerLiter: Double?
    var statusText: String
    var statusColor: UIColor
}

/// Mesma página inicial do `HomePanelView` (SwiftUI, usada na prévia do celular), redesenhada
/// em Core Graphics na tela 1024×480 do painel. O fundo (ilustração) é desenhado uma vez e
/// guardado; por quadro só entram os cartões e textos.
enum HomeFrameRenderer {
    private static var cachedBackground: (size: CGSize, image: UIImage)?

    // Paleta (mesma do Theme)
    private static let accent = UIColor(red: 0.30, green: 0.85, blue: 1.0, alpha: 1)
    private static let sunset = UIColor(red: 1.0, green: 0.45, blue: 0.30, alpha: 1)
    private static let good = UIColor(red: 0.25, green: 0.88, blue: 0.55, alpha: 1)
    private static let warn = UIColor(red: 1.0, green: 0.70, blue: 0.20, alpha: 1)
    private static let bad = UIColor(red: 1.0, green: 0.38, blue: 0.38, alpha: 1)
    private static let cardFill = UIColor.black.withAlphaComponent(0.66)

    static func compose(size: CGSize, data: HomeFrameData) -> UIImage {
        let background = backgroundImage(size: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            background.draw(in: CGRect(origin: .zero, size: size))
            // Layout em coordenadas do canvas 1024×480 (escala se o painel negociar outro tamanho).
            cg.saveGState()
            cg.scaleBy(x: size.width / 1024, y: size.height / 480)
            drawOverlay(cg, data: data)
            cg.restoreGState()
        }
    }

    // MARK: - Fundo (ilustração)

    private static func backgroundImage(size: CGSize) -> UIImage {
        if let cached = cachedBackground, cached.size == size { return cached.image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            drawArt(ctx.cgContext, size: size)
        }
        cachedBackground = (size, image)
        return image
    }

    private static func gradient(_ stops: [(CGFloat, UIColor)]) -> CGGradient {
        let colors = stops.map { $0.1.cgColor } as CFArray
        var locations = stops.map { $0.0 }
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: &locations)!
    }

    private static func drawArt(_ cg: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let hz = h * 0.60
        // Céu
        cg.saveGState()
        cg.clip(to: CGRect(x: 0, y: 0, width: w, height: hz))
        cg.drawLinearGradient(gradient([
            (0, UIColor(red: 0.02, green: 0.04, blue: 0.12, alpha: 1)),
            (0.45, UIColor(red: 0.12, green: 0.09, blue: 0.33, alpha: 1)),
            (0.75, UIColor(red: 0.47, green: 0.16, blue: 0.43, alpha: 1)),
            (1, UIColor(red: 1.0, green: 0.47, blue: 0.27, alpha: 1)),
        ]), start: .zero, end: CGPoint(x: 0, y: hz), options: [])
        // Estrelas
        let stars: [(CGFloat, CGFloat, CGFloat)] = [
            (0.04, 0.05, 1.4), (0.11, 0.18, 1.0), (0.19, 0.08, 1.8), (0.27, 0.22, 1.0), (0.33, 0.04, 1.2),
            (0.41, 0.15, 1.6), (0.48, 0.07, 1.0), (0.55, 0.20, 1.2), (0.62, 0.06, 1.8), (0.69, 0.16, 1.0),
            (0.76, 0.09, 1.4), (0.83, 0.21, 1.0), (0.90, 0.05, 1.6), (0.96, 0.17, 1.2), (0.08, 0.30, 1.0),
            (0.58, 0.31, 1.0), (0.93, 0.29, 1.4), (0.23, 0.33, 1.0),
        ]
        UIColor.white.withAlphaComponent(0.75).setFill()
        for s in stars {
            cg.fillEllipse(in: CGRect(x: s.0 * w - s.2, y: s.1 * h - s.2, width: s.2 * 2, height: s.2 * 2))
        }
        // Sol com brilho (gradiente radial no lugar do blur)
        let sunR = h * 0.19
        let sunC = CGPoint(x: w * 0.74, y: hz - h * 0.02)
        cg.drawRadialGradient(gradient([
            (0, UIColor(red: 1, green: 0.45, blue: 0.3, alpha: 0.55)),
            (1, UIColor(red: 1, green: 0.45, blue: 0.3, alpha: 0)),
        ]), startCenter: sunC, startRadius: sunR * 0.8, endCenter: sunC, endRadius: sunR * 1.7, options: [])
        cg.saveGState()
        cg.addEllipse(in: CGRect(x: sunC.x - sunR, y: sunC.y - sunR, width: sunR * 2, height: sunR * 2))
        cg.clip()
        cg.drawLinearGradient(gradient([
            (0, UIColor(red: 1, green: 0.82, blue: 0.31, alpha: 1)),
            (1, UIColor(red: 1, green: 0.40, blue: 0.55, alpha: 1)),
        ]), start: CGPoint(x: 0, y: sunC.y - sunR), end: CGPoint(x: 0, y: sunC.y + sunR), options: [])
        cg.restoreGState()
        // Montanhas
        func mountain(_ pts: [(CGFloat, CGFloat)], _ color: UIColor) {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: pts[0].0 * w, y: pts[0].1 * h))
            for q in pts.dropFirst() { p.addLine(to: CGPoint(x: q.0 * w, y: q.1 * h)) }
            p.addLine(to: CGPoint(x: w, y: hz))
            p.addLine(to: CGPoint(x: 0, y: hz))
            p.closeSubpath()
            cg.addPath(p)
            cg.setFillColor(color.cgColor)
            cg.fillPath()
        }
        mountain([(0, 0.50), (0.10, 0.40), (0.20, 0.47), (0.32, 0.33), (0.44, 0.46), (0.52, 0.42), (0.62, 0.50), (1, 0.50)],
                 UIColor(red: 0.18, green: 0.11, blue: 0.38, alpha: 1))
        mountain([(0, 0.56), (0.14, 0.47), (0.28, 0.55), (0.40, 0.49), (0.58, 0.57), (0.78, 0.46), (0.92, 0.54), (1, 0.50)],
                 UIColor(red: 0.09, green: 0.055, blue: 0.23, alpha: 1))
        cg.restoreGState()
        // Chão + grade em perspectiva
        UIColor(red: 0.03, green: 0.04, blue: 0.10, alpha: 1).setFill()
        cg.fill(CGRect(x: 0, y: hz, width: w, height: h - hz))
        UIColor(red: 1, green: 0.55, blue: 0.43, alpha: 1).setFill()
        cg.fill(CGRect(x: 0, y: hz - 1.5, width: w, height: 3))
        cg.setStrokeColor(accent.withAlphaComponent(0.42).cgColor)
        cg.setLineWidth(1)
        for k in -14...14 {
            cg.move(to: CGPoint(x: w * 0.5 + CGFloat(k) * w * 0.012, y: hz))
            cg.addLine(to: CGPoint(x: w * 0.5 + CGFloat(k) * w * 0.16, y: h))
        }
        cg.strokePath()
        var y = hz, step = h * 0.012
        var n = 0
        while y < h {
            n += 1; step *= 1.28; y += step
            cg.setStrokeColor(accent.withAlphaComponent(max(0.16, 0.6 - CGFloat(n) * 0.032)).cgColor)
            cg.move(to: CGPoint(x: 0, y: y))
            cg.addLine(to: CGPoint(x: w, y: y))
            cg.strokePath()
        }
        drawMoto(cg, w: w, h: h, hz: hz)
    }

    private static func drawMoto(_ cg: CGContext, w: CGFloat, h: CGFloat, hz: CGFloat) {
        let mw = min(w * 0.52, h * 0.78)
        let ox = w * 0.10 + (w * 0.52 - mw) / 2
        let oy = hz + h * 0.04 - 0.62 * mw * 0.98
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * mw, y: oy + y * mw) }
        func roleColor(_ role: Int) -> UIColor {
            switch role {
            case 1: return accent
            case 2: return UIColor(red: 0.47, green: 0.63, blue: 0.78, alpha: 1)
            default: return UIColor(red: 0.92, green: 0.96, blue: 1, alpha: 1)
            }
        }
        // sombra
        UIColor.black.withAlphaComponent(0.5).setFill()
        cg.fillEllipse(in: CGRect(x: ox, y: hz + h * 0.035, width: mw, height: h * 0.065))

        func strokePath(_ s: MotoStroke) -> CGPath {
            let p = CGMutablePath()
            for c in s.cmds {
                switch c {
                case .m(let x, let y): p.move(to: pt(x, y))
                case .l(let x, let y): p.addLine(to: pt(x, y))
                case .q(let cx, let cy, let x, let y): p.addQuadCurve(to: pt(x, y), control: pt(cx, cy))
                case .z: p.closeSubpath()
                }
            }
            return p
        }
        func circlePath(_ c: MotoCircle) -> CGPath {
            let center = pt(c.cx, c.cy)
            let r = c.r * mw
            return CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2), transform: nil)
        }

        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        // brilho (duas passagens largas e translúcidas no lugar do blur)
        for (mult, alpha) in [(CGFloat(3.4), CGFloat(0.12)), (CGFloat(1.9), CGFloat(0.28))] {
            cg.setStrokeColor(accent.withAlphaComponent(alpha).cgColor)
            for s in MotoArtData.strokes {
                cg.addPath(strokePath(s)); cg.setLineWidth(s.width * mw * mult); cg.strokePath()
            }
            for c in MotoArtData.circles {
                cg.addPath(circlePath(c)); cg.setLineWidth(c.width * mw * mult); cg.strokePath()
            }
        }
        // raios
        cg.setStrokeColor(roleColor(2).cgColor)
        cg.setLineWidth(max(1, 0.003 * mw))
        for hub in MotoArtData.hubs {
            let c = pt(hub.x, hub.y)
            for k in 0..<8 {
                let a = CGFloat(k) * .pi / 4
                cg.move(to: CGPoint(x: c.x + cos(a) * 0.03 * mw, y: c.y + sin(a) * 0.03 * mw))
                cg.addLine(to: CGPoint(x: c.x + cos(a) * 0.105 * mw, y: c.y + sin(a) * 0.105 * mw))
            }
        }
        cg.strokePath()
        // traços
        for s in MotoArtData.strokes {
            cg.setStrokeColor(roleColor(s.role).cgColor)
            cg.addPath(strokePath(s)); cg.setLineWidth(max(1, s.width * mw)); cg.strokePath()
        }
        for c in MotoArtData.circles {
            cg.setStrokeColor(roleColor(c.role).cgColor)
            cg.addPath(circlePath(c)); cg.setLineWidth(max(1, c.width * mw)); cg.strokePath()
        }
    }

    // MARK: - Cartões e textos (canvas 1024×480)

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        if let descriptor = base.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return base
    }

    private static func roundedCard(_ cg: CGContext, _ rect: CGRect, radius: CGFloat = 20, stroke: UIColor? = nil) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        cardFill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    /// Desenha uma linha de texto (possivelmente com 2 estilos) centralizada/alinhada em `rect`,
    /// reduzindo a fonte se não couber na largura.
    private static func drawLine(_ parts: [(String, CGFloat, UIFont.Weight, UIColor)], in rect: CGRect,
                                 align: NSTextAlignment = .center) {
        var scale: CGFloat = 1
        var attributed = NSAttributedString()
        for _ in 0..<8 {
            let result = NSMutableAttributedString()
            for part in parts {
                result.append(NSAttributedString(string: part.0, attributes: [
                    .font: font(part.1 * scale, part.2), .foregroundColor: part.3,
                ]))
            }
            attributed = result
            if result.size().width <= rect.width || scale < 0.45 { break }
            scale *= 0.88
        }
        let size = attributed.size()
        var x = rect.minX
        switch align {
        case .center: x = rect.minX + (rect.width - size.width) / 2
        case .right: x = rect.maxX - size.width
        default: break
        }
        attributed.draw(at: CGPoint(x: x, y: rect.minY + (rect.height - size.height) / 2))
    }

    private static func drawOverlay(_ cg: CGContext, data: HomeFrameData) {
        // Cabeçalho: logo + nome + estado da conexão
        roundedCard(cg, CGRect(x: 24, y: 20, width: 470, height: 86), radius: 22)
        drawLogo(cg, rect: CGRect(x: 40, y: 31, width: 64, height: 64))
        drawLine([("MotoBridge", 34, .heavy, .white)], in: CGRect(x: 118, y: 28, width: 360, height: 40), align: .left)
        data.statusColor.setFill()
        cg.fillEllipse(in: CGRect(x: 119, y: 77, width: 12, height: 12))
        drawLine([(data.statusText, 20, .semibold, .white)], in: CGRect(x: 138, y: 70, width: 344, height: 26), align: .left)

        // Velocidade
        roundedCard(cg, CGRect(x: 596, y: 20, width: 404, height: 150), radius: 22, stroke: accent.withAlphaComponent(0.35))
        drawLine([(data.speedKmh.map(String.init) ?? "—", 112, .heavy, .white)],
                 in: CGRect(x: 612, y: 28, width: 220, height: 134), align: .left)
        drawLine([("km/h", 28, .bold, accent)], in: CGRect(x: 840, y: 52, width: 150, height: 34), align: .left)
        drawLine([("máx \(data.maxSpeedKmh)", 18, .medium, UIColor.white.withAlphaComponent(0.6))],
                 in: CGRect(x: 840, y: 92, width: 150, height: 26), align: .left)

        // Bússola / altitude / bateria
        let tileW: CGFloat = (404 - 24) / 3
        let rowY: CGFloat = 182, rowH: CGFloat = 130
        let compassRect = CGRect(x: 596, y: rowY, width: tileW, height: rowH)
        roundedCard(cg, compassRect)
        drawCompass(cg, rect: compassRect, heading: data.headingDegrees)
        tile(cg, CGRect(x: 596 + tileW + 12, y: rowY, width: tileW, height: rowH), "ALTITUDE",
             data.altitudeMeters.map { number($0.rounded(), 0) } ?? "—", data.altitudeMeters == nil ? "" : "m", .white)
        var batteryColor = UIColor.white
        if let pct = data.batteryPercent {
            batteryColor = data.charging ? good : (pct <= 20 ? bad : (pct <= 40 ? warn : .white))
        }
        tile(cg, CGRect(x: 596 + 2 * (tileW + 12), y: rowY, width: tileW, height: rowH),
             data.charging ? "BATERIA ⚡" : "BATERIA IPHONE",
             data.batteryPercent.map(String.init) ?? "—", data.batteryPercent == nil ? "" : "%", batteryColor)

        // Faixa inferior
        let bw: CGFloat = (976 - 36) / 4
        let by: CGFloat = 340, bh: CGFloat = 118
        tile(cg, CGRect(x: 24, y: by, width: bw, height: bh), "VIAGEM", number(data.tripKm, 1), "km", accent)
        tile(cg, CGRect(x: 24 + bw + 12, y: by, width: bw, height: bh), "HODÔMETRO", number(data.odometerKm.rounded(), 0), "km", .white)
        let rangeColor: UIColor = data.rangeKm.map { $0 < 40 ? bad : ($0 < 80 ? warn : good) } ?? .white
        tile(cg, CGRect(x: 24 + 2 * (bw + 12), y: by, width: bw, height: bh), "AUTONOMIA",
             data.rangeKm.map { number($0.rounded(), 0) } ?? "—", data.rangeKm == nil ? "" : "km", rangeColor)
        tile(cg, CGRect(x: 24 + 3 * (bw + 12), y: by, width: bw, height: bh), "CONSUMO",
             data.kmPerLiter.map { number($0, 1) } ?? "—", data.kmPerLiter == nil ? "" : "km/l", .white)
    }

    private static func tile(_ cg: CGContext, _ rect: CGRect, _ label: String, _ value: String, _ unit: String, _ color: UIColor) {
        roundedCard(cg, rect)
        let inner = rect.insetBy(dx: 8, dy: 0)
        drawLine([(label, 15, .bold, UIColor.white.withAlphaComponent(0.6))],
                 in: CGRect(x: inner.minX, y: rect.midY - 44, width: inner.width, height: 22))
        var parts: [(String, CGFloat, UIFont.Weight, UIColor)] = [(value, 44, .heavy, color)]
        if !unit.isEmpty { parts.append((" " + unit, 20, .semibold, UIColor.white.withAlphaComponent(0.6))) }
        drawLine(parts, in: CGRect(x: inner.minX, y: rect.midY - 18, width: inner.width, height: 56))
    }

    private static func drawCompass(_ cg: CGContext, rect: CGRect, heading: Double?) {
        let c = CGPoint(x: rect.midX, y: rect.minY + 50)
        let r: CGFloat = 36
        cg.saveGState()
        cg.translateBy(x: c.x, y: c.y)
        cg.rotate(by: CGFloat(-(heading ?? 0)) * .pi / 180)
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.25).cgColor)
        cg.setLineWidth(3)
        cg.strokeEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.35).cgColor)
        cg.setLineWidth(2)
        for (dx, dy) in [(CGFloat(0), CGFloat(1)), (1, 0), (-1, 0)] {
            cg.move(to: CGPoint(x: dx * (r - 10), y: dy * (r - 10)))
            cg.addLine(to: CGPoint(x: dx * r, y: dy * r))
        }
        cg.strokePath()
        drawLine([("N", 16, .heavy, sunset)], in: CGRect(x: -12, y: -r + 4, width: 24, height: 20))
        cg.restoreGState()
        // ponteiro fixo (direção da moto)
        accent.setFill()
        let tri = UIBezierPath()
        tri.move(to: CGPoint(x: c.x, y: c.y - 12))
        tri.addLine(to: CGPoint(x: c.x + 9, y: c.y + 9))
        tri.addLine(to: CGPoint(x: c.x - 9, y: c.y + 9))
        tri.close()
        tri.fill()
        let label = heading.map { "\(cardinal($0)) \(Int($0.rounded()))°" } ?? "—"
        drawLine([(label, 22, .heavy, .white)], in: CGRect(x: rect.minX + 4, y: rect.minY + 96, width: rect.width - 8, height: 28))
    }

    /// Mesma logo do `MotoBridgeLogo` (arco + tabuleiro + seta), em Core Graphics.
    private static func drawLogo(_ cg: CGContext, rect: CGRect) {
        let s = rect.width
        let path = UIBezierPath(roundedRect: rect, cornerRadius: s * 0.22)
        cg.saveGState()
        path.addClip()
        cg.drawLinearGradient(gradient([
            (0, UIColor(red: 0.05, green: 0.35, blue: 0.9, alpha: 1)),
            (1, UIColor(red: 0.0, green: 0.15, blue: 0.45, alpha: 1)),
        ]), start: rect.origin, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        cg.restoreGState()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        UIColor.white.setStroke()
        let arch = UIBezierPath()
        arch.move(to: p(0.12, 0.72))
        arch.addQuadCurve(to: p(0.88, 0.72), controlPoint: p(0.5, 0.28))
        arch.move(to: p(0.08, 0.78))
        arch.addLine(to: p(0.92, 0.78))
        arch.lineWidth = s * 0.06
        arch.lineCapStyle = .round
        arch.stroke()
        accent.setFill()
        let arrow = UIBezierPath()
        arrow.move(to: p(0.5, 0.18))
        arrow.addLine(to: p(0.62, 0.5))
        arrow.addLine(to: p(0.5, 0.42))
        arrow.addLine(to: p(0.38, 0.5))
        arrow.close()
        arrow.fill()
    }

    // MARK: - Formatação

    private static func number(_ value: Double, _ decimals: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "pt_BR")
        f.numberStyle = .decimal
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        return f.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)
    }

    private static func cardinal(_ degrees: Double) -> String {
        let names = ["N", "NE", "L", "SE", "S", "SO", "O", "NO"]
        let d = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return names[Int((d + 22.5) / 45) % 8]
    }
}
