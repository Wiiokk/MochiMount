import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Select the property wrapper when building with Command Line Tools without SwiftUI macros.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Workbench {
    private static func tone(_ day: (CGFloat, CGFloat, CGFloat), _ night: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    static let accent = tone((0.425, 0.310, 0.195), (0.849, 0.741, 0.588))
    static let background = tone((0.977, 0.970, 0.951), (0.122, 0.117, 0.107))
    static let inset = tone((0.999, 0.995, 0.982), (0.157, 0.148, 0.136))
    static let sand = tone((0.930, 0.897, 0.819), (0.255, 0.231, 0.190))
    static let stone = tone((0.425, 0.403, 0.355), (0.72, 0.70, 0.635))
    static let ink = tone((0.185, 0.158, 0.124), (0.944, 0.916, 0.847))
    static let border = tone((0.835, 0.814, 0.760), (0.315, 0.296, 0.264))
    static let verified = tone((0.165, 0.390, 0.315), (0.504, 0.781, 0.675))
    static let storageHeld = tone((0.465, 0.398, 0.293), (0.752, 0.638, 0.459))
    static let storageFreeable = tone((0.321, 0.524, 0.497), (0.446, 0.686, 0.643))
    static let storageProtected = tone((0.562, 0.593, 0.626), (0.600, 0.654, 0.719))
}

struct MochiGlassControls<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: 8, content: content)
        } else { content() }
    }
}

private struct MochiSecondaryControl: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency { content.buttonStyle(.glass) }
        else { content.buttonStyle(.bordered) }
    }
}

private struct MochiGlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var interactive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular.interactive(interactive), in: Capsule())
        } else {
            content.background(.quaternary, in: Capsule())
        }
    }
}

extension View {
    func mochiSecondaryControl() -> some View { modifier(MochiSecondaryControl()) }
    func mochiGlassSurface(interactive: Bool = false) -> some View { modifier(MochiGlassSurface(interactive: interactive)) }
    func mochiPaper(cornerRadius: CGFloat = 12) -> some View { modifier(PaperSurface(radius: cornerRadius)) }

    func mochiListToolbar() -> some View {
        controlSize(.small)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(.bar)
    }

    @ViewBuilder func mochiScrollEdge() -> some View {
        if #available(macOS 26.0, *) { scrollEdgeEffectStyle(.soft, for: .top) }
        else { self }
    }
}

private struct PaperSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    let radius: CGFloat

    func body(content: Content) -> some View {
        let edge = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strong = contrast == .increased
        return content.background {
            edge.fill(Workbench.inset)
                .overlay {
                    edge.inset(by: 1).strokeBorder(
                        LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.08 : 0.85), .clear],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
                .overlay { edge.strokeBorder(strong ? Color.primary.opacity(0.68) : Workbench.border.opacity(0.8)) }
                .shadow(color: .black.opacity(scheme == .dark ? 0.18 : 0.07), radius: 2, y: 1)
                .accessibilityHidden(true)
        }
    }
}

private struct MochiButtonFace: ViewModifier {
    @Environment(\.controlSize) private var size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    var pressed = false

    func body(content: Content) -> some View {
        let large = size == .large || size == .extraLarge
        let small = size == .small || size == .mini
        let radius: CGFloat = large ? 9 : 6
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let border = Color.white.opacity(contrast == .increased ? 0.9 : (scheme == .dark ? 0.42 : 0.18))
        return content
            .foregroundStyle(enabled ? Color.white.opacity(pressed ? 0.75 : 1) : Color.secondary)
            .padding(.horizontal, large ? 14 : (small ? 7 : 10))
            .frame(minHeight: large ? 34 : (small ? 22 : 26))
            .background {
                outline.fill(enabled ? Color.black : Color.primary.opacity(0.08))
                    .overlay { outline.strokeBorder(enabled ? border : .clear, lineWidth: 1) }
                    .shadow(color: enabled && !pressed ? .black.opacity(scheme == .dark ? 0.28 : 0.14) : .clear,
                            radius: 1, y: 1)
            }
            .contentShape(outline)
    }
}

