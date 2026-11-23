import CoreGraphics
import Foundation

// Rebuild the macOS iconset from the editable master. Run from the project root:
// swift Scripts/make-icon.swift /tmp/MochiMount.iconset
let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift Scripts/make-icon.swift <output.iconset>\n".utf8))
    exit(2)
}
let out = URL(fileURLWithPath: args[1], isDirectory: true).standardizedFileURL
let resources = URL(fileURLWithPath: "Resources", isDirectory: true).standardizedFileURL
guard out.pathExtension == "iconset" else { exit(2) }
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func run(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

let master = resources.appendingPathComponent("MochiMount.svg").path
let png = resources.appendingPathComponent("MochiMark.png").path
try run("/usr/bin/sips", ["-s", "format", "png", master, "--out", png])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = String(size * scale)
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x.png" : ".png")
        try run("/usr/bin/sips", ["-z", pixels, pixels, png, "--out", out.appendingPathComponent(name).path])
    }
}
try run("/usr/bin/iconutil", ["-c", "icns", out.path, "-o", resources.appendingPathComponent("AppIcon.icns").path])

// A status item template uses alpha. Drawing the two strokes straight into a
// transparent PDF keeps the shape crisp on Retina displays and in either menu appearance.
let destination = resources.appendingPathComponent("MochiMenuTemplate.pdf")
var page = CGRect(x: 0, y: 0, width: 19, height: 15)
guard let pdf = CGContext(destination as CFURL, mediaBox: &page, nil) else { throw CocoaError(.fileWriteUnknown) }
pdf.beginPDFPage(nil)
pdf.translateBy(x: 0, y: page.height)
pdf.scaleBy(x: 0.5, y: -0.5)
pdf.setStrokeColor(gray: 0, alpha: 1)
pdf.setLineCap(.round)
pdf.setLineJoin(.round)
pdf.setLineWidth(3)
pdf.move(to: CGPoint(x: 19, y: 2.2))
pdf.addCurve(to: CGPoint(x: 5.6, y: 17), control1: CGPoint(x: 11.7, y: 2.2), control2: CGPoint(x: 5.6, y: 8.9))
pdf.addCurve(to: CGPoint(x: 19, y: 27.9), control1: CGPoint(x: 5.6, y: 24), control2: CGPoint(x: 10.6, y: 27.9))
pdf.addCurve(to: CGPoint(x: 32.4, y: 17), control1: CGPoint(x: 27.4, y: 27.9), control2: CGPoint(x: 32.4, y: 24))
pdf.addCurve(to: CGPoint(x: 19, y: 2.2), control1: CGPoint(x: 32.4, y: 8.9), control2: CGPoint(x: 26.3, y: 2.2))
pdf.closePath()
pdf.strokePath()
pdf.setLineWidth(2.3)
pdf.move(to: CGPoint(x: 10.7, y: 12.6))
pdf.addQuadCurve(to: CGPoint(x: 14.2, y: 8), control: CGPoint(x: 11.8, y: 9.8))
pdf.strokePath()
pdf.endPDFPage()
pdf.closePDF()
