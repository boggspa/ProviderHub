import SwiftUI

// Scheduled messages on the Mac: the composer's clock, the line docked above
// the composer while messages are banked, and the popover both open, with
// Send later and the list. The Chat Host keeps the bank and delivers it
// (docs/chat-host.md, "Scheduled messages"); ChatModel sends its four commands.

private typealias Semantic = HubTheme.Semantic

/// The composer's clock, beside send. With a draft it opens Send later; while
/// messages are banked it takes the chat's accent and their count, and opens
/// the list.
struct ChatScheduleButton: View {
    @ObservedObject var model: ChatModel
    @State private var showing = false

    var body: some View {
        let count = model.scheduled.count
        let draft = !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.attachments.isEmpty
        Button { showing = true } label: {
            chatToolbarPill {
                Image(systemName: "clock").font(.system(size: 12.5, weight: .medium))
                if count > 0 { Text("\(count)").font(.system(size: 10, weight: .semibold)).monospacedDigit() }
            }
            .foregroundStyle(count > 0 ? model.activeAccent : Semantic.secondaryInk)
        }
        .buttonStyle(.plain).modifier(ChatHoverFill())
        .disabled(!model.connected || !draft && count == 0)
        .popover(isPresented: $showing, arrowEdge: .top) { ChatSchedulePanel(model: model, draft: draft) { showing = false } }
        .onChange(of: model.selectedID) { _, _ in showing = false }
        .help(draft ? "Send later" : count > 0 ? "Scheduled messages" : "Type a message to send it later")
        .accessibilityLabel(draft ? "Send later" : "Scheduled messages")
        .accessibilityValue(count > 0 ? "\(count) scheduled" : "")
    }
}

/// What is banked, as one slim line against the composer: the message's time
/// and first line with a control to cancel it, or how many wait and when the
/// next goes. Like the live activity line it floats on the reading column,
/// and it opens the list.
struct ChatScheduledLine: View {
    @ObservedObject var model: ChatModel
    @State private var showing = false
    @Environment(\.chatTextStyle) private var textStyle