struct MochiButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(MochiButtonFace(pressed: configuration.isPressed))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.976 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

struct MochiMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.white)
            .modifier(MochiButtonFace())
    }
}

private struct MochiFeedback<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .smooth(duration: 0.22), value: value)
    }
}

extension View {
    func mochiFeedback<Value: Equatable>(_ value: Value) -> some View {
        modifier(MochiFeedback(value: value))
    }
}

struct CloudBrandMark: View {
    var side: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var animationCount = 0

    private struct Pose {
        var squash: CGFloat = 0
        var lift: CGFloat = 0
    }

    private static let artwork: NSImage? = {
        guard let url = Bundle.main.url(forResource: "MochiMark", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        Group {
            if reduceMotion { artwork }
            else {
                artwork
                    .keyframeAnimator(initialValue: Pose(), trigger: animationCount) { content, pose in
                        content
                            .scaleEffect(x: 1 + pose.squash, y: 1 - pose.squash, anchor: .bottom)
                            .offset(y: pose.lift)
                    } keyframes: { _ in
                        KeyframeTrack(\.squash) {
                            CubicKeyframe(0.105, duration: 0.10)
                            CubicKeyframe(-0.06, duration: 0.16)
                            CubicKeyframe(0, duration: 0.28)
                        }
                        KeyframeTrack(\.lift) {
                            LinearKeyframe(0, duration: 0.10)
                            CubicKeyframe(-3, duration: 0.16)
                            CubicKeyframe(0, duration: 0.28)
                        }
                    }
                    .task { animationCount += 1 }
                    .onHover { if $0 { animationCount += 1 } }
            }
        }.accessibilityHidden(true)
    }

    private var artwork: some View {
        Group {
            if let image = Self.artwork {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "externaldrive.fill").resizable().scaledToFit()
                    .padding(side * 0.2).foregroundStyle(Workbench.accent)
                    .background(Workbench.sand, in: RoundedRectangle(cornerRadius: side * 0.26))
            }
        }.frame(width: side, height: side)
    }
}

struct FileGlyph: View {
    private static let icons = NSCache<NSString, NSImage>()
    let name: String
    let directory: Bool
    let side: CGFloat

    var body: some View {
        let type = directory ? UTType.folder : (UTType(filenameExtension: (name as NSString).pathExtension) ?? .data)
        Image(nsImage: Self.icon(for: type))
            .resizable().interpolation(.high).scaledToFit()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

private extension FileGlyph {
    static func icon(for type: UTType) -> NSImage {
        let key = type.identifier as NSString
        if let icon = icons.object(forKey: key) { return icon }
        let icon = NSWorkspace.shared.icon(for: type)
        icons.setObject(icon, forKey: key)
        return icon
    }
}

struct WorkbenchHeading: View {
    let text: String
    var body: some View {
        Text(text).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

struct WorkbenchDatum: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).lineLimit(3).truncationMode(.middle).textSelection(.enabled).help(value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct FinderEntryControl: View {
    @ObservedObject var model: CloudModel
    var compact = false

    private var needsApproval: Bool { model.nativeFinderRegistered && !model.nativeFinderEnabled }
    private var title: String {
        if needsApproval { return "前往访达启用" }
        return model.isMounted ? "在访达中打开" : "启用访达位置"
    }
    private var symbol: String { model.isMounted || needsApproval ? "macwindow" : "externaldrive.badge.plus" }

    var body: some View {
        Button {
            if needsApproval { model.openNativeFinder() }
            else if model.isMounted { model.openVolume() }
            else { model.mount() }
        } label: {
            if compact { Image(systemName: symbol) }
            else { HStack(spacing: 5) { Image(systemName: symbol); Text(title) } }
        }
        .disabled(!model.isConfigured || model.nativeFinderBusy || model.isBusy)
        .accessibilityLabel(title).help(title)
    }
}
