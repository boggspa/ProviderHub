import SwiftUI

// The pickers' rules (the rows, the rail and search, effort carry-over) live
// in ProviderHubRemoteCore's ChatPickerRules.swift, which Provider Hub Remote
// also draws from; this file draws them.

/// A picker row with the colours SwiftUI draws it in.
protocol ChatPickerChoice: ChatPickerRow {
    var accent: Color { get }
    var connectionAccent: Color { get }
}

/// The hairline between a picker's zones: the Team strip, the browser and the
/// footer. One definition so both pickers rule their sections identically.
struct ChatPickerDivider: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Rectangle()
            .fill(scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08))
            .frame(height: 0.75)
            .accessibilityHidden(true)
    }
}

/// Liquid Glass surface for picker popovers on macOS 26+ (and native sheet
/// glass on iOS 26+), with `.regularMaterial` fallback on earlier OS versions
/// so popover and sheet shells share the same translucent depth.
struct ChatPickerGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        #if os(macOS)
        if #available(macOS 26.0, *) {
            content
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
                .presentationBackground(.clear)
        } else {
            content
                .presentationBackground(.regularMaterial)
        }
        #else
        if #available(iOS 26.0, *) {
            content
        } else {
            content
                .presentationBackground(.regularMaterial)
        }
        #endif
        #else
        content
            .presentationBackground(.regularMaterial)
        #endif
    }
}

/// Subtle top-leading ambient glow tied to the live selected model's accent.
struct ChatPickerAmbientGlow: View {
    var accent: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RadialGradient(
            colors: [accent.opacity(scheme == .dark ? 0.11 : 0.055), .clear],
            center: .topLeading,
            startRadius: 8,
            endRadius: 240
        )
        .allowsHitTesting(false)
    }
}

/// The desktop's combined model picker, shared without host/model dependencies:
/// the browser below and one button. The Side Chat and a new chat use it; the
/// composer's roster picker draws the same browser for each of its seats
/// (ChatSharedRosterPicker.swift).
struct ChatSharedModelPicker<Choice: ChatPickerChoice, Mark: View>: View {
    var choices: [Choice]
    var initialChoiceID: String?
    var initialEffort: String
    var disabled = false
    var refresh: () -> Void
    var choose: (String, String) -> Void
    @ViewBuilder var mark: (Choice, Bool, CGFloat) -> Mark
    @State private var choiceID = ""
    @State private var effort = ""

    private var choice: Choice? { choices.first { $0.id == choiceID } }
    var body: some View {
        VStack(spacing: 0) {
            ChatSharedModelBrowser(choices: choices, choiceID: $choiceID, effort: $effort, disabled: disabled, refresh: refresh, mark: mark)
            ChatPickerDivider()
            ChatSharedPickerFooter(status: "Enabled in Provider Hub", title: "Use model", accent: choice?.accent ?? .accentColor,
                                   enabled: choice != nil && !disabled) { choose(choiceID, effort) }
        }
        .background(ChatPickerAmbientGlow(accent: choice?.accent ?? .clear))
        .onAppear { selectInitial() }
        .onChange(of: choices.map(\.id)) { _, ids in if !ids.contains(choiceID) { selectInitial() } }
    }
    private func selectInitial() {
        let row = choices.first { $0.id == initialChoiceID } ?? choices.first
        choiceID = row?.id ?? ""
        effort = ChatPickerList.effort(initialEffort, on: row)
    }
}

