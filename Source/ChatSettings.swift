import AppKit
import SwiftUI

struct ChatSettingsMenu: View {
    @ObservedObject var model: ChatModel
    @Environment(\.chatOpenSettings) private var openSettings

    var body: some View {
        Button {
            openSettings?(nil)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(HubTheme.Semantic.secondaryInk)
                    .frame(width: 15)
                Text("Settings")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HubTheme.Semantic.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ChatHoverFill())
        .help("Open Settings (General, Appearance, Colours, Model Usage, Plugins, Devices)")
        .accessibilityLabel("Chat settings")
    }
}

struct ChatGeneralSettingsView: View {
    @ObservedObject var model: ChatModel
    @AppStorage(ChatNotifications.defaultsKey) private var notifications = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Web search").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                Toggle("Allow web search", isOn: Binding(get: { model.webSearchEnabled }, set: { model.setWebSearchEnabled($0) }))
                Text("Allow agents to use their provider’s native web search. Applies to the next model request, including helpers and Side Chats.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.webSearchEnabled, let route = model.selectedRoute, route.supportsWebSearch != true {
                    Text("Native search unavailable for this model")
                        .font(.caption).foregroundStyle(HubTheme.Semantic.contextWarn)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            VStack(alignment: .leading, spacing: 10) {
                Text("Notifications").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                Toggle("Notify when a chat finishes or needs you", isOn: $notifications)
                Text("A notification when a chat finishes, fails, or waits for approval or an answer while you are looking elsewhere.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)
        }
    }
}

struct ChatAppearanceSettingsView: View {
    var chatModel: ChatModel?
    @AppStorage(HubTheme.Appearance.defaultsKey) private var appearance = HubTheme.Appearance.Mode.system
    @AppStorage(HubTheme.WindowStyle.defaultsKey) private var surface = HubTheme.WindowStyle.Mode.glass
    @AppStorage("chatMonospacedText") private var monospaced = false
    @AppStorage("chatFontChoice") private var fontChoice = ""
    @AppStorage("chatCustomFontName") private var customFontName = ""
    @AppStorage("chatTextSize") private var textSize = 13.0
    @AppStorage(ChatSeasonal.enabledKey) private var seasonalTouches = ChatSeasonal.defaultEnabled
    @AppStorage(ChatSeasonal.choiceKey) private var seasonalChoiceRaw = ChatSeasonChoice.auto.rawValue
    @AppStorage(ChatSkySettings.enabledKey) private var skyEffects = ChatSkySettings.defaultEnabled
    @Environment(\.chatHues) private var hues
    @Environment(\.chatOpenSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Theme & Window").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Theme").font(.system(size: 12.5, weight: .medium))
                        Text("Follow macOS or pin Light or Dark.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Theme", selection: Binding(
                        get: { appearance },
                        set: { appearance = $0; HubTheme.Appearance.apply() }
                    )) {
                        ForEach(HubTheme.Appearance.Mode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                }

                Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Window surface").font(.system(size: 12.5, weight: .medium))
                        Text("Glass translucency or opaque macOS window chrome.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Window", selection: Binding(
                        get: { surface },
                        set: { surface = $0; chatModel?.onSurfaceChange?(); (NSApp.delegate as? AppDelegate)?.applyWindowStyle() }
                    )) {
                        ForEach(HubTheme.WindowStyle.Mode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                }

                if chatModel != nil {
                    Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Custom Colours").font(.system(size: 12.5, weight: .medium))
                            Text(hues.isDefault ? "Using default Light and Dark palette." : "Custom surface hues active.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Customize Colours…") {
                            openSettings?(.colours)
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Seasonal touches").font(.system(size: 12.5, weight: .medium))
                        Text(ChatSeasonal.settingsSubtitle(enabled: seasonalTouches, choice: seasonalChoice))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Seasonal touches", isOn: $seasonalTouches)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Seasonal touches")
                }

                if seasonalTouches {
                    Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Season").font(.system(size: 12.5, weight: .medium))
                            Text("Follow the calendar automatically or pin a seasonal theme.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("Season", selection: Binding(
                            get: { seasonalChoice },
                            set: { seasonalChoiceRaw = $0.rawValue }
                        )) {
                            ForEach(ChatSeasonChoice.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 295)
                    }
                }

                Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sky effects").font(.system(size: 12.5, weight: .medium))
                        Text(ChatSkySettings.settingsSubtitle(enabled: skyEffects))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Sky effects", isOn: $skyEffects)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Sky effects")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            if chatModel != nil {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Typography").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Font").font(.system(size: 12.5, weight: .medium))
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 8) {
                            ForEach(ChatFonts.choices) { choice in
                                let on = selectedFont == choice.id
                                Button {
                                    ChatFontPanelController.shared.dismiss()
                                    fontChoice = choice.id
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(choice.title)
                                            .font(.system(size: 12, weight: on ? .semibold : .regular))
                                            .foregroundStyle(HubTheme.Semantic.ink)
                                        Spacer(minLength: 0)
                                        if on {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(HubTheme.Semantic.accentOnSurface)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                                        .fill(on ? HubTheme.Semantic.selection : HubTheme.Semantic.raisedSurface))
                                    .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                                        .strokeBorder(on ? HubTheme.Semantic.composerRim : HubTheme.Semantic.hairline, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }

                            let customOn = selectedFont == "custom"
                            Button {
                                ChatFontPanelController.shared.show(selection: selectedFont, customName: customFontName, size: textSize)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(customFontTitle)
                                        .font(.system(size: 12, weight: customOn ? .semibold : .regular))
                                        .foregroundStyle(HubTheme.Semantic.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                    if customOn {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(HubTheme.Semantic.accentOnSurface)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                                    .fill(customOn ? HubTheme.Semantic.selection : HubTheme.Semantic.raisedSurface))
                                .overlay(RoundedRectangle(cornerRadius: HubTheme.Radius.row, style: .continuous)
                                    .strokeBorder(customOn ? HubTheme.Semantic.composerRim : HubTheme.Semantic.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Rectangle().fill(HubTheme.Semantic.hairline).frame(height: 1)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Text size").font(.system(size: 12.5, weight: .medium))
                            Text("Base reading size before per-window zoom.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("Text size", selection: $textSize) {
                            Text("Small").tag(12.0)
                            Text("Default").tag(13.0)
                            Text("Large").tag(15.0)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hubCard(cornerRadius: HubTheme.Radius.panel)
            }
        }
    }
    private var selectedFont: String { ChatFonts.selection(fontChoice, legacyMonospaced: monospaced) }
    private var seasonalChoice: ChatSeasonChoice { ChatSeasonChoice(rawValue: seasonalChoiceRaw) ?? .auto }
    private var customFontTitle: String {
        guard !customFontName.isEmpty else { return "Custom…" }
        return "Custom: " + (NSFont(name: customFontName, size: 13)?.displayName ?? customFontName) + "…"
    }
}

struct ChatGitIndicator: View {
    @ObservedObject var model: ChatModel
    var body: some View {
        HStack(spacing: 0) {
            if let git = model.gitStatus {
                values(git)
            }
        }
        .task(id: "\(model.selectedID ?? "")|\(model.selected?.workspace ?? "")|\(model.connected)") {
            guard model.connected, model.selectedID != nil else { return }
            model.refreshGitStatus()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
                if NSApp.isActive { model.refreshGitStatus() }
            }
        }
    }
    private func values(_ git: ChatGitStatus) -> some View {
        HStack(spacing: 4) {
            Text("\(git.files) \(git.files == 1 ? "file" : "files")").foregroundStyle(.secondary)
            separator
            Text("+\(git.added)").foregroundStyle(Color(nsColor: .systemGreen))
            Text("−\(git.deleted)").foregroundStyle(Color(nsColor: .systemRed))
            if git.ahead > 0 || (git.behind ?? 0) > 0 { separator }
            if git.ahead > 0 { Text("↑\(git.ahead)").foregroundStyle(aheadGold) }
            if let behind = git.behind, behind > 0 { Text("↓\(behind)").foregroundStyle(Color(nsColor: .systemBlue)) }
        }.font(.system(size: 11)).fixedSize()
            .help(explanation(git)).accessibilityElement(children: .combine)
    }
    private var aheadGold: Color {
        HubTheme.Semantic.dynamic(light: NSColor(red: 0.64, green: 0.43, blue: 0.04, alpha: 1),
                                  dark: NSColor(red: 1, green: 0.77, blue: 0.28, alpha: 1))
    }
    private func explanation(_ git: ChatGitStatus) -> String {
        let comparison = git.upstream.map { "Ahead/behind cached " + $0 + "; tracked diff totals" }
            ?? "↑ counts local commits; no upstream; tracked diff totals"
        return git.branch + " · " + comparison
    }
    private var separator: some View { Text("|").foregroundStyle(.tertiary) }
}
