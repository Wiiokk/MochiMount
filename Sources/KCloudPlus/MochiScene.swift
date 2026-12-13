import SwiftUI

/// All geometry is in points. The lamp follows Finder state, the dome lifts only during work.
struct MochiScene: View {
    var online: Bool
    var busy: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.controlActiveState) private var window
    @ViewState private var floating = false
    @ViewState private var hover = false
    var body: some View {
        ZStack {
            Canvas { g, size in
                let scale = min(size.width / 284, size.height / 164)
                g.translateBy(x: (size.width-284*scale)/2, y: (size.height-164*scale)/2)
                g.scaleBy(x: scale,y: scale)
                let cocoa = Color(red: 0.36, green: 0.21, blue: 0.16)
                func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Path {
                    Path(ellipseIn: CGRect(x:x,y:y,width:w,height:h))
                }
                func panel(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> Path {
                    Path(roundedRect:CGRect(x:x,y:y,width:w,height:h), cornerRadius:r)
                }
                func shade(_ p: Path,_ a: Color,_ b: Color,_ top: CGFloat,_ bottom: CGFloat) {
                    g.fill(p,with:.linearGradient(Gradient(colors:[a,b]),startPoint:CGPoint(x:0,y:top),endPoint:CGPoint(x:0,y:bottom)))
                }
                func star(_ x: Double, _ y: Double, _ r: Double, _ color: Color) {
                    var p = Path()
                    let center = CGPoint(x:x,y:y)
                    p.move(to:CGPoint(x:x-r,y:y))
                    for q in [CGPoint(x:x,y:y-r*1.3),CGPoint(x:x+r,y:y),CGPoint(x:x,y:y+r*1.3),CGPoint(x:x-r,y:y)] {
                        p.addQuadCurve(to:q,control:center)
                    }
                    g.fill(p,with:.color(color))
                }
                let gold = Color(red:0.84,green:0.52,blue:0.18)
                star(58,58,8,gold)
                star(73,43,3.4,gold.opacity(0.7))
                star(224,38,7,gold)
                star(238,55,3,gold.opacity(0.65))
                var shadow = g
                shadow.addFilter(.blur(radius:6))
                shadow.fill(oval(54,131,183,18),with:.color(.black.opacity(0.24)))
                let shell = panel(51,93,182,46,17)
                shade(shell,Color(red:0.9,green:0.76,blue:0.56),Color(red:0.62,green:0.48,blue:0.34),110,139)
                g.stroke(shell,with:.color(cocoa.opacity(0.55)),lineWidth:1)
                let front = panel(51,82,182,53,17)
                shade(front,.white,Color(red:0.87,green:0.78,blue:0.63),101,135)
                g.stroke(front,with:.color(cocoa.opacity(0.45)),lineWidth:1)
                var lid = Path()
                lid.move(to:CGPoint(x:68,y:111))
                lid.addCurve(to:CGPoint(x:53,y:92),control1:CGPoint(x:55,y:111),control2:CGPoint(x:47,y:103))
                lid.addLine(to:CGPoint(x:68,y:66))
                lid.addQuadCurve(to:CGPoint(x:84,y:58),control:CGPoint(x:72,y:58))
                lid.addLine(to:CGPoint(x:200,y:58))
                lid.addQuadCurve(to:CGPoint(x:216,y:66),control:CGPoint(x:212,y:58))
                lid.addLine(to:CGPoint(x:231,y:92))
                lid.addCurve(to:CGPoint(x:216,y:111),control1:CGPoint(x:237,y:103),control2:CGPoint(x:229,y:111))
                lid.closeSubpath()
                shade(lid,Color(red:0.92,green:0.81,blue:0.64),Color(red:1,green:0.98,blue:0.92),58,111)
                g.stroke(lid,with:.color(cocoa.opacity(0.42)),lineWidth:1.1)
                g.stroke(lid.offsetBy(dx:0,dy:-1.4),with:.color(.white.opacity(0.65)),lineWidth:1)
                for i in 0..<6 {
                    let x = 72 + Double(i*5)
                    g.fill(panel(x,119,2.5,7,1.25),with:.color(.white.opacity(0.6)))
                    g.fill(panel(x,118,2.5,7,1.25),with:.color(cocoa.opacity(0.57)))
                }
                g.fill(panel(180,118,31,7,3.5),with:.color(.white.opacity(0.7)))
                g.fill(panel(180,117,31,7,3.5),with:.color(cocoa.opacity(0.83)))
                g.fill(panel(183,119,25,3,1.5),with:.color(online ? Color(red:0.48,green:0.94,blue:0.73) : Color.orange))
                g.fill(oval(77,75,130,25),with:.radialGradient(Gradient(colors:[cocoa.opacity(0.46),.clear]),center:CGPoint(x:142,y:86),startRadius:20,endRadius:65))
            }
            Canvas { g, size in
                let scale = min(size.width / 284,size.height / 164)
                g.translateBy(x:(size.width-284*scale)/2,y:(size.height-164*scale)/2)
                g.scaleBy(x:scale,y:scale)
                var p = Path()
                p.move(to:CGPoint(x:142,y:93))
                p.addCurve(to:CGPoint(x:91,y:65),control1:CGPoint(x:109,y:93),control2:CGPoint(x:89,y:85))
                p.addCurve(to:CGPoint(x:142,y:15),control1:CGPoint(x:94,y:35),control2:CGPoint(x:113,y:15))
                p.addCurve(to:CGPoint(x:193,y:65),control1:CGPoint(x:171,y:15),control2:CGPoint(x:190,y:35))
                p.addCurve(to:CGPoint(x:142,y:93),control1:CGPoint(x:195,y:85),control2:CGPoint(x:175,y:93))
                g.addFilter(.shadow(color:Color.brown.opacity(0.17),radius:3,y:3))
                let ivory = Color(red:1,green:0.976,blue:0.92)
                g.fill(p,with:.radialGradient(Gradient(colors:[.white,ivory,Color(red:0.92,green:0.79,blue:0.65)]),center:CGPoint(x:125,y:39),startRadius:10,endRadius:70))
                g.stroke(p,with:.color(Color(red:0.46,green:0.28,blue:0.25)),lineWidth:1.9)
                var arc = Path()
                arc.move(to:CGPoint(x:105,y:47))
                arc.addQuadCurve(to:CGPoint(x:124,y:27),control:CGPoint(x:111,y:33))
                g.stroke(arc,with:.color(Color(red:0.88,green:0.56,blue:0.51)), style:StrokeStyle(lineWidth:2.9,lineCap:.round))
                let ink = Color(red:0.30,green:0.20,blue:0.17)
                for x in [127.0,157.0] {
                    g.fill(Path(ellipseIn:CGRect(x:x-2.3,y:57,width:4.6,height:6)),with:.color(ink))
                    g.fill(Path(ellipseIn:CGRect(x:x+(x<142 ? -13 : 3),y:65,width:10,height:4)),with:.color(.pink.opacity(0.16)))
                }
                var smile = Path()
                smile.move(to:CGPoint(x:138,y:65))
                smile.addQuadCurve(to:CGPoint(x:146,y:65),control:CGPoint(x:142,y:70))
                g.stroke(smile,with:.color(ink),style:StrokeStyle(lineWidth:1.65,lineCap:.round))
            }.offset(y:reduce ? 0 : hover ? -7 : busy && floating ? -4 : 0)
        }
        .animation(reduce ? nil : .spring(duration:0.38,bounce:0.28),value:hover)
        .onHover { hover = $0 }
        .onChange(of: busy && !reduce && window == .key, initial: true) { _, active in
            withAnimation(active ? .easeInOut(duration: 1.35).repeatForever(autoreverses: true) : nil) {
                floating = active
            }
        }
        .accessibilityHidden(true)
    }
}

