#if os(iOS)
import SwiftUI

/// Design tokens (spec-ui 2.1). Dark only.
enum Theme {
    static let bg = Color(hex: 0x0f0f12)
    static let bg2 = Color(hex: 0x17171c)
    static let bg3 = Color(hex: 0x212128)
    static let line = Color(hex: 0x2c2c35)
    static let seekBuffered = Color(hex: 0x5b5b68)
    static let text = Color(hex: 0xf3f3f6)
    static let muted = Color(hex: 0x9a9aa8)
    static let accent = Color(hex: 0xff4d6d)
    static let accent2 = Color(hex: 0x7c3aed)
    static let plex = Color(hex: 0xe5a00d)
    static let ok = Color(hex: 0x22c55e)
    static let warn = Color(hex: 0xf59e0b)
    static let danger = Color(hex: 0xef4444)
    static let tabBar = Color(hex: 0x0a0a0d)
    static let youtubeBadge = Color(hex: 0xcc0000)
    static let jellyfinBadge = Color(hex: 0xaa5cc3)
    static let folderBadge = Color(hex: 0x3b82f6)
    static let missing = Color(hex: 0xe5383b)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}

import SwiftUI
import UIKit
import YTPCore

// MARK: - Typography, layout helpers, shared styles (spec-ui 2.2, 2.3, 3.5)

extension Font {
    static func ytp(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
}

enum Metrics {
    static let page: CGFloat = 14
    /// Height of the floating glass mini player (iOS 17 - 26.0); `MiniPlayerClearance` reserves this + 12.
    static let miniHeight: CGFloat = 60
    /// Approximate height of the iOS 26 tab bar accessory (system-sized; used only to place the toast).
    static let accessoryHeight: CGFloat = 48
}

/// h1 / h2 / caption text styles.
struct PageTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.ytp(22, .bold)).foregroundStyle(Theme.text).padding(.top, 16).padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.ytp(18, .bold)).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
    }
}

struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.ytp(12, .medium)).tracking(0.72).foregroundStyle(Theme.muted)
    }
}

struct MutedText: View {
    let text: String
    var size: CGFloat = 13
    init(_ text: String, size: CGFloat = 13) { self.text = text; self.size = size }
    var body: some View { Text(text).font(.ytp(size)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true) }
}

struct ErrorLine: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.ytp(14)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true) }
}

// MARK: Buttons

struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, ghost, danger, on }
    var kind: Kind = .ghost
    var small = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color = kind == .primary ? .white : kind == .danger ? Theme.danger : kind == .on ? Theme.accent : Theme.text
        let bg: Color = kind == .primary ? Theme.accent : Theme.bg3
        configuration.label
            .font(.ytp(small ? 13 : 15, .semibold))
            .foregroundStyle(fg)
            .padding(.vertical, small ? 6 : 9).padding(.horizontal, small ? 12 : 16)
            .background(Capsule().fill(bg))
            .overlay(Capsule().stroke(kind == .on ? Theme.accent : .clear, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static func pill(_ kind: PillButtonStyle.Kind = .ghost, small: Bool = false) -> PillButtonStyle {
        PillButtonStyle(kind: kind, small: small)
    }
}

struct LinkButtonStyle: ButtonStyle {
    var color: Color = Theme.accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(color).underline(configuration.isPressed).opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 18
    var tint: Color = Theme.text
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 40, height: 40).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: Containers

struct Panel<Content: View>: View {
    let title: String?
    var dot: StatusDot.Kind?
    var pill: String?
    @ViewBuilder let content: Content
    init(_ title: String? = nil, dot: StatusDot.Kind? = nil, pill: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.dot = dot; self.pill = pill; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(spacing: 8) {
                    if let dot { StatusDot(kind: dot) }
                    SectionTitle(title)
                    if let pill {
                        Text(pill).font(.ytp(12, .semibold)).foregroundStyle(Theme.ok)
                            .padding(.vertical, 2).padding(.horizontal, 10)
                            .background(Capsule().fill(Theme.ok.opacity(0.18)))
                    }
                    Spacer(minLength: 0)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
        .padding(.bottom, 16)
    }
}

struct StatusDot: View {
    enum Kind { case ok, off, warn }
    let kind: Kind
    var body: some View {
        Circle().fill(kind == .ok ? Theme.ok : kind == .warn ? Theme.warn : Theme.line).frame(width: 9, height: 9)
    }
}

struct Notice: View {
    enum Style { case warning, fresh, plain }
    let text: String
    var style: Style = .plain
    init(_ text: String, style: Style = .plain) { self.text = text; self.style = style }
    var body: some View {
        let bg: Color = style == .warning ? Theme.warn.opacity(0.14) : style == .fresh ? Theme.accent.opacity(0.10) : Theme.bg2
        let border: Color = style == .warning ? Theme.warn.opacity(0.35) : style == .fresh ? Theme.accent.opacity(0.30) : Theme.line
        Text(text).font(.ytp(13)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(bg))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
    }
}

/// Text field styled like the web inputs.
struct YTPFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.ytp(16)).foregroundStyle(Theme.text).tint(Theme.accent)
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.bg2))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line, lineWidth: 1))
    }
}

