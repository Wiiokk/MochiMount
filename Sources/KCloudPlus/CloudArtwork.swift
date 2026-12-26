import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Select the property wrapper when building with Command Line Tools without SwiftUI macros.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Workbench {
    // Desktop type ramp shared by the workbench, inspectors and preferences.
    static let title = Font.system(size: 20, weight: .semibold)
    static let section = Font.system(size: 14, weight: .semibold)
    static let label = Font.system(size: 13, weight: .medium)
    static let note = Font.system(size: 12)
    static let meta = Font.system(size: 11)

    private static func tone(_ day: (CGFloat, CGFloat, CGFloat), _ night: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    static let accent = tone((0.449, 0.294, 0.236), (0.849, 0.741, 0.588))
    static let background = tone((0.979, 0.971, 0.952), (0.112, 0.110, 0.102))
    static let inset = tone((0.999, 0.995, 0.982), (0.157, 0.148, 0.136))
    static let binder = tone((0.947, 0.927, 0.896), (0.143, 0.137, 0.126))
    static let sand = tone((0.930, 0.897, 0.819), (0.255, 0.231, 0.190))
    static let stone = tone((0.392, 0.373, 0.349), (0.811, 0.792, 0.752))
    static let warning = tone((0.576, 0.275, 0.0), (1, 0.741, 0.444))
    static let ink = tone((0.185, 0.158, 0.124), (0.944, 0.916, 0.847))
    static let border = tone((0.835, 0.814, 0.760), (0.315, 0.296, 0.264))
    static let verified = tone((0.165, 0.390, 0.315), (0.504, 0.781, 0.675))
    static let storageHeld = tone((0.449, 0.342, 0.219), (0.957, 0.815, 0.615))
    static let storageFreeable = tone((0.267, 0.538, 0.500), (0.372, 0.703, 0.641))
    static let storageProtected = tone((0.61, 0.648, 0.681), (0.49, 0.53, 0.58))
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
    func mochiCollectionTray() -> some View {
        clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .mochiPaper(cornerRadius: 11)
            .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

struct CollectionSearchField: View {
    let title: String
    let accessibilityTitle: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(Workbench.stone)
                .accessibilityHidden(true)
            TextField(title, text: $text).textFieldStyle(.plain)
                .focused($focused).accessibilityLabel(accessibilityTitle)
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 24, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(Workbench.stone)
                    .accessibilityLabel(tr("清除筛选")).help(tr("清除筛选"))
            }
        }
        .padding(.leading, 9).padding(.trailing, 5).frame(minHeight: 28)
        .background { Capsule().fill(Workbench.inset) }
        .overlay {
            Capsule().strokeBorder(focused ? Color.accentColor : Workbench.border,
                                   lineWidth: focused ? 2 : 1).allowsHitTesting(false)
        }
    }
}

extension View {
    func mochiSecondaryControl() -> some View { buttonStyle(MochiButtonStyle(paper: true)) }

    /// A segmented control on macOS uses the longest title for every segment.
    /// Measure it at its intrinsic width so it can never cover the next control.
    /// Both presentations keep the same selection binding and accessibility label.
    func mochiAdaptivePicker(minimum: CGFloat = 0) -> some View {
        ViewThatFits(in: .horizontal) {
            self.pickerStyle(.segmented).fixedSize().frame(minWidth: minimum, alignment: .leading)
            self.pickerStyle(.menu).fixedSize()
        }
    }
    func mochiGlassSurface(interactive: Bool = false) -> some View { modifier(MochiGlassSurface(interactive: interactive)) }
    func mochiPaper(cornerRadius: CGFloat = 12) -> some View { modifier(PaperSurface(radius: cornerRadius)) }

    func mochiListToolbar() -> some View {
        controlSize(.small)
            .padding(.horizontal, 16)
            .frame(minHeight: 45)
            .background(Workbench.inset)
    }

    func mochiTrayEdge() -> some View { modifier(TrayEdge()) }

    @ViewBuilder func mochiWindowBacking() -> some View {
        if #available(macOS 15.0, *) { containerBackground(Workbench.background, for: .window) }
        else { background(Workbench.background) }
    }