/// A picker's last line: what the choice means on the left, and the one
/// button that commits it on the right.
struct ChatSharedPickerFooter: View {
    var status: String
    /// The status's colour when it says what is wrong.
    var warning: Color? = nil
    /// Optional leading dot beside the footer status (e.g. active Team summary).
    var statusDot: Color? = nil
    var title: String
    var accent: Color
    var enabled: Bool
    /// The commit is on its way; the button waits for the answer.
    var pending = false
    var commit: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                if let statusDot, warning == nil {
                    Circle()
                        .fill(statusDot)
                        .frame(width: 6, height: 6)
                        .shadow(color: statusDot.opacity(scheme == .dark ? 0.72 : 0.35), radius: 3)
                }
                Text(status)
                    .font(.system(size: 11, weight: statusDot != nil ? .medium : .regular))
                    .foregroundStyle(warning ?? .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if pending { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
            Button(action: commit) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(
                        shape.fill(
                            LinearGradient(
                                colors: [accent.opacity(0.96), accent.opacity(0.78)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    )
                    .overlay(
                        shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.28 : 0.34), lineWidth: 0.75)
                    )
                    .shadow(color: accent.opacity(!enabled || pending ? 0 : (scheme == .dark ? 0.36 : 0.20)), radius: 6, y: 2)
                    .opacity(!enabled || pending ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .disabled(!enabled || pending)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// What both pickers browse: a horizontal scrolling provider strip (no `+N`
/// truncation), a clean search field, a single-column grouped model list with
/// per-model inline account toggles, and a docked borderless effort + speed
/// deck with a tactile detent slider.
struct ChatSharedModelBrowser<Choice: ChatPickerChoice, Mark: View>: View {
    var choices: [Choice]
    @Binding var choiceID: String
    @Binding var effort: String
    var speed: Binding<String>? = nil
    var disabled = false
    /// Only models a Team seat can use: the roster picker's Team listings.
    var toolReadyOnly = false
    var refresh: () -> Void
    /// Called after the browser selects a row, when the shell applies a solo
    /// seat's change immediately rather than on a commit.
    var onSelectionChange: (() -> Void)? = nil
    @ViewBuilder var mark: (Choice, Bool, CGFloat) -> Mark
    @State private var provider = ""
    @State private var search = ""
    @State private var showsFavourites = false
    @State private var hoveredGroupID: String?
    @AppStorage(ChatPickerFavourites.defaultsKey) private var storedFavourites = Data()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(iOS)
    private let isTouch = true
    #else
    private let isTouch = false
    #endif

    private var scopedChoices: [Choice] { toolReadyOnly ? choices.filter(\.supportsTools) : choices }
    private var choice: Choice? { scopedChoices.first { $0.id == choiceID } ?? choices.first { $0.id == choiceID } }
    private var speeds: [ChatPickerSpeed] { speed == nil ? [] : choice?.speedOptions ?? [] }
    private var groups: [String] { ChatPickerList.connections(scopedChoices) }
    private var favourites: ChatPickerFavourites { ChatPickerFavourites(data: storedFavourites) }
    private var favouriteInk: Color {
        scheme == .dark ? Color(red: 1.0, green: 0.78, blue: 0.25) : Color(red: 0.68, green: 0.45, blue: 0.02)
    }
    private var fastAmber: Color {
        scheme == .dark ? Color(red: 1.0, green: 0.72, blue: 0.28) : Color(red: 0.78, green: 0.46, blue: 0.02)
    }
    private var hairlineInk: Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.10)
    }
    private var visibleGroups: [ChatPickerModelGroup<Choice>] {
        let rows = ChatPickerList.visible(scopedChoices, connection: provider, search: search,
                                          favourites: showsFavourites ? favourites : nil)
        return ChatPickerList.grouped(rows)
    }
    private var headerSource: String {
        guard !showsFavourites, search.isEmpty else { return "" }
        return ChatPickerList.sharedSourceLabel(visibleGroups.flatMap(\.rows))
    }
    var body: some View {
        VStack(spacing: 0) {
            providerStrip
            ChatPickerDivider()
            searchBar
            ChatPickerDivider()
            contextSubheader
            modelList
            if choice != nil {
                ChatPickerDivider()
                effortDeck
            }
        }
        // The rail opens on the selection's provider, and follows it when the
        // roster picker hands over another seat.
        .onChange(of: choiceID, initial: true) { _, _ in
            syncProviderToSelection()
        }
        .onChange(of: groups) { _, next in
            if provider.isEmpty || !next.contains(provider) {
                syncProviderToSelection()
            }
        }
    }

    private func syncProviderToSelection() {
        if let choice {
            if !showsFavourites || provider.isEmpty {
                provider = choice.connectionID
            }
        } else if provider.isEmpty || !groups.contains(provider) {
            provider = groups.first ?? ""
        }
    }

    private func preferredRow(for group: ChatPickerModelGroup<Choice>) -> Choice {
        if let selected = group.rows.first(where: { $0.id == choiceID }) { return selected }
        if let starred = group.rows.first(where: { favourites.contains($0.id) }) { return starred }
        return group.rows[0]
    }

    private func selectRow(_ row: Choice) {
        let changed = choiceID != row.id
        choiceID = row.id
        let nextEffort = ChatPickerList.effort(effort, on: row)
        let effortChanged = effort != nextEffort
        effort = nextEffort
        var speedChanged = false
        if let speed {
            let nextSpeed = ChatPickerList.speed(speed.wrappedValue, on: row)
            speedChanged = speed.wrappedValue != nextSpeed
            speed.wrappedValue = nextSpeed
        }
        if changed || effortChanged || speedChanged {
            onSelectionChange?()
        }
    }

    // MARK: Provider strip

    private var providerStrip: some View {
        let fadeThreshold = isTouch ? 5 : 7
        return HStack(spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    showsFavourites = true
                    search = ""
                }
            } label: {
                providerTab(selected: showsFavourites, accent: favouriteInk) {
                    Image(systemName: "star.fill")
                        .font(.system(size: isTouch ? 15 : 13.5, weight: .medium))
                        .foregroundStyle(showsFavourites ? favouriteInk : Color.secondary.opacity(0.82))
                }
            }
            .buttonStyle(.plain)
            .help("Favourites")
            .accessibilityLabel("Favourites")
            .accessibilityAddTraits(showsFavourites ? .isSelected : [])

            Rectangle()
                .fill(hairlineInk)
                .frame(width: 0.75, height: 16)
                .padding(.bottom, 5)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: isTouch ? 6 : 5) {
                        ForEach(groups, id: \.self) { group in
                            if let row = scopedChoices.first(where: { $0.connectionID == group }) {
                                let isSelected = !showsFavourites && provider == group
                                Button {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                                        showsFavourites = false
                                        provider = group
                                        search = ""
                                    }
                                } label: {
                                    providerTab(selected: isSelected, accent: row.connectionAccent) {
                                        mark(row, true, isTouch ? 18 : 16)
                                            .opacity(isSelected ? 1.0 : 0.74)
                                    }
                                }
                                .buttonStyle(.plain)
                                .id(group)
                                .help(row.connectionLabel)
                                .accessibilityLabel(row.connectionLabel)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                    }
                    .padding(.trailing, groups.count >= fadeThreshold ? 14 : 2)
                }
                .mask {
                    if groups.count >= fadeThreshold {
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 18)
                        }
                    } else {
                        Color.black
                    }
                }
                .onChange(of: provider) { _, next in
                    guard !next.isEmpty else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: isTouch ? 13 : 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: isTouch ? 30 : 24, height: isTouch ? 30 : 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)
            .accessibilityLabel("Refresh enabled models")
            .help("Refresh enabled models")
            .disabled(disabled)
        }
        .padding(.horizontal, 11)
        .padding(.top, isTouch ? 10 : 8)
        .padding(.bottom, 2)
    }

    private func providerTab<Content: View>(selected: Bool, accent: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: isTouch ? 6 : 5) {
            content()
                .frame(width: isTouch ? 34 : 28, height: isTouch ? 28 : 24)
            Capsule(style: .continuous)
                .fill(selected ? accent : .clear)
                .frame(width: isTouch ? 20 : 18, height: 2.3)
                .shadow(color: selected ? accent.opacity(scheme == .dark ? 0.72 : 0.35) : .clear, radius: 4)
        }
        .padding(.horizontal, 1)
        .contentShape(Rectangle())
    }

    // MARK: Search and sub-header

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: isTouch ? 13 : 12, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.78))
            TextField("Search models…", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: isTouch ? 14 : 12))
                .accessibilityLabel("Search models")
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: isTouch ? 14 : 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isTouch ? 10 : 8.5)
    }

    private var contextSubheader: some View {
        HStack(spacing: 6) {
            if showsFavourites && search.isEmpty {
                Text("FAVOURITES")
                    .font(.system(size: isTouch ? 11 : 9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(favouriteInk)
            } else if !search.isEmpty {
                Text("MATCHES")
                    .font(.system(size: isTouch ? 11 : 9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
            } else if let row = scopedChoices.first(where: { $0.connectionID == provider }) {
                Text(row.connectionLabel)
                    .font(.system(size: isTouch ? 12 : 10.5, weight: .semibold))
                    .foregroundStyle(row.connectionAccent)
                    .lineLimit(1)
                if !headerSource.isEmpty {
                    Text(headerSource)
                        .font(.system(size: isTouch ? 11.5 : 10))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .fixedSize()
                }
            } else {
                Text("Models")
                    .font(.system(size: isTouch ? 12 : 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if toolReadyOnly {
                Text("Tool-ready")
                    .font(.system(size: isTouch ? 11 : 9.5, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: Grouped model list

    private var modelList: some View {
        let items = visibleGroups
        let showLeadingMark = showsFavourites || !search.isEmpty
        return ScrollView {
            LazyVStack(spacing: 2.5) {
                ForEach(items) { group in
                    modelGroupRow(group, showLeadingMark: showLeadingMark)
                }
                if items.isEmpty {
                    Text(showsFavourites
                         ? (search.isEmpty ? "Star a model to add it to Favourites." : "No matching favourites.")
                         : (search.isEmpty ? "Tick models in Provider Hub to list them here." : "No matching enabled models."))
                        .font(.system(size: isTouch ? 13 : 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelGroupRow(_ group: ChatPickerModelGroup<Choice>, showLeadingMark: Bool) -> some View {
        let activeRow = preferredRow(for: group)
        let isSelected = group.contains(choiceID: choiceID)
        let showAccounts = ChatPickerList.showsAccounts(for: group, in: scopedChoices)
        let isStarred = favourites.contains(activeRow.id)
        let isHovered = hoveredGroupID == group.id
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        return VStack(alignment: .leading, spacing: showAccounts ? (isTouch ? 2 : 1.5) : 0) {
            HStack(spacing: 0) {
                Button { selectRow(activeRow) } label: {
                    HStack(spacing: 8) {
                        if showLeadingMark {
                            mark(activeRow, false, isTouch ? 17 : 15)
                                .frame(width: isTouch ? 20 : 18, height: isTouch ? 20 : 18, alignment: .center)
                        }
                        Text(activeRow.label)
                            .font(.system(size: isTouch ? 14 : 12.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.90))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        HStack(spacing: 7) {
                            if let badge = ChatPickerList.contextBadge(activeRow.context) {
                                Text(badge)
                                    .font(.system(size: isTouch ? 11 : 9.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary.opacity(0.78))
                                    .fixedSize()
                            }
                            if speed != nil, !activeRow.speedOptions.isEmpty {
                                let fastOn = isSelected && !(speed?.wrappedValue ?? "").isEmpty
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: isTouch ? 10 : 8.5, weight: .semibold))
                                    .foregroundStyle(fastOn ? fastAmber : Color.secondary.opacity(0.62))
                                    .help("Offers " + activeRow.speedOptions.map(\.label).joined(separator: " and "))
                            }
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: isTouch ? 11.5 : 10, weight: .bold))
                                    .foregroundStyle(activeRow.accent)
                            }
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .padding(.vertical, showAccounts ? (isTouch ? 5 : 4) : (isTouch ? 9.5 : 7.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityLabel(activeRow.label + (showAccounts ? ", " + activeRow.accountLabel : ""))
                .accessibilityAddTraits(isSelected ? .isSelected : [])

                favouriteButton(for: activeRow, starred: isStarred, compact: showAccounts)
            }
            .padding(.top, showAccounts ? (isTouch ? 3 : 2.5) : 0)

            if showAccounts {
                accountStrip(for: group, activeRow: activeRow, isSelected: isSelected,
                             leadingInset: showLeadingMark ? (isTouch ? 38 : 36) : 10)
            }
        }
        .background(
            shape.fill(
                isSelected
                    ? activeRow.accent.opacity(scheme == .dark ? 0.16 : 0.11)
                    : (isHovered ? Color.primary.opacity(scheme == .dark ? 0.05 : 0.04) : .clear)
            )
            .overlay(
                shape.fill(
                    LinearGradient(
                        colors: [isSelected && scheme == .dark ? Color.white.opacity(0.08) : .clear, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            )
        )
        .overlay(
            shape.strokeBorder(
                isSelected ? activeRow.accent.opacity(scheme == .dark ? 0.44 : 0.36) : .clear,
                lineWidth: 0.85
            )
        )
        .onHover { hovering in
            #if os(macOS)
            hoveredGroupID = hovering ? group.id : (hoveredGroupID == group.id ? nil : hoveredGroupID)
            #endif
        }
    }

    private func accountStrip(for group: ChatPickerModelGroup<Choice>, activeRow: Choice, isSelected: Bool,
                              leadingInset: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isTouch ? 14 : 12) {
                ForEach(group.rows) { row in
                    let isActiveAcct = row.id == activeRow.id
                    let highlight = isActiveAcct && isSelected
                    let shortLabel = ChatPickerList.shortAccountLabel(row, headerSource: headerSource)
                    Button { selectRow(row) } label: {
                        HStack(spacing: 4.5) {
                            Circle()
                                .fill(
                                    isActiveAcct
                                        ? (isSelected ? row.accent : Color.secondary.opacity(0.45))
                                        : Color.clear
                                )
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            isActiveAcct
                                                ? Color.clear
                                                : Color.secondary.opacity(isSelected ? 0.48 : 0.34),
                                            lineWidth: 0.85
                                        )
                                )
                                .frame(width: highlight ? 5.5 : 5, height: highlight ? 5.5 : 5)
                                .shadow(color: highlight ? row.accent.opacity(0.75) : .clear, radius: 3)

                            Text(shortLabel)
                                .font(.system(size: isTouch ? 12 : 10, weight: highlight ? .semibold : .medium))
                                .foregroundStyle(
                                    highlight
                                        ? Color.primary
                                        : Color.secondary.opacity(isSelected ? 0.86 : 0.72)
                                )
                                .lineLimit(1)
                        }
                        .padding(.top, isTouch ? 2 : 0)
                        .padding(.bottom, isTouch ? 4.5 : 3)
                        .overlay(alignment: .bottom) {
                            if highlight {
                                Capsule(style: .continuous)
                                    .fill(row.accent)
                                    .frame(height: 1.6)
                                    .shadow(color: row.accent.opacity(0.65), radius: 3)
                            }
                        }
                        .fixedSize()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .accessibilityLabel(row.label + ", " + row.accountLabel)
                    .accessibilityAddTraits(row.id == choiceID ? .isSelected : [])
                }
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, 10)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, isTouch ? 6 : 5)
    }

    private func favouriteButton(for activeRow: Choice, starred: Bool, compact: Bool) -> some View {
        let action = starred ? "Remove from Favourites" : "Add to Favourites"
        return Button {
            var updated = favourites
            updated.toggle(activeRow.id)
            storedFavourites = updated.data
        } label: {
            Image(systemName: starred ? "star.fill" : "star")
                .font(.system(size: isTouch ? 13 : 11.5, weight: .medium))
                .foregroundStyle(starred ? favouriteInk : Color.secondary.opacity(scheme == .dark ? 0.34 : 0.36))
                .frame(width: isTouch ? 36 : 28, height: compact ? (isTouch ? 30 : 23) : (isTouch ? 36 : 28))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(action)
        .accessibilityLabel(action + ": " + activeRow.label + ", " + activeRow.accountLabel)
    }

    // MARK: Docked effort + speed deck

    @ViewBuilder private var effortDeck: some View {
        if let choice {
            let hasEfforts = !choice.efforts.isEmpty
            let hasSpeedSlot = speed != nil
            let currentSpeed = speed?.wrappedValue ?? ""
            let activeSpeed = speeds.first { $0.id == currentSpeed }
            let fastOn = !currentSpeed.isEmpty
            let supportsFast = !speeds.isEmpty
            let isDefaultEffort = effort.isEmpty

            if hasEfforts || (hasSpeedSlot && supportsFast) {
                VStack(spacing: hasEfforts ? 9 : 0) {
                    HStack(spacing: 6) {
                        if hasSpeedSlot {
                            Button {
                                let next = ChatPickerList.nextSpeed(after: currentSpeed, on: choice)
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
                                    speed?.wrappedValue = next
                                }
                                onSelectionChange?()
                            } label: {
                                HStack(spacing: 4) {
                                    if fastOn {
                                        ChatSpeedGlyph(speed: currentSpeed)
                                            .shadow(color: fastAmber.opacity(scheme == .dark ? 0.65 : 0.25), radius: 4)
                                    } else {
                                        Image(systemName: "bolt.fill")
                                            .font(.system(size: isTouch ? 11 : 9.5, weight: .bold))
                                    }
                                    Text(speedButtonTitle(active: activeSpeed, fastOn: fastOn))
                                        .font(.system(size: isTouch ? 12.5 : 11, weight: fastOn ? .semibold : .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(!supportsFast ? Color.secondary.opacity(0.38) : (fastOn ? fastAmber : .secondary))
                                .padding(.vertical, isTouch ? 4 : 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!supportsFast || disabled)
                            .help(speedHelp(active: activeSpeed, supportsFast: supportsFast))
                            .accessibilityLabel("Speed: " + (activeSpeed?.label ?? "Standard"))
                            .accessibilityValue(fastOn ? (activeSpeed?.detail ?? "On") : "Off")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if hasEfforts {
                            HStack(spacing: 5.5) {
                                Circle()
                                    .fill(isDefaultEffort ? Color.secondary.opacity(0.45) : choice.accent)
                                    .frame(width: 6.5, height: 6.5)
                                    .shadow(color: isDefaultEffort ? .clear : choice.accent.opacity(scheme == .dark ? 0.78 : 0.35), radius: 4)
                                Text(ChatSharedEffort.title(effort))
                                    .font(.system(size: isTouch ? 14 : 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .fixedSize()
                            if !hasSpeedSlot {
                                Spacer(minLength: 6)
                            }
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { effort = "" }
                                onSelectionChange?()
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: isTouch ? 10.5 : 9.5, weight: .semibold))
                                    Text("Default")
                                        .font(.system(size: isTouch ? 12.5 : 11, weight: .medium))
                                }
                                .foregroundStyle(isDefaultEffort ? Color.secondary.opacity(0.42) : .secondary)
                                .padding(.vertical, isTouch ? 4 : 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isDefaultEffort || disabled)
                            .help("Use the provider's default reasoning effort")
                            .accessibilityLabel("Reset reasoning to Default")
                            .frame(maxWidth: hasSpeedSlot ? .infinity : nil, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 2)

                    if hasEfforts {
                        ChatPickerSlider(stops: choice.efforts, selection: $effort, accent: choice.accent, disabled: disabled,
                                         label: "Reasoning effort", valueText: ChatSharedEffort.title(effort),
                                         tickText: ChatSharedEffort.shortTitle, special: ChatSharedEffort.isTopSpecial, reset: "") {
                            onSelectionChange?()
                        }
                        if effort == "persistent" {
                            Text(choice.sourceLabel == "API"
                                 ? "Astra can work for up to 24 hours. OpenAI stores responses for background continuation."
                                 : "Astra can work for up to 24 hours across tool calls.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 6) {
                    Circle().fill(Color.secondary.opacity(0.4)).frame(width: 5.5, height: 5.5)
                    Text("Provider default reasoning")
                        .font(.system(size: isTouch ? 12 : 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func speedButtonTitle(active: ChatPickerSpeed?, fastOn: Bool) -> String {
        if fastOn, let active {
            return active.label + (active.shortTag.map { " · \($0)" } ?? "")
        }
        return speeds.first?.label ?? "Fast"
    }

    private func speedHelp(active: ChatPickerSpeed?, supportsFast: Bool) -> String {
        guard supportsFast else { return "Standard speed only" }
        if let active, !active.detail.isEmpty { return active.label + " — " + active.detail }
        return speeds.map { $0.label + ($0.detail.isEmpty ? "" : " (" + $0.detail + ")") }.joined(separator: " · ")
    }
}

/// Standard is a dot, Fast one bolt, Ultrafast two: a ladder that reads at a glance.
struct ChatSpeedGlyph: View {
    var speed: String
    var body: some View {
        switch speed {
        case "fast": Image(systemName: "bolt.fill").font(.system(size: 9, weight: .semibold))
        case "ultrafast":
            HStack(spacing: -2) {
                Image(systemName: "bolt.fill"); Image(systemName: "bolt.fill")
            }.font(.system(size: 9, weight: .semibold))
        default: Circle().frame(width: 6, height: 6)
        }
    }
}

/// A shared fixed-stop track. Spacing follows the order of the options, even
/// for unevenly spaced token counts. Only reasoning has an automatic setting.
struct ChatPickerSlider<Value: Equatable>: View {
    var stops: [Value]
    @Binding var selection: Value
    var accent: Color
    var disabled = false
    var label: String
    var valueText: String
    var tickText: (Value) -> String
    var special: (Value) -> Bool = { _ in false }
    var reset: Value? = nil
    var onCommit: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(iOS)
    private let trackHeight: CGFloat = 36
    #else
    private let trackHeight: CGFloat = 32
    #endif
    private var knobSize: CGFloat { trackHeight - 6 }
    private var selectedIndex: Int? { stops.firstIndex(of: selection) }
    private var specialInk: Color {
        scheme == .dark ? Color(red: 0.76, green: 0.56, blue: 1.0) : Color(red: 0.48, green: 0.28, blue: 0.82)
    }

    var body: some View {
        let labelIndices = ChatSharedEffort.sliderLabelIndices(count: stops.count, selectedIndex: selectedIndex)
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let inset = trackHeight / 2
                let activeX = selectedIndex.map { stopX($0, width: width, inset: inset) }
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(scheme == .dark ? Color.black.opacity(0.28) : Color.black.opacity(0.08))
                        .overlay(
                            Capsule(style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(scheme == .dark ? 0.09 : 0.24),
                                                 Color.white.opacity(scheme == .dark ? 0.02 : 0.0)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                    if let activeX {
                        Capsule(style: .continuous)
                            .fill(LinearGradient(colors: [accent.opacity(scheme == .dark ? 0.42 : 0.34),
                                                          accent.opacity(scheme == .dark ? 0.88 : 0.84)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .overlay(
                                Capsule(style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [Color.white.opacity(scheme == .dark ? 0.30 : 0.36), .clear],
                                            startPoint: .top,
                                            endPoint: UnitPoint(x: 0.5, y: 0.65)
                                        )
                                    )
                            )
                            .frame(width: min(width, max(trackHeight, activeX + inset)))
                    }
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: scheme == .dark
                                    ? [Color.white.opacity(0.22), Color.white.opacity(0.07), Color.white.opacity(0.15)]
                                    : [Color.black.opacity(0.13), Color.black.opacity(0.06), Color.black.opacity(0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.85
                        )
                    ForEach(Array(stops.enumerated()), id: \.offset) { index, value in
                        let x = stopX(index, width: width, inset: inset)
                        let covered = selectedIndex.map { index <= $0 } ?? false
                        if index != selectedIndex {
                            stopMarker(value: value, covered: covered)
                                .position(x: x, y: trackHeight / 2)
                        }
                    }
                    if let activeX {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color.white, Color(white: 0.92)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    scheme == .dark ? Color.white.opacity(0.95) : Color.black.opacity(0.10),
                                    lineWidth: 0.9
                                )
                            )
                            .shadow(color: .black.opacity(scheme == .dark ? 0.40 : 0.20), radius: 4, y: 1.5)
                            .frame(width: knobSize, height: knobSize)
                            .position(x: activeX, y: trackHeight / 2)
                    }
                }
                .frame(height: trackHeight)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            guard !disabled else { return }
                            let next = stops[nearestIndex(for: gesture.location.x, width: width, inset: inset)]
                            if next != selection {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.08)) { selection = next }
                            }
                        }
                        .onEnded { gesture in
                            guard !disabled else { return }
                            let next = stops[nearestIndex(for: gesture.location.x, width: width, inset: inset)]
                            selection = next
                            onCommit()
                        }
                )
            }
            .frame(height: trackHeight)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let inset = trackHeight / 2
                ZStack(alignment: .leading) {
                    ForEach(Array(stops.enumerated()), id: \.offset) { index, value in
                        if labelIndices.contains(index) {
                            tickLabel(value: value, index: index, width: width, inset: inset)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 14)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(valueText))
        .accessibilityAdjustableAction { direction in
            guard !disabled, !stops.isEmpty else { return }
            switch direction {
            case .increment:
                let next = min(stops.count - 1, (selectedIndex ?? -1) + 1)
                selection = stops[next]; onCommit()
            case .decrement:
                if let current = selectedIndex {
                    selection = current > 0 ? stops[current - 1] : (reset ?? stops[0])
                    onCommit()
                }
            @unknown default: break
            }
        }
    }

    @ViewBuilder private func stopMarker(value: Value, covered: Bool) -> some View {
        if special(value) {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(covered ? Color.white : specialInk)
                .shadow(color: covered ? .clear : specialInk.opacity(scheme == .dark ? 0.55 : 0.2), radius: 3)
        } else {
            Circle()
                .fill(covered ? Color.white.opacity(0.78) : Color.secondary.opacity(scheme == .dark ? 0.45 : 0.42))
                .frame(width: 4.5, height: 4.5)
        }
    }

    @ViewBuilder private func tickLabel(value: Value, index: Int, width: CGFloat, inset: CGFloat) -> some View {
        let isSelected = index == selectedIndex
        let color: Color = isSelected ? accent : (special(value) ? specialInk : .secondary)
        let text = Button {
            guard !disabled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.1)) { selection = value }
            onCommit()
        } label: {
            Text(tickText(value))
                .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        if stops.count == 1 {
            text.frame(maxWidth: .infinity, alignment: .center)
        } else if index == 0 {
            text.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 2)
        } else if index == stops.count - 1 {
            text.frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 2)
        } else {
            text.position(x: stopX(index, width: width, inset: inset), y: 7)
        }
    }

    private func stopX(_ index: Int, width: CGFloat, inset: CGFloat) -> CGFloat {
        guard stops.count > 1 else { return width / 2 }
        let usable = max(1, width - inset * 2)
        return inset + usable * CGFloat(index) / CGFloat(stops.count - 1)
    }

    private func nearestIndex(for x: CGFloat, width: CGFloat, inset: CGFloat) -> Int {
        guard stops.count > 1 else { return 0 }
        let usable = max(1, width - inset * 2)
        let fraction = min(max((x - inset) / usable, 0), 1)
        return Int((fraction * CGFloat(stops.count - 1)).rounded())
    }
}
