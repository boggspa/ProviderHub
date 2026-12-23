import SwiftUI

// The sidebar Code, Tasks and Lanes share. They draw the same column: the
// window's Code | Tasks | Lanes switch at its head, their action rows (New
// chat and Search, or New task and New Team) in one style, their own list
// under quiet section headers, and the same Settings row at its foot. One
// width and one shown/hidden preference serve them all, so switching parts
// never moves the switch or the content edge.

private typealias Semantic = HubTheme.Semantic

enum HubSidebarMetrics {
    /// Shared by Code, Tasks and Lanes; the keys are Code's, so a width users
    /// already chose carries over.
    static let visibleKey = "chatRailVisible"
    static let widthKey = "chatRailWidth"
}

/// The column itself: the switch band, the part's content, the plans' limits,
/// then Settings.
struct HubSidebar<Content: View>: View {
    var tabs: HubWindowTabs?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            // The window's switch heads the sidebar in every part.
            if let tabs { HubModeSwitchBand(tabs: tabs) }
            content.frame(maxHeight: .infinity, alignment: .top)
            Divider()
            HubPlanRings()
            HubSidebarSettingsButton().padding(.horizontal, 6).padding(.vertical, 8)
        }
    }
}

/// An action row at the top of the sidebar: a glyph in the rows' mark
/// column, the name, and the shortcut as a quiet hint.
struct HubSidebarAction: View {
    var icon: String
    var title: String
    var hint: String
    /// The row names the page now in front.
    var selected = false
    var action: () -> Void

    var body: some View {
        Button(action: action) { HubSidebarActionLabel(icon: icon, title: title, hint: hint) }
            .buttonStyle(.plain).modifier(ChatHoverFill())
            .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                .fill(selected ? Semantic.selection : .clear))
            .help("\(title) (\(hint))").accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The action row's label alone, for a row that swaps itself for a field
/// (Code's Search) and so builds its own button.
struct HubSidebarActionLabel: View {
    var icon: String
    var title: String
    var hint: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 12.5)).foregroundStyle(Semantic.secondaryInk).frame(width: 16, height: 16)
            Text(title).font(.system(size: 13)).foregroundStyle(Semantic.ink).lineLimit(1)
            Spacer(minLength: 4)
            Text(hint).font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk.opacity(0.7)).fixedSize()
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: 30).contentShape(Rectangle())
    }
}

/// The action rows' stack, padded the same in every part.
struct HubSidebarActions<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 2) { content }.padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 2)
    }
}

/// A section's quiet title, with its count when it has one.
struct HubSidebarSectionHeader: View {
    var title: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold))
            if let count, count > 0 { Text("\(count)").font(.system(size: 11)).monospacedDigit() }
        }
        .foregroundStyle(Semantic.secondaryInk)
        .padding(.leading, 12).padding(.top, 14).padding(.bottom, 4)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

/// Settings at the foot of the sidebar. Code passes its own opener through
/// `chatOpenSettings` (it falls back to an overlay outside the window); in
/// the window it opens the Settings part, on the section it was left at.
struct HubSidebarSettingsButton: View {
    @Environment(\.chatOpenSettings) private var openSettings
    @Environment(\.hubWindow) private var hubWindow

    var body: some View {
        Button {
            if let openSettings { openSettings(nil) } else { hubWindow?.openSettings() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(Semantic.secondaryInk)
                    .frame(width: 15)
                Text("Settings")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Semantic.ink)
                Spacer(minLength: 0)
                Text("⌘,").font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk.opacity(0.7))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ChatHoverFill())
        .help("Open Settings: Providers, desktop apps, gateway, Chat and Model Usage (⌘,)")
        .accessibilityLabel("Settings")
    }
}