extension View {
    func ytpField() -> some View { modifier(YTPFieldStyle()) }

    /// Row styling for pages built as a `List`.
    func plainRow(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        self.listRowInsets(EdgeInsets(top: top, leading: Metrics.page, bottom: bottom, trailing: Metrics.page))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    func pageList() -> some View {
        self.listStyle(.plain).scrollContentBackground(.hidden).background(Theme.bg)
    }

    /// Hides a list's own background; before iOS 26 also paints the page colour (the glass sheet shows through on 26).
    @ViewBuilder
    func sheetListBackground() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self.scrollContentBackground(.hidden).background(Theme.bg)
        }
    }

    /// A plain list inside a sheet: no painted background on iOS 26 so the system glass sheet shows through;
    /// the opaque page colour before.
    @ViewBuilder
    func sheetList() -> some View {
        if #available(iOS 26.0, *) {
            self.listStyle(.plain).scrollContentBackground(.hidden)
        } else {
            self.pageList()
        }
    }
}

struct Spinner: View {
    @State private var spin = false
    var body: some View {
        Circle().trim(from: 0, to: 1).stroke(Theme.line, lineWidth: 3)
            .overlay(Circle().trim(from: 0, to: 0.25).stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round)))
            .frame(width: 32, height: 32)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
            .frame(maxWidth: .infinity).padding(.vertical, 40)
            .accessibilityLabel("Loading")
    }
}

struct SwitchRow: View {
    let label: String
    @Binding var isOn: Bool
    var disabled = false
    var body: some View {
        Toggle(isOn: $isOn) {
            Text(label).font(.ytp(15)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        }
        .tint(Theme.accent)
        .disabled(disabled)
        .padding(.vertical, 2)
    }
}

/// Segmented pill tabs (spec-ui 2.3).
struct SegmentedTabs<ID: Hashable>: View {
    let items: [(id: ID, label: String)]
    @Binding var selection: ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(items, id: \.id) { item in
                        Button { withAnimation(Motion.resolved(Motion.snappy, reduceMotion: reduceMotion)) { selection = item.id } } label: {
                            GlassChip(item.label, selected: selection == item.id)
                        }
                        .buttonStyle(.pressScale)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

/// Failed loads show red text in place; offline is a calm empty state; cancellation is ignored (spec-ui 7).
struct LoadFailure: Equatable {
    var message: String
    var offline: Bool
    static func from(_ error: Error) -> LoadFailure? {
        let e = YTPError.wrap(error)
        if case .cancelled = e { return nil }
        return LoadFailure(message: e.message, offline: e.isOffline)
    }
}

enum Haptics {
    @MainActor static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}
#endif
