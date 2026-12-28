import AppKit
import LatentCore
import SwiftUI

/// The few visual constants that every screen shares. Photos carry the color; the interface stays neutral.
enum LatentStyle {
    /// Space between the window edge and content.
    static let margin: CGFloat = 24
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 7
    /// A quiet surface that groups related content in both appearances.
    static let fill = Color.primary.opacity(0.045)
    static let selection = Color.primary.opacity(0.1)
    static let rating = Color(nsColor: ratingColor)
    static let ratingColor = NSColor.systemOrange
    /// System orange and green are too pale for small text on a light ground.
    static let warning = adaptive("LatentWarning", dark: .systemOrange, light: NSColor(srgbRed: 0.66, green: 0.32, blue: 0, alpha: 1))
    static let success = adaptive("LatentSuccess", dark: .systemGreen, light: NSColor(srgbRed: 0.09, green: 0.43, blue: 0.19, alpha: 1))

    private static func adaptive(_ name: String, dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: name) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(LatentStyle.fill, in: RoundedRectangle(cornerRadius: LatentStyle.cardRadius))
    }
}

extension View {
    /// Every sidebar row has the same height, and the current one stays readable when the window is inactive.
    func sidebarRow(selected: Bool) -> some View {
        labelStyle(SidebarLabelStyle())
            .fontWeight(selected ? .semibold : .regular)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .padding(.horizontal, 7)
            .background(selected ? LatentStyle.selection : .clear, in: RoundedRectangle(cornerRadius: LatentStyle.controlRadius))
            .contentShape(Rectangle())
    }
}

/// Sets the icon color itself: with the sidebar default, the icons were missing on some launches in an active window.
private struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.foregroundStyle(Color.primary.opacity(0.65)).frame(width: 20)
            configuration.title
        }
    }
}

/// An icon that answers the pointer. Its color comes from the caller, so state stays visible.
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Icon(configuration: configuration) }

    private struct Icon: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : 0.35)
                .background(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.16 : hovered ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: LatentStyle.controlRadius))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

/// The frame of every sheet: a title, one line of explanation, actions, then content from the top.
struct SheetFrame<Actions: View, Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let model: LibraryModel
    let title: String
    let subtitle: String
    let size: CGSize
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                actions
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            SheetConnectionBanner(model: model)
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(LatentStyle.margin).frame(width: size.width, height: size.height)
    }
}

extension SheetFrame where Actions == EmptyView {
    init(model: LibraryModel, title: String, subtitle: String, size: CGSize, @ViewBuilder content: () -> Content) {
        self.init(model: model, title: title, subtitle: subtitle, size: size, actions: { EmptyView() }, content: content)
    }
}

/// A problem or a state that stays until it is resolved, with its remedy beside it.
struct MessageBar<Actions: View>: View {
    var text: String
    var detail: String?
    var isBusy = false
    var isProblem = true
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            if isBusy { ProgressView().controlSize(.small) }
            else if isProblem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LatentStyle.warning).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                if let detail { Text(detail).foregroundStyle(LatentStyle.warning) }
            }
            .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            actions
        }
        .card(padding: 12)
    }
}

/// Short confirmation of something that just happened. It sits near the controls that caused it.
struct NoticeCapsule: View {
    var text: String

    var body: some View {
        Text(text).font(.callout).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .accessibilityIdentifier("library-notice")
    }
}
