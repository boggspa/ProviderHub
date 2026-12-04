import SwiftUI

// The pickers' rules (the rows, the rail and search, effort carry-over) live
// in ProviderHubRemoteCore's ChatPickerRules.swift, which Provider Hub Remote
// also draws from; this file draws them.

/// A picker row with the colours SwiftUI draws it in.
protocol ChatPickerChoice: ChatPickerRow {
    var accent: Color { get }
    var connectionAccent: Color { get }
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
            Divider()
            ChatSharedPickerFooter(status: "Enabled in Provider Hub", title: "Use model", accent: choice?.accent ?? .accentColor,
                                   enabled: choice != nil && !disabled) { choose(choiceID, effort) }
        }.padding(8)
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
    var title: String
    var accent: Color
    var enabled: Bool
    /// The commit is on its way; the button waits for the answer.
    var pending = false
    var commit: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Text(status).font(.system(size: 10.5)).foregroundStyle(warning ?? .secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if pending { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
            Button(title, action: commit).controlSize(.small)
                .buttonStyle(.borderedProminent).tint(accent)
                .disabled(!enabled || pending).keyboardShortcut(.defaultAction)
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }
}

/// What both pickers browse: search and refresh, the provider rail, the model
/// list, then Reasoning (and Speed, where a speed is given to edit) beside it,
/// or as a bottom rail below 460 points. It edits the selection it is handed,
/// so the roster picker can hand it one seat after another.
struct ChatSharedModelBrowser<Choice: ChatPickerChoice, Mark: View>: View {
    var choices: [Choice]
    @Binding var choiceID: String
    @Binding var effort: String
    var speed: Binding<String>? = nil
    var disabled = false
    var refresh: () -> Void
    @ViewBuilder var mark: (Choice, Bool, CGFloat) -> Mark
    @State private var provider = ""
    @State private var search = ""
    @State private var showsFavourites = false
    @AppStorage(ChatPickerFavourites.defaultsKey) private var storedFavourites = Data()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var choice: Choice? { choices.first { $0.id == choiceID } }
    private var speeds: [ChatPickerSpeed] { speed == nil ? [] : choice?.speedOptions ?? [] }
    private var groups: [String] { ChatPickerList.connections(choices) }
    private var favourites: ChatPickerFavourites { ChatPickerFavourites(data: storedFavourites) }
    private var favouriteInk: Color { scheme == .dark ? .yellow : Color(red: 0.61, green: 0.42, blue: 0.03) }
    private var visible: [Choice] {
        ChatPickerList.visible(choices, connection: provider, search: search, favourites: showsFavourites ? favourites : nil)
    }
    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 460
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find an enabled model", text: $search).textFieldStyle(.plain).accessibilityLabel("Find an enabled model")
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain)
                        .accessibilityLabel("Refresh enabled models").disabled(disabled)
                }.font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 12)
                Divider()
                HStack(spacing: 0) {
                    providerRail.frame(width: compact ? 56 : 64)
                    Divider()
                    modelList.frame(maxWidth: .infinity)
                    if !compact { Divider(); reasoning.frame(width: speeds.isEmpty ? 120 : 138) }
                }
                if compact {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Reasoning").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 16) {
                                if let choice { ForEach(Array(choice.efforts.reversed()) + [""], id: \.self) { effortRow($0, accent: choice.accent) } }
                            }
                        }
                        if let choice, !speeds.isEmpty {
                            Text("Speed").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) { ForEach(speedValues, id: \.self) { speedRow($0, accent: choice.accent) } }
                            }
                        }
                    }.padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
        // The rail opens on the selection's provider, and follows it when the
        // roster picker hands over another seat.
        .onChange(of: choiceID, initial: true) { _, _ in
            if let choice { provider = choice.connectionID } else if provider.isEmpty { provider = groups.first ?? "" }
        }
    }
    private var providerRail: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 6) {
                Button { showsFavourites = true; search = "" } label: {
                    Image(systemName: "star.fill").font(.system(size: 19, weight: .medium)).foregroundStyle(favouriteInk)
                        .frame(width: 40, height: 36)
                        .background(RoundedRectangle(cornerRadius: 7).fill(showsFavourites ? favouriteInk.opacity(0.16) : .clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Favourites").accessibilityLabel("Favourites")
                    .accessibilityAddTraits(showsFavourites ? .isSelected : [])
                ForEach(groups, id: \.self) { group in
                    if let row = choices.first(where: { $0.connectionID == group }) {
                        Button { showsFavourites = false; provider = group; search = "" } label: {
                            mark(row, true, 24).frame(width: 40, height: 36)
                                .background(RoundedRectangle(cornerRadius: 7).fill(!showsFavourites && provider == group ? row.connectionAccent.opacity(0.16) : .clear))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(row.connectionLabel).accessibilityLabel(row.connectionLabel)
                            .accessibilityAddTraits(!showsFavourites && provider == group ? .isSelected : [])
                    }
                }
            }.frame(maxWidth: .infinity).padding(.vertical, 10)
        }
    }
    private var modelList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(showsFavourites ? "Favourites" : search.isEmpty ? choices.first(where: { $0.connectionID == provider })?.connectionLabel ?? "Models" : "Matches")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.top, 12)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(visible) { row in
                        HStack(spacing: 0) {
                            modelButton(row)
                            favouriteButton(row)
                        }
                        .background(RoundedRectangle(cornerRadius: 6).fill(choiceID == row.id ? row.accent.opacity(0.1) : .clear))
                    }
                    if visible.isEmpty {
                        Text(showsFavourites ? (search.isEmpty ? "Star a model to add it to Favourites." : "No matching favourites.")
                             : (search.isEmpty ? "Tick models in Provider Hub to list them here." : "No matching enabled models."))
                            .font(.system(size: 12)).foregroundStyle(.secondary).padding(12)
                    }
                }.padding(.horizontal, 8).padding(.vertical, 6)
            }
        }
    }
    private func modelButton(_ row: Choice) -> some View {
        Button {
            choiceID = row.id
            effort = ChatPickerList.effort(effort, on: row)
            if let speed { speed.wrappedValue = ChatPickerList.speed(speed.wrappedValue, on: row) }
        } label: {
            HStack(spacing: 7) {
                mark(row, false, 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.label).font(.system(size: 12, weight: choiceID == row.id ? .medium : .regular)).foregroundStyle(.primary).lineLimit(2)
                    Text(row.accountLabel + (row.context.map { " · \($0 / 1000)K" } ?? "")).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if speed != nil, !row.speedOptions.isEmpty {
                    Image(systemName: "bolt.fill").font(.system(size: 8)).foregroundStyle(.secondary.opacity(0.7))
                        .help("Offers " + row.speedOptions.map(\.label).joined(separator: " and "))
                }
                if choiceID == row.id { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(row.accent) }
            }.padding(.horizontal, 8).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(row.label + ", " + row.accountLabel).accessibilityAddTraits(choiceID == row.id ? .isSelected : [])
    }
    private func favouriteButton(_ row: Choice) -> some View {
        let starred = favourites.contains(row.id)
        let action = starred ? "Remove from Favourites" : "Add to Favourites"
        return Button {
            var updated = favourites
            updated.toggle(row.id)
            storedFavourites = updated.data
        } label: {
            Image(systemName: starred ? "star.fill" : "star").font(.system(size: 11, weight: .medium))
                .foregroundStyle(favouriteInk).frame(width: 30, height: 34).contentShape(Rectangle())
        }.buttonStyle(.plain).help(action)
            .accessibilityLabel(action + ": " + row.label + ", " + row.accountLabel)
    }
    private var reasoning: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reasoning").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            if let choice, !choice.efforts.isEmpty {
                ScrollView { VStack(alignment: .leading, spacing: 3) { ForEach(Array(choice.efforts.reversed()) + [""], id: \.self) { effortRow($0, accent: choice.accent) } } }
            } else { Text("Provider default").font(.system(size: 11)).foregroundStyle(.secondary); Spacer() }
            if let choice, !speeds.isEmpty {
                Divider()
                Text("Speed").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) { ForEach(speedValues, id: \.self) { speedRow($0, accent: choice.accent) } }
            }
        }.padding(.horizontal, 10).padding(.vertical, 10).frame(maxHeight: .infinity, alignment: .top)
    }
    /// Standard first, then each offered speed, cheapest first.
    private var speedValues: [String] { [""] + speeds.map(\.id) }
    private func speedRow(_ value: String, accent: Color) -> some View {
        let option = speeds.first { $0.id == value }
        let title = option?.label ?? "Standard"
        let selected = speed?.wrappedValue == value
        return Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) { speed?.wrappedValue = value } } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                ChatSpeedGlyph(speed: value).foregroundStyle(selected ? accent : Color.secondary.opacity(0.55)).frame(width: 14, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11, weight: selected ? .semibold : .regular)).foregroundStyle(selected ? Color.primary : .secondary)
                    if let detail = option?.detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 9.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Speed: " + title + (option.map { ", " + $0.detail } ?? ""))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func effortRow(_ value: String, accent: Color) -> some View {
        let title = ChatSharedEffort.title(value)
        return Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) { effort = value } } label: {
            HStack(spacing: 7) {
                Circle().fill(effort == value ? accent : Color.secondary.opacity(0.3)).frame(width: 6, height: 6)
                Text(title).font(.system(size: 11, weight: effort == value ? .semibold : .regular)).foregroundStyle(effort == value ? Color.primary : .secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Reasoning: " + title).accessibilityAddTraits(effort == value ? .isSelected : [])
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