    var body: some View {
        let items = model.scheduled
        let next = items.first { $0.state != "failed" }
        HStack(spacing: textStyle.scaled(8)) {
            Button { showing = true } label: {
                HStack(spacing: textStyle.scaled(7)) {
                    Image(systemName: "clock").font(textStyle.system(11.5, weight: .medium)).foregroundStyle(model.activeAccent)
                    if items.count == 1, let item = items.first {
                        Text(ChatScheduleTime.label(Date(timeIntervalSince1970: item.due))).font(textStyle.system(12, weight: .medium))
                            .foregroundStyle(Semantic.ink).fixedSize()
                        ChatScheduledState(item: item, size: textStyle.scaled(10.5))
                        Text(ChatScheduledRow.firstLine(item)).font(textStyle.system(12)).foregroundStyle(Semantic.secondaryInk)
                            .lineLimit(1).truncationMode(.tail)
                    } else {
                        Text("\(items.count) scheduled").font(textStyle.system(12, weight: .medium)).foregroundStyle(Semantic.ink).fixedSize()
                        if let next {
                            Text("· next " + ChatScheduleTime.label(Date(timeIntervalSince1970: next.due)))
                                .font(textStyle.system(12)).foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                        }
                        let failed = items.filter { $0.state == "failed" }.count
                        if failed > 0 {
                            Label("\(failed) failed", systemImage: "exclamationmark.triangle.fill").font(textStyle.system(11))
                                .foregroundStyle(Semantic.approvalYolo).fixedSize()
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Scheduled messages")
            .accessibilityLabel(items.count == 1 ? "Scheduled message" : "\(items.count) scheduled messages")
            .accessibilityValue(next.map { "Next " + ChatScheduleTime.label(Date(timeIntervalSince1970: $0.due)) } ?? "")
            .accessibilityHint("Shows the list")
            if items.count == 1, let item = items.first {
                Button { model.cancelScheduled(item) } label: {
                    Image(systemName: "xmark").font(textStyle.system(9.5, weight: .semibold)).foregroundStyle(Semantic.secondaryInk)
                        .frame(width: textStyle.scaled(20), height: textStyle.scaled(20)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).modifier(ChatHoverFill())
                .help("Cancel this scheduled message").accessibilityLabel("Cancel scheduled message")
            }
        }
        .padding(.horizontal, 12).padding(.bottom, textStyle.scaled(8))
        .popover(isPresented: $showing, arrowEdge: .top) { ChatSchedulePanel(model: model, draft: false) { showing = false } }
        .onChange(of: model.selectedID) { _, _ in showing = false }
    }
}

/// The composer can also schedule a draft. The sidebar opens this panel for
/// a specific chat and lets the user pick a message before showing its actions.
struct ChatSchedulePanel: View {
    @ObservedObject var model: ChatModel
    var draft: Bool
    var chatID: String? = nil
    var dismiss: () -> Void
    @State private var selectedMessage: String?
    @State private var changingTime: String?

    var body: some View {
        let state = model.scheduleState(in: chatID)
        let items = state.messages
        VStack(alignment: .leading, spacing: 0) {
            if let changing = items.first(where: { $0.id == changingTime }) {
                ChatSendLater(title: "New time", action: "Change time", initial: Date(timeIntervalSince1970: max(changing.due, Date().timeIntervalSince1970 + 60 * 60)),
                              back: { changingTime = nil }) { due in
                    model.reschedule(changing, at: due, in: chatID); changingTime = nil
                }
            } else {
                if draft {
                    ChatSendLater(title: "Send later", action: "Schedule", initial: Date().addingTimeInterval(60 * 60)) { due in
                        model.schedule(at: due); dismiss()
                    }
                }
                if !items.isEmpty {
                    if draft { Divider().padding(.vertical, 4) }
                    messageList(items).disabled(chatID != nil && state.request != nil)
                } else if chatID != nil && state.request != nil {
                    Label("Loading scheduled messages…", systemImage: "clock")
                        .font(.system(size: 12)).foregroundStyle(Semantic.secondaryInk).padding(16)
                }
                if chatID != nil, let notice = state.notice {
                    Text(notice).font(.system(size: 11)).foregroundStyle(Semantic.approvalYolo)
                        .fixedSize(horizontal: false, vertical: true).padding(12)
                }
            }
        }
        .frame(width: 340)
        .onExitCommand(perform: dismiss)
        .onAppear { if let chatID { model.refreshSchedule(in: chatID) } }
        .onChange(of: items.map(\.id)) { _, ids in
            if let changingTime, !ids.contains(changingTime) { self.changingTime = nil }
            if let selectedMessage, !ids.contains(selectedMessage) { self.selectedMessage = nil }
            if ids.isEmpty && !draft && state.request == nil && state.notice == nil { dismiss() }
        }
        .onChange(of: state.request) { _, request in
            if chatID != nil && request == nil && items.isEmpty && state.notice == nil { dismiss() }
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { dismiss() }
        }
    }

    private func messageList(_ items: [ChatScheduledMessage]) -> some View {
        let selected = items.count == 1 ? items[0] : items.first { $0.id == selectedMessage }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if chatID != nil && items.count > 1 && selected != nil {
                    Button { selectedMessage = nil } label: {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }.buttonStyle(.plain).modifier(ChatHoverFill())
                        .help("Back to scheduled messages").accessibilityLabel("Back to scheduled messages")
                }
                Text("Scheduled").font(.system(size: 11, weight: .semibold))
            }.foregroundStyle(Semantic.secondaryInk).padding(.horizontal, 16).padding(.top, 10)
            ChatCappedHeight(ceiling: 360) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if chatID == nil {
                            ForEach(items) { messageOptions($0) }
                        } else if let selected {
                            messageOptions(selected)
                        } else {
                            ForEach(items) { item in
                                Button { selectedMessage = item.id } label: {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(ChatScheduleTime.label(Date(timeIntervalSince1970: item.due)))
                                                    .font(.system(size: 12, weight: .semibold))
                                                ChatScheduledState(item: item, size: 10.5)
                                            }
                                            Text(ChatScheduledRow.firstLine(item)).font(.system(size: 11))
                                                .foregroundStyle(Semantic.secondaryInk).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(Semantic.secondaryInk).accessibilityHidden(true)
                                    }.padding(8).contentShape(Rectangle())
                                }.buttonStyle(.plain).modifier(ChatHoverFill())
                            }
                        }
                    }.padding(.horizontal, 8).padding(.bottom, 8)
                }
            }
        }
    }

    private func messageOptions(_ item: ChatScheduledMessage) -> some View {
        ChatScheduledRow(item: item, editable: model.canEditScheduled(in: chatID),
                         change: { changingTime = item.id }, sendNow: { model.sendScheduledNow(item, in: chatID) },
                         edit: {
                             if model.editScheduled(item, in: chatID) {
                                 if let chatID, chatID != (model.pendingSelection ?? model.selectedID) { model.select(chatID) }
                                 dismiss()
                             }
                         }, cancel: { model.cancelScheduled(item, in: chatID) })
    }
}

/// The time picker: quick choices that show the time each gives, then a date
/// and time of the user's own, and what will happen at that time.
private struct ChatSendLater: View {
    var title: String
    var action: String
    var back: (() -> Void)? = nil
    var commit: (Date) -> Void
    @State private var date: Date

