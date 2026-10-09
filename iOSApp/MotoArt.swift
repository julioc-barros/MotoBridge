import SwiftUI

/// Entrada 39 — ilustração "moto neon ao pôr do sol" (estilo synthwave) desenhada em
/// `Canvas`, sem imagens. Os traços da moto foram gerados de uma especificação numérica
/// (coordenadas normalizadas: largura 1,0 × altura 0,62) e pré-visualizados antes de entrar
/// aqui. Estática de propósito (sem animação): a tela é capturada pelo ReplayKit e um frame
/// parado comprime melhor em H.264.
struct MotoStroke {
    enum Cmd { case m(CGFloat, CGFloat), l(CGFloat, CGFloat), q(CGFloat, CGFloat, CGFloat, CGFloat), z }
    let cmds: [Cmd]
    let width: CGFloat
    let role: Int // 0 principal, 1 destaque (ciano), 2 suave
}

struct MotoCircle {
    let cx: CGFloat, cy: CGFloat, r: CGFloat, width: CGFloat
    let role: Int
}

enum MotoArtData {
    static let strokes: [MotoStroke] = [
        MotoStroke(cmds: [.m(0.38, 0.4), .l(0.21, 0.45)], width: 0.014, role: 0),
        MotoStroke(cmds: [.m(0.4, 0.34), .l(0.52, 0.34), .q(0.57, 0.34, 0.57, 0.39), .l(0.57, 0.43), .q(0.57, 0.46, 0.53, 0.46), .l(0.42, 0.46), .q(0.39, 0.46, 0.39, 0.43), .z], width: 0.011, role: 0),
        MotoStroke(cmds: [.m(0.665, 0.22), .l(0.46, 0.32), .l(0.38, 0.4)], width: 0.012, role: 0),
        MotoStroke(cmds: [.m(0.665, 0.235), .l(0.6, 0.34), .l(0.57, 0.43)], width: 0.008, role: 2),
        MotoStroke(cmds: [.m(0.44, 0.22), .q(0.52, 0.165, 0.62, 0.195), .l(0.645, 0.225), .l(0.48, 0.275), .q(0.44, 0.265, 0.44, 0.22), .z], width: 0.012, role: 1),
        MotoStroke(cmds: [.m(0.17, 0.27), .q(0.3, 0.235, 0.43, 0.245)], width: 0.022, role: 1),
        MotoStroke(cmds: [.m(0.68, 0.205), .l(0.8, 0.45)], width: 0.014, role: 0),
        MotoStroke(cmds: [.m(0.67, 0.19), .l(0.64, 0.165), .l(0.615, 0.17)], width: 0.012, role: 0),
        MotoStroke(cmds: [.m(0.71, 0.23), .q(0.75, 0.215, 0.745, 0.265), .l(0.71, 0.26), .z], width: 0.01, role: 1),
        MotoStroke(cmds: [.m(0.45, 0.455), .l(0.3, 0.485), .l(0.11, 0.475)], width: 0.014, role: 2),
        MotoStroke(cmds: [.m(0.665, 0.345), .q(0.8, 0.235, 0.935, 0.345)], width: 0.008, role: 2),
        MotoStroke(cmds: [.m(0.1, 0.345), .q(0.21, 0.255, 0.32, 0.345)], width: 0.008, role: 2),
    ]
    static let circles: [MotoCircle] = [
        MotoCircle(cx: 0.21, cy: 0.45, r: 0.155, width: 0.016, role: 0),
        MotoCircle(cx: 0.21, cy: 0.45, r: 0.105, width: 0.006, role: 2),
        MotoCircle(cx: 0.21, cy: 0.45, r: 0.03, width: 0.01, role: 1),
        MotoCircle(cx: 0.8, cy: 0.45, r: 0.155, width: 0.016, role: 0),
        MotoCircle(cx: 0.8, cy: 0.45, r: 0.105, width: 0.006, role: 2),
        MotoCircle(cx: 0.8, cy: 0.45, r: 0.03, width: 0.01, role: 1),
        MotoCircle(cx: 0.7275, cy: 0.2425, r: 0.01, width: 0.006, role: 1),
    ]
    static let hubs: [CGPoint] = [CGPoint(x: 0.21, y: 0.45), CGPoint(x: 0.80, y: 0.45)]
}

