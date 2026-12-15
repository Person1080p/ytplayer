#if os(iOS)
import SwiftUI

/// The glass design system (docs/DESIGN.md). On iOS 26+ every surface here is real Liquid Glass (`glassEffect`);
/// on iOS 17-25 it falls back to a material with a hairline stroke and a soft shadow. With Reduce Transparency on,
/// all of them become solid `Theme.bg2` fills with a `Theme.line` stroke.
///
/// Use glass for things that float above content (controls, the mini player, toasts, chips over artwork), not for
/// the content itself (lists, cards in a feed stay solid or plain).
enum GlassStyle: Sendable {
    /// Frosted, legible over anything. The default.
    case regular
    /// More transparent: for controls sitting on rich imagery (Now Playing), where the image should show through.
    case clear

    @available(iOS 26.0, *)
    func glass(tint: Color?, interactive: Bool) -> Glass {
        var g: Glass = self == .clear ? .clear : .regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }
}

/// Paints a glass surface behind the view, in `shape`.
struct GlassSurface<S: Shape>: ViewModifier {
    let shape: S
    var style: GlassStyle = .regular
    var tint: Color?
    var interactive = false
    /// Hairline + shadow on the pre-26 fallback (off for surfaces that already sit on a material, e.g. the tab bar).
    var shadow = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background { shape.fill(tint.map { $0.opacity(0.9) } ?? Theme.bg2) }
                .overlay { shape.stroke(Theme.line, lineWidth: 1).allowsHitTesting(false) }
        } else if #available(iOS 26.0, *) {
            content.glassEffect(style.glass(tint: tint, interactive: interactive), in: shape)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(style == .clear ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.regularMaterial))
                        if let tint { shape.fill(tint.opacity(0.8)) }
                    }
                    .shadow(color: .black.opacity(shadow ? 0.28 : 0), radius: 14, y: 6)
                }
                .overlay {
                    shape.stroke(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.06)],
                                                startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }
}

extension View {
    /// A glass surface in `shape`: real Liquid Glass on iOS 26+, material + hairline + shadow before.
    /// - Parameters:
    ///   - tint: colours the glass (use sparingly: the primary action only).
    ///   - interactive: iOS 26 glass reacts to touches (scales and shimmers); use on tappable surfaces.
    func glassSurface<S: Shape>(_ shape: S, style: GlassStyle = .regular, tint: Color? = nil, interactive: Bool = false,
                                shadow: Bool = true) -> some View {
        modifier(GlassSurface(shape: shape, style: style, tint: tint, interactive: interactive, shadow: shadow))
    }

    /// Floating glass card: padding plus a rounded glass surface.
    func glassCard(cornerRadius: CGFloat = 20, padding: CGFloat = 16, style: GlassStyle = .regular) -> some View {
        self.padding(padding)
            .glassSurface(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), style: style)
    }

    /// `glassEffectID` on iOS 26 (glass shapes with ids morph into each other inside a `GlassGroup` when views
    /// appear or disappear in an animation); nothing before.
    @ViewBuilder
    func glassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

/// Groups neighbouring glass shapes so they render as one sampling pass and blend/morph into each other
/// (`GlassEffectContainer` on iOS 26; a plain container before). Wrap rows of glass buttons in one.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat?
    @ViewBuilder let content: Content
    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }
    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

// MARK: - Buttons

/// Round glass button: the label (an SF Symbol) centred in a `diameter` glass circle. Press feedback is the
/// interactive glass on iOS 26 and a press-scale before.
struct GlassCircleButtonStyle: ButtonStyle {
    var diameter: CGFloat = 44
    var style: GlassStyle = .regular
    var tint: Color?
    var foreground: Color = Theme.text
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .glassSurface(Circle(), style: style, tint: tint, interactive: true)
            .modifier(PressedScale(pressed: configuration.isPressed, scale: legacyScale))
            .opacity(enabled ? 1 : 0.4)
    }

    /// iOS 26 glass already reacts to the press; scaling again would double it.
    private var legacyScale: CGFloat {
        if #available(iOS 26.0, *) { return 1 }
        return 0.92
    }
}

/// Capsule glass button: text and/or icon in a glass pill. `prominent` tints it with the accent (one per screen).
struct GlassCapsuleButtonStyle: ButtonStyle {
    var prominent = false
    var small = false
    var style: GlassStyle = .regular
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ytp(small ? 13 : 15, .semibold))
            .foregroundStyle(prominent ? .white : Theme.text)
            .padding(.vertical, small ? 6 : 10).padding(.horizontal, small ? 12 : 18)
            .contentShape(Capsule())
            .glassSurface(Capsule(), style: style, tint: prominent ? Theme.accent : nil, interactive: true)
            .modifier(PressedScale(pressed: configuration.isPressed, scale: legacyScale))
            .opacity(enabled ? 1 : 0.4)
    }

    private var legacyScale: CGFloat {
        if #available(iOS 26.0, *) { return 1 }
        return Motion.pressScale
    }
}

extension ButtonStyle where Self == GlassCircleButtonStyle {
    static func glassCircle(_ diameter: CGFloat = 44, style: GlassStyle = .regular, tint: Color? = nil,
                            foreground: Color = Theme.text) -> GlassCircleButtonStyle {
        GlassCircleButtonStyle(diameter: diameter, style: style, tint: tint, foreground: foreground)
    }
}

extension ButtonStyle where Self == GlassCapsuleButtonStyle {
    static func glassCapsule(prominent: Bool = false, small: Bool = false, style: GlassStyle = .regular) -> GlassCapsuleButtonStyle {
        GlassCapsuleButtonStyle(prominent: prominent, small: small, style: style)
    }
}

extension View {
    /// The system glass button styles on iOS 26 (`.glass`, `.glassProminent`, which also adapt to toolbars and
    /// size classes), our `GlassCapsuleButtonStyle` before.
    @ViewBuilder
    func systemGlassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent { buttonStyle(.glassProminent).tint(Theme.accent) } else { buttonStyle(.glass) }
        } else {
            buttonStyle(GlassCapsuleButtonStyle(prominent: prominent))
        }
    }
}

// MARK: - Chip

/// Small glass pill for filters, tags and status over content or imagery. `selected` tints it with the accent.
struct GlassChip: View {
    let text: String
    var systemImage: String?
    var selected = false

    init(_ text: String, systemImage: String? = nil, selected: Bool = false) {
        self.text = text
        self.systemImage = systemImage
        self.selected = selected
    }

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 11, weight: .semibold)) }
            Text(text).font(.ytp(13, .semibold)).lineLimit(1)
        }
        .foregroundStyle(selected ? .white : Theme.text)
        .padding(.vertical, 6).padding(.horizontal, 12)
        .glassSurface(Capsule(), tint: selected ? Theme.accent.opacity(0.85) : nil, shadow: false)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - System chrome

extension View {
    /// Tab bar chrome: the system Liquid Glass bar on iOS 26+ (content scrolls under it), the app's opaque dark bar
    /// before.
    @ViewBuilder
    func ytpTabBarChrome() -> some View {
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self.toolbarBackground(Theme.tabBar.opacity(0.96), for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarColorScheme(.dark, for: .tabBar)
        }
    }

    /// Sheet background: the system glass presentation (and its corner radius) on iOS 26+, an opaque theme colour
    /// with 18 pt corners before.
    @ViewBuilder
    func ytpSheetBackground(_ color: Color = Theme.bg2) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            self.presentationBackground(color).presentationCornerRadius(18)
        }
    }
}
#endif