    @ViewBuilder func mochiScrollEdge() -> some View {
        if #available(macOS 26.0, *) { scrollEdgeEffectHidden(true, for: .top) }
        else { self }
    }
}

private struct TrayEdge: ViewModifier {
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        Rectangle().fill(contrast == .increased ? Workbench.stone : Workbench.border)
            .frame(height: 1 / max(scale, 1))
            .accessibilityHidden(true)
    }
}

/// A stationary binding behind the sidebar. Its edge remains crisp while pages and selections change.
struct MochiBinder: View {
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Workbench.binder
            .overlay(alignment: .trailing) {
                if !reduceTransparency && contrast != .increased {
                    Canvas { context, size in
                        var stitch = Path()
                        stitch.move(to: CGPoint(x: 1, y: 0))
                        stitch.addLine(to: CGPoint(x: 1, y: size.height))
                        context.stroke(stitch, with: .color(Workbench.stone.opacity(0.30)),
                                       style: StrokeStyle(lineWidth: 1 / max(scale, 1), dash: [2, 3]))
                    }
                    .frame(width: 6)
                }
            }
            .accessibilityHidden(true).allowsHitTesting(false)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered = false
    var pressed = false
    var paper = false

    func body(content: Content) -> some View {
        let large = size == .large || size == .extraLarge
        let small = size == .small || size == .mini
        let radius: CGFloat = large ? 12 : (small ? 7 : 9)
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let lightRim = Color.white.opacity(contrast == .increased ? 0.9 : (scheme == .dark ? 0.58 : 0.18))
        let border = paper ? (contrast == .increased ? Workbench.stone : Workbench.border) : lightRim
        let raised = hovered && enabled && !pressed
        let face = paper ? (pressed ? Workbench.sand : Workbench.inset) : Color.black
        let lettering = paper ? Workbench.ink : Color.white.opacity(pressed ? 0.75 : 1)
        return content
            .foregroundStyle(enabled ? lettering : Workbench.stone)
            .padding(.horizontal, large ? 14 : (small ? 7 : 10))
            .frame(minWidth: 28, minHeight: large ? 36 : (small ? 24 : 28))
            .background {
                outline.fill(enabled ? face : Workbench.background)
                    .overlay { outline.strokeBorder(enabled ? border : Workbench.border, lineWidth: 1) }
                    .shadow(color: enabled && !pressed ? .black.opacity(scheme == .dark ? 0.28 : 0.14) : .clear,
                            radius: raised ? 3 : 1, y: raised ? 2 : 1)
            }
            .overlay { if raised { outline.strokeBorder(paper ? Workbench.accent.opacity(0.55) : Color.white.opacity(0.5), lineWidth: 1) } }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: raised)
            .onHover { hovered = $0 }
            .frame(minHeight: 28)
            .contentShape(Rectangle())
    }
}

struct MochiButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var paper = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(MochiButtonFace(pressed: configuration.isPressed, paper: paper))
            .opacity(configuration.isPressed ? 0.86 : 1)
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
                    .task { if animationCount == 0 { animationCount += 1 } }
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
        Text(text).font(Workbench.section).foregroundStyle(Workbench.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct WorkbenchDatum: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Workbench.note).foregroundStyle(Workbench.stone)
            Text(value).font(.body).lineLimit(3).truncationMode(.middle).textSelection(.enabled).help(value)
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
        if model.authorizationFailureDate != nil { return tr("重新验证授权") }
        if model.finderNeedsRepair { return tr("重试访达连接") }
        if needsApproval { return tr("前往访达启用") }
        return model.isMounted ? tr("在访达中打开") : tr("启用访达位置")
    }
    private var symbol: String { model.isMounted || needsApproval ? "macwindow" : "externaldrive.badge.plus" }

    var body: some View {
        Button {
            if model.authorizationFailureDate != nil { model.pendingPage = "connection" }
            else if model.finderNeedsRepair { model.retryNow() }
            else if needsApproval { model.openNativeFinder() }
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