struct MotoHeroArt: View, Equatable {
    /// Mostra a moto (o fundo sozinho serve de pano de fundo de outras telas).
    var showMoto: Bool = true

    private static let stars: [(CGFloat, CGFloat, CGFloat)] = [
        (0.04, 0.05, 1.4), (0.11, 0.18, 1.0), (0.19, 0.08, 1.8), (0.27, 0.22, 1.0), (0.33, 0.04, 1.2),
        (0.41, 0.15, 1.6), (0.48, 0.07, 1.0), (0.55, 0.20, 1.2), (0.62, 0.06, 1.8), (0.69, 0.16, 1.0),
        (0.76, 0.09, 1.4), (0.83, 0.21, 1.0), (0.90, 0.05, 1.6), (0.96, 0.17, 1.2), (0.08, 0.30, 1.0),
        (0.58, 0.31, 1.0), (0.93, 0.29, 1.4), (0.23, 0.33, 1.0)
    ]

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let hz = h * 0.60
            // Céu
            let sky = Gradient(stops: [
                .init(color: Color(red: 0.02, green: 0.04, blue: 0.12), location: 0),
                .init(color: Color(red: 0.12, green: 0.09, blue: 0.33), location: 0.45),
                .init(color: Color(red: 0.47, green: 0.16, blue: 0.43), location: 0.75),
                .init(color: Color(red: 1.0, green: 0.47, blue: 0.27), location: 1)
            ])
            ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: hz)),
                     with: .linearGradient(sky, startPoint: .zero, endPoint: CGPoint(x: 0, y: hz)))
            for s in Self.stars {
                let r = s.2
                ctx.fill(Path(ellipseIn: CGRect(x: s.0 * w - r, y: s.1 * h - r, width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(0.75)))
            }
            // Sol (recortado pelo horizonte)
            let sunR = h * 0.19
            let sunC = CGPoint(x: w * 0.74, y: hz - h * 0.02)
            ctx.drawLayer { layer in
                layer.clip(to: Path(CGRect(x: 0, y: 0, width: w, height: hz)))
                layer.drawLayer { glow in
                    glow.addFilter(.blur(radius: h * 0.06))
                    glow.fill(Path(ellipseIn: CGRect(x: sunC.x - sunR * 1.3, y: sunC.y - sunR * 1.3, width: sunR * 2.6, height: sunR * 2.6)),
                              with: .color(Color(red: 1, green: 0.45, blue: 0.3).opacity(0.5)))
                }
                let sunGrad = Gradient(colors: [Color(red: 1, green: 0.82, blue: 0.31), Color(red: 1, green: 0.40, blue: 0.55)])
                layer.fill(Path(ellipseIn: CGRect(x: sunC.x - sunR, y: sunC.y - sunR, width: sunR * 2, height: sunR * 2)),
                           with: .linearGradient(sunGrad, startPoint: CGPoint(x: 0, y: sunC.y - sunR), endPoint: CGPoint(x: 0, y: sunC.y + sunR)))
            }
            // Montanhas
            func mountain(_ pts: [(CGFloat, CGFloat)], _ color: Color) {
                var p = Path()
                p.move(to: CGPoint(x: pts[0].0 * w, y: pts[0].1 * h))
                for q in pts.dropFirst() { p.addLine(to: CGPoint(x: q.0 * w, y: q.1 * h)) }
                p.addLine(to: CGPoint(x: w, y: hz)); p.addLine(to: CGPoint(x: 0, y: hz)); p.closeSubpath()
                ctx.fill(p, with: .color(color))
            }
            mountain([(0, 0.50), (0.10, 0.40), (0.20, 0.47), (0.32, 0.33), (0.44, 0.46), (0.52, 0.42), (0.62, 0.50), (1, 0.50)],
                     Color(red: 0.18, green: 0.11, blue: 0.38))
            mountain([(0, 0.56), (0.14, 0.47), (0.28, 0.55), (0.40, 0.49), (0.58, 0.57), (0.78, 0.46), (0.92, 0.54), (1, 0.50)],
                     Color(red: 0.09, green: 0.055, blue: 0.23))
            // Chão + grade em perspectiva
            ctx.fill(Path(CGRect(x: 0, y: hz, width: w, height: h - hz)), with: .color(Color(red: 0.03, green: 0.04, blue: 0.10)))
            ctx.fill(Path(CGRect(x: 0, y: hz - 1.5, width: w, height: 3)), with: .color(Color(red: 1, green: 0.55, blue: 0.43)))
            let cyan = Theme.accent
            var grid = Path()
            for k in -14...14 {
                grid.move(to: CGPoint(x: w * 0.5 + CGFloat(k) * w * 0.012, y: hz))
                grid.addLine(to: CGPoint(x: w * 0.5 + CGFloat(k) * w * 0.16, y: h))
            }
            ctx.stroke(grid, with: .color(cyan.opacity(0.42)), lineWidth: 1)
            var y = hz, step = h * 0.012
            var n = 0
            while y < h {
                n += 1; step *= 1.28; y += step
                var line = Path(); line.move(to: CGPoint(x: 0, y: y)); line.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(line, with: .color(cyan.opacity(max(0.16, 0.6 - Double(n) * 0.032))), lineWidth: 1)
            }
            guard showMoto else { return }
            // Moto
            let mw = min(w * 0.52, h * 0.78)
            let ox = w * 0.10 + (w * 0.52 - mw) / 2
            let oy = hz + h * 0.04 - 0.62 * mw * 0.98
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * mw, y: oy + y * mw) }
            func color(_ role: Int) -> Color {
                switch role {
                case 1: return cyan
                case 2: return Color(red: 0.47, green: 0.63, blue: 0.78)
                default: return Color(red: 0.92, green: 0.96, blue: 1)
                }
            }
            // sombra
            ctx.drawLayer { sh in
                sh.addFilter(.blur(radius: h * 0.02))
                sh.fill(Path(ellipseIn: CGRect(x: ox, y: hz + h * 0.035, width: mw, height: h * 0.065)), with: .color(.black.opacity(0.6)))
            }
            func strokePath(_ s: MotoStroke) -> Path {
                var p = Path()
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
            func circlePath(_ c: MotoCircle) -> Path {
                let center = pt(c.cx, c.cy)
                let r = c.r * mw
                return Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
            var spokes = Path()
            for hub in MotoArtData.hubs {
                let c = pt(hub.x, hub.y)
                for k in 0..<8 {
                    let a = CGFloat(k) * .pi / 4
                    spokes.move(to: CGPoint(x: c.x + cos(a) * 0.03 * mw, y: c.y + sin(a) * 0.03 * mw))
                    spokes.addLine(to: CGPoint(x: c.x + cos(a) * 0.105 * mw, y: c.y + sin(a) * 0.105 * mw))
                }
            }
            // brilho
            ctx.drawLayer { glow in
                glow.addFilter(.blur(radius: mw * 0.012))
                for s in MotoArtData.strokes {
                    glow.stroke(strokePath(s), with: .color(cyan.opacity(0.6)),
                                style: StrokeStyle(lineWidth: s.width * mw * 1.8, lineCap: .round, lineJoin: .round))
                }
                for c in MotoArtData.circles {
                    glow.stroke(circlePath(c), with: .color(cyan.opacity(0.6)), lineWidth: c.width * mw * 1.8)
                }
            }
            ctx.stroke(spokes, with: .color(color(2)), lineWidth: max(1, 0.003 * mw))
            for s in MotoArtData.strokes {
                ctx.stroke(strokePath(s), with: .color(color(s.role)),
                           style: StrokeStyle(lineWidth: max(1, s.width * mw), lineCap: .round, lineJoin: .round))
            }
            for c in MotoArtData.circles {
                ctx.stroke(circlePath(c), with: .color(color(c.role)), lineWidth: max(1, c.width * mw))
            }
        }
        .drawingGroup(opaque: true)
    }
}