    init(title: String, action: String, initial: Date, back: (() -> Void)? = nil, commit: @escaping (Date) -> Void) {
        self.title = title; self.action = action; self.back = back; self.commit = commit
        _date = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let back {
                    Button(action: back) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Semantic.secondaryInk).help("Back to the list").accessibilityLabel("Back")
                        .keyboardShortcut(.cancelAction)
                }
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Semantic.ink)
            }
            VStack(spacing: 1) {
                ForEach(ChatScheduleTime.choices(), id: \.title) { choice in
                    Button { commit(choice.date) } label: {
                        HStack(spacing: 0) {
                            Text(choice.title).foregroundStyle(Semantic.ink)
                            Text(" · " + ChatScheduleTime.label(choice.date)).foregroundStyle(Semantic.secondaryInk)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12)).padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).modifier(ChatHoverFill())
                    .accessibilityLabel(choice.title + ", " + ChatScheduleTime.label(choice.date))
                }
            }.padding(.horizontal, -8)
            HStack(spacing: 8) {
                DatePicker("Date and time", selection: $date, in: Date()...Date().addingTimeInterval(366 * 86_400),
                           displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().datePickerStyle(.field)
                Spacer(minLength: 0)
                Button(action) { commit(date) }.buttonStyle(ChatButtonStyle(primary: true))
                    .disabled(date <= Date()).keyboardShortcut(.defaultAction)
            }
            Text("It arrives then exactly as if you pressed Send, as an update if a turn is running. Provider Hub has to be running to send it; otherwise it goes at its next launch.")
                .font(.system(size: 11)).foregroundStyle(Semantic.secondaryInk).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }
}

/// One banked message in the list: its time, the first two lines, why it is
/// waiting or failed, and what can be done with it.
private struct ChatScheduledRow: View {
    var item: ChatScheduledMessage
    /// Edit puts the message back in the composer, so it needs an empty one.
    var editable: Bool
    var change: () -> Void
    var sendNow: () -> Void
    var edit: () -> Void
    var cancel: () -> Void

    /// The message's opening words, or its files when it has no text.
    static func firstLine(_ item: ChatScheduledMessage) -> String {
        let line = item.text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if !line.isEmpty { return line }
        return item.attachments.map(\.name).joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "clock").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
                Text(ChatScheduleTime.label(Date(timeIntervalSince1970: item.due))).font(.system(size: 12, weight: .semibold)).foregroundStyle(Semantic.ink)
                ChatScheduledState(item: item, size: 10.5)
                Spacer(minLength: 0)
                if !item.attachments.isEmpty {
                    Label("\(item.attachments.count)", systemImage: "paperclip").font(.system(size: 10.5)).foregroundStyle(Semantic.secondaryInk)
                        .help(item.attachments.map(\.name).joined(separator: ", "))
                }
            }
            Text(item.text.isEmpty ? Self.firstLine(item) : item.text).font(.system(size: 12)).foregroundStyle(Semantic.ink)
                .lineLimit(2).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
            if !item.reason.isEmpty {
                Text(item.reason).font(.system(size: 11))
                    .foregroundStyle(item.state == "failed" ? Semantic.approvalYolo : Semantic.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 2) {
                action("Change time", change)
                action(item.state == "failed" ? "Retry now" : "Send now", sendNow)
                if editable { action("Edit", edit).help("Cancel it and put it back in the composer") }
                Spacer(minLength: 0)
                action("Cancel", cancel).help("Cancel this scheduled message")
            }.padding(.leading, -6)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scheduled for " + ChatScheduleTime.label(Date(timeIntervalSince1970: item.due)))
    }

    private func action(_ title: String, _ perform: @escaping () -> Void) -> some View {
        Button(title, action: perform).buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium)).foregroundStyle(Semantic.secondaryInk)
            .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
            .modifier(ChatHoverFill())
    }
}

/// A banked message that is due but held back says so; a failed one says it
/// will not go until it is changed or sent.
private struct ChatScheduledState: View {
    var item: ChatScheduledMessage
    var size: CGFloat
    var body: some View {
        switch item.state {
        case "waiting":
            Text("Waiting").font(.system(size: size, weight: .medium)).foregroundStyle(Semantic.contextWarn).fixedSize()
                .help(item.reason)
        case "failed":
            Label("Failed", systemImage: "exclamationmark.triangle.fill").font(.system(size: size, weight: .medium))
                .foregroundStyle(Semantic.approvalYolo).fixedSize().help(item.reason)
        default: EmptyView()
        }
    }
}
