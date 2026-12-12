import SwiftUI

/// All geometry is in points. The lamp follows Finder state, the dome lifts only during work.
struct MochiScene: View {
    var online: Bool
    var busy: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.colorScheme) private var scheme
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
        .onChange(of:busy, initial:true) { _, active in
            if active && !reduce { withAnimation(.easeInOut(duration:1.35).repeatForever(autoreverses:true)) { floating = true } }
            else { floating = false }
        }
        .accessibilityHidden(true)
    }
}

struct DeskBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            LinearGradient(colors: dark ? [Color(red:0.18,green:0.168,blue:0.15),Color(red:0.27,green:0.221,blue:0.178)] :
                                [Color(red:1,green:0.994,blue:0.97),Color(red:0.958,green:0.892,blue:0.767)],
                           startPoint:.topLeading,endPoint:.bottomTrailing)
            Canvas { g, s in
                let x = s.width * 0.79
                for i in 0..<6 {
                    let r = CGFloat(66+i*19)
                    g.stroke(Path(ellipseIn:CGRect(x:x-r,y:s.height*0.52-r,width:r*2,height:r*2)),
                             with:.color(Workbench.accent.opacity(0.095)),lineWidth:0.75)
                }
                for x in stride(from:s.width-10,through:s.width*0.44,by:-10) {
                    for y in stride(from:8,through:s.height,by:10) {
                        g.fill(Path(ellipseIn:CGRect(x:x,y:y,width:1.3,height:1.3)),with:.color(Workbench.accent.opacity(0.14)))
                    }
                }
            }.mask(LinearGradient(colors:[.clear,.clear,.white],startPoint:.leading,endPoint:.trailing))
        }.accessibilityHidden(true)
    }
}