/// A small paper-cut landscape behind the drive. It fades into the window
/// instead of drawing another frame around the primary action.
struct MochiSky: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = scheme == .dark
        Canvas { context, size in
            guard !reduceTransparency, contrast != .increased else { return }
            let scale = min(size.width / 380, size.height / 182)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            let gold = Color(red: 0.94, green: 0.66, blue: 0.30)
            var glow = context
            glow.scaleBy(x: 1, y: 0.51)
            let halo = Path(ellipseIn: CGRect(x: -177, y: -177, width: 354, height: 354))
            glow.fill(halo, with: .radialGradient(
                Gradient(colors: [gold.opacity(dark ? 0.23 : 0.38), .clear]), center: .zero, startRadius: 30, endRadius: 177
            ))
            for radius in [70.0, 78.0] {
                let disc = Path(ellipseIn: CGRect(x: -radius, y: -radius - 3, width: radius * 2, height: radius * 2))
                if radius == 70 { context.fill(disc, with: .color(gold.opacity(dark ? 0.08 : 0.16))) }
                context.stroke(disc, with: .color(Workbench.accent.opacity(0.19)), lineWidth: 0.65)
            }
            func cloud(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) {
                var g = context
                g.translateBy(x: x, y: y)
                g.scaleBy(x: scale, y: scale)
                var shape = Path()
                shape.move(to: CGPoint(x: -32, y: 0))
                shape.addCurve(to: CGPoint(x: -16, y: -12), control1: CGPoint(x: -33, y: -8), control2: CGPoint(x: -25, y: -15))
                shape.addCurve(to: CGPoint(x: 16, y: -8), control1: CGPoint(x: -9, y: -32), control2: CGPoint(x: 14, y: -29))
                shape.addQuadCurve(to: CGPoint(x: 30, y: 0), control: CGPoint(x: 27, y: -11))
                shape.closeSubpath()
                g.fill(shape, with: .linearGradient(Gradient(colors: [.white.opacity(dark ? 0.22 : 0.99),
                                                                    Workbench.inset.opacity(0.45)]),
                                                    startPoint: CGPoint(x: 0, y: -22), endPoint: .zero))
                g.stroke(shape, with: .color(Workbench.accent.opacity(0.23)), lineWidth: 0.75)
            }
            cloud(-114, -11, 0.80)
            cloud(117, 8, 0.96)
            cloud(112, -39, 0.49)
            for index in 0..<4 {
                let delta = CGFloat(index) * 6
                var ridge = Path()
                ridge.move(to: CGPoint(x: -189, y: 59 + delta))
                ridge.addCurve(to: CGPoint(x: -29, y: 45 + delta), control1: CGPoint(x: -129, y: -3 + delta),
                               control2: CGPoint(x: -99, y: 8 + delta))
                ridge.addCurve(to: CGPoint(x: 188, y: 40 + delta), control1: CGPoint(x: 63, y: 92 + delta),
                               control2: CGPoint(x: 112, y: -23 + delta))
                context.stroke(ridge, with: .linearGradient(Gradient(colors: [.clear, Workbench.accent.opacity(0.23), .clear]),
                                                            startPoint: CGPoint(x: -189, y: 0), endPoint: CGPoint(x: 188, y: 0)),
                               lineWidth: 0.8)
            }
        }
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}
