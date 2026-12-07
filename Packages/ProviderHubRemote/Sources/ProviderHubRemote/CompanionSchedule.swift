import SwiftUI

// Scheduled messages on the companion: the composer's clock, the line docked
// above the composer, the sheet both open (Send later and the list), the
// chat list's clock and the meta line under a delivered message. The Mac's
// Chat Host owns the bank and delivers it (docs/chat-host.md, "Scheduled
// messages"); this file only shows it and sends the four actions.

extension CompanionModel {
    /// The Mac banks messages for later from companion extension 6.
    var scheduleAvailable: Bool { (store.controls["extensionVersion"]?.int ?? 0) >= 6 }
    /// The selected chat's banked messages in delivery order, as the Mac's
    /// `scheduled` panel lists them.
    var scheduled: [RemoteValue] { selectionBound ? store.controls["scheduled"]?.rows ?? [] : [] }

    /// Banks the draft (text, tags and files) to go at `date` exactly as Send
    /// would send it then, and clears the composer once the Mac has it. A
    /// refusal keeps the draft; the reason comes back to show.
    @MainActor func scheduleDraft(at date: Date) async -> String? {
        guard let chat = selectedChatID, !attachmentSending else { return nil }
        let text = draft, files = attachmentDrafts[chat] ?? []
        // Tags resolve against the roster the person addressed, as Send's do.
        let chips = mentionChips(in: text)
        // Held like a send with files, so the draft cannot also go by Send meanwhile.
        attachmentSending = true
        defer { attachmentSending = false; uploadProgress = "" }
        do {
            var arguments: [String: RemoteValue] = ["text": .string(text), "due": .number(date.timeIntervalSince1970)]
            var uploads: [RemoteValue] = []
            for file in files { uploads.append(.string(try await upload(file, chat: chat))) }
            if !uploads.isEmpty { arguments["uploads"] = .array(uploads) }
            if !chips.isEmpty {
                arguments["mentions"] = .array(chips.map { chip in
                    .object(["id": .string(chip.id), "name": .string(chip.name), "route": .string(chip.route),
                             "start": .number(Double(chip.start)), "length": .number(Double(chip.length))])
                })
            }
            _ = try await performControl("remote_schedule", arguments, chat: chat)
            let banked = Set(files.map(\.id))
            attachmentDrafts[chat]?.removeAll { banked.contains($0.id) }
            if selectedChatID == chat && draft == text { draft = "" }
            return nil
        } catch { return error.localizedDescription }
    }

    /// Changes a banked message's time, sends it now or cancels it; the
    /// Mac's refusal comes back to show.
    @MainActor func scheduledAction(_ action: String, _ item: RemoteValue, due: Date? = nil) async -> String? {
        var arguments: [String: RemoteValue] = ["scheduled": item["id"]]
        if let due { arguments["due"] = .number(due.timeIntervalSince1970) }
        do { _ = try await performControl(action, arguments); return nil }
        catch { return error.localizedDescription }
    }

    /// Puts a banked message back in the empty composer and cancels it. Its
    /// files stay on the Mac, so only a message without any comes back, and
    /// only a whole one: the panel may have cut a long text short.
    func editable(_ item: RemoteValue) -> Bool {
        !hasDraft && item["attachments"].rows.isEmpty && !item["truncated"].flag
    }
    @MainActor func editScheduled(_ item: RemoteValue) async -> String? {
        guard editable(item) else { return nil }
        let text = item["text"].text
        draft = text
        guard let refusal = await scheduledAction("schedule_cancel", item) else { return nil }
        // Still banked (or already sent): the composer must not hold a second copy.
        if draft == text { draft = "" }
        return refusal
    }
}

/// The composer's clock, beside send. With a draft it opens Send later; while
/// messages are banked it takes the chat's accent and their count, and opens
/// the list.
struct CompanionScheduleButton: View {
    @ObservedObject var model: CompanionModel
    var accent: Color
    var open: () -> Void

    var body: some View {
        let count = model.scheduled.count
        let enabled = model.isConnected && (model.hasDraft || count > 0)
        Button(action: open) {
            HStack(spacing: 2) {
                Image(systemName: "clock").font(.system(size: 15, weight: .medium))
                if count > 0 { Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit() }
            }
            .foregroundStyle(count > 0 ? accent : CompanionTheme.secondary)
            .frame(minWidth: 30, minHeight: 38).padding(.horizontal, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain).companionHover()
        .disabled(!enabled).opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(model.hasDraft ? "Send later" : "Scheduled messages")
        .accessibilityValue(count > 0 ? "\(count) scheduled" : "")
    }
}

/// What is banked, as one slim line over the composer: the message's time and
/// opening words with a control to cancel it, or how many wait and when the
/// next goes. A tap opens the list.
struct CompanionScheduledLine: View {
    @ObservedObject var model: CompanionModel
    var accent: Color
    var open: () -> Void

    var body: some View {
        let items = model.scheduled
        let next = items.first { $0["state"].text != "failed" }
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 6) {
                    Image(systemName: items.count == 1 && items.first.map(CompanionScheduledRow.waitsOnWork) == true ? "hourglass" : "clock")
                        .font(.footnote.weight(.medium)).foregroundStyle(accent)
                    if items.count == 1, let item = items.first {
                        Text(CompanionScheduledRow.time(item)).font(.footnote.weight(.medium)).fixedSize()
                        CompanionScheduledState(item: item)
                        Text(CompanionScheduledRow.firstLine(item)).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                    } else {
                        Text("\(items.count) scheduled").font(.footnote.weight(.medium)).fixedSize()
                        if let next {
                            Text("· next " + CompanionScheduledRow.time(next)).font(.footnote).foregroundStyle(CompanionTheme.secondary).lineLimit(1)
                        }
                        let failed = items.filter { $0["state"].text == "failed" }.count
                        if failed > 0 {
                            Label("\(failed) failed", systemImage: "exclamationmark.triangle.fill").font(.caption)
                                .foregroundStyle(CompanionTheme.yolo).fixedSize()
                        }
                    }
                    Spacer(minLength: 0)
                }.frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(items.count == 1 ? "Scheduled message" : "\(items.count) scheduled messages")
            .accessibilityValue(next.map { "Next " + CompanionScheduledRow.time($0) } ?? "")
            .accessibilityHint("Shows the list")
            if items.count == 1, let item = items.first {
                Button {
                    Task { @MainActor in
                        if let refusal = await model.scheduledAction("schedule_cancel", item) { model.composeNotice = refusal }
                    }
                } label: {
                    Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(CompanionTheme.secondary)
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).companionHover().accessibilityLabel("Cancel scheduled message")
            }
        }.padding(.leading, 6)
    }
}

/// The sheet behind the clock and the docked line: Send later while there is
/// a draft to bank, then each banked message and what can be done with it.
/// Changing a message's time uses the same choices in place of Send later.
struct CompanionScheduleSheet: View {
    @ObservedObject var model: CompanionModel
    var accent: Color
    @Environment(\.dismiss) private var dismiss
    /// The banked message whose time is being changed.
    @State private var changing: String?
    @State private var date = Date().addingTimeInterval(60 * 60)
    @State private var working = false
    @State private var notice = ""

    var body: some View {
        let items = model.scheduled
        let changed = items.first { $0["id"].text == changing }
        NavigationStack {
            List {
                if let changed {
                    times(heading: CompanionScheduledRow.firstLine(changed), action: "Change time") { due in
                        let refusal = await model.scheduledAction("schedule_edit", changed, due: due)
                        if refusal == nil { changing = nil }
                        return refusal
                    }
                } else if model.hasDraft {
                    times(action: "Schedule") { due in
                        let refusal = await model.scheduleDraft(at: due)
                        if refusal == nil { dismiss() }
                        return refusal
                    }
                }
                if changed == nil, !items.isEmpty {
                    Section("Scheduled") {
                        ForEach(items, id: \.self) { item in
                            CompanionScheduledRow(item: item, accent: accent, editable: model.editable(item), enabled: !working,
                                change: { changing = item["id"].text; date = max(Date(timeIntervalSince1970: item["due"].number ?? 0), Date().addingTimeInterval(60 * 60)) },
                                sendNow: { run { await model.scheduledAction("schedule_send", item) } },
                                edit: {
                                    // The sheet closes onto the composer, so a refusal shows there.
                                    Task { @MainActor in if let refusal = await model.editScheduled(item) { model.composeNotice = refusal } }
                                    dismiss()
                                },
                                cancel: { run { await model.scheduledAction("schedule_cancel", item) } })
                        }
                    }
                }
                if !notice.isEmpty {
                    Section { Text(notice).font(.footnote).foregroundStyle(CompanionTheme.yolo).textSelection(.enabled) }
                }
            }
            .navigationTitle(changed != nil ? "Change time" : model.hasDraft ? "Send later" : "Scheduled").companionInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if changed != nil { Button("Back") { changing = nil; notice = "" } }
                    else { Button(model.hasDraft ? "Cancel" : "Done") { dismiss() } }
                }
            }
        }
        // Opaque, as the inspector's sheet is: the transcript must not read through a list of messages.
        .presentationBackground(CompanionTheme.surface)
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .onChange(of: items.map { $0["id"].text }) { _, ids in
            if let changing, !ids.contains(changing) { self.changing = nil }
            if ids.isEmpty && !model.hasDraft { dismiss() }
        }
        .onChange(of: model.selectedChatID) { _, _ in dismiss() }
    }

    /// The quick choices with the time each gives, a date and time of the
    /// user's own, and what will happen at that time. Changing a time heads
    /// it with the message it moves.
    private func times(heading: String? = nil, action: String, commit: @escaping (Date) async -> String?) -> some View {
        Section {
            ForEach(ChatScheduleTime.choices(), id: \.title) { choice in
                Button { run { await commit(choice.date) } } label: {
                    HStack {
                        Text(choice.title).foregroundStyle(CompanionTheme.ink)
                        Spacer()
                        Text(ChatScheduleTime.label(choice.date)).foregroundStyle(CompanionTheme.secondary)
                    }.contentShape(Rectangle())
                }
                .accessibilityLabel(choice.title + ", " + ChatScheduleTime.label(choice.date))
            }
            DatePicker("Date and time", selection: $date, in: Date()...Date().addingTimeInterval(366 * 86_400))
            Button { run { await commit(date) } } label: {
                HStack {
                    Text(action).fontWeight(.semibold)
                    if working { Spacer(); ProgressView() }
                }
            }.disabled(date <= Date()).tint(accent)
        } header: { if let heading { Text(heading).lineLimit(1) } } footer: {
            Text("It arrives then exactly as if you pressed Send, as an update if a turn is running. Provider Hub has to be running on your Mac to send it; otherwise it goes at its next launch.")
        }
        .disabled(working)
    }

    /// One action at a time; a refusal stays on the sheet.
    private func run(_ action: @escaping () async -> String?) {
        working = true; notice = ""
        Task { @MainActor in
            if let refusal = await action() { notice = refusal }
            working = false
        }
    }
}

/// One banked message in the list: its time, the first two lines, why it is
/// waiting or failed, and what can be done with it.
private struct CompanionScheduledRow: View {
    var item: RemoteValue
    var accent: Color
    /// Edit puts the message back in the composer, so it needs an empty one.
    var editable: Bool
    var enabled: Bool
    var change: () -> Void
    var sendNow: () -> Void
    var edit: () -> Void
    var cancel: () -> Void

    /// Its time, or what it waits on as the Mac words it ("When Lead finishes").
    static func time(_ item: RemoteValue) -> String {
        if waitsOnWork(item) { return item["after"]["label"].text }
        return ChatScheduleTime.label(Date(timeIntervalSince1970: item["due"].number ?? 0))
    }
    /// A message that goes when work is done, not at a time, until that happens.
    static func waitsOnWork(_ item: RemoteValue) -> Bool {
        !item["after"]["label"].text.isEmpty && item["after"]["met"].number == nil
    }
    /// The message's opening words, or its files when it has no text.
    static func firstLine(_ item: RemoteValue) -> String {
        let line = item["text"].text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? item["attachments"].rows.map { $0["name"].text }.joined(separator: ", ") : line
    }

    var body: some View {
        let failed = item["state"].text == "failed"
        let files = item["attachments"].rows
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: Self.waitsOnWork(item) ? "hourglass" : "clock").font(.caption.weight(.medium)).foregroundStyle(CompanionTheme.secondary)
                Text(Self.time(item)).font(.subheadline.weight(.semibold)).lineLimit(2)
                CompanionScheduledState(item: item)
                Spacer(minLength: 0)
                if !files.isEmpty {
                    HStack(spacing: 2) { Image(systemName: "paperclip"); Text("\(files.count)") }.font(.caption).foregroundStyle(CompanionTheme.secondary)
                        .accessibilityElement(children: .ignore).accessibilityLabel(files.map { $0["name"].text }.joined(separator: ", "))
                }
            }
            Text(item["text"].text.isEmpty ? Self.firstLine(item) : item["text"].text).font(.subheadline).lineLimit(2)
            if !item["reason"].text.isEmpty {
                Text(item["reason"].text).font(.caption).foregroundStyle(failed ? CompanionTheme.yolo : CompanionTheme.secondary)
            }
            HStack(spacing: 18) {
                Button("Change time", action: change)
                Button(failed ? "Retry now" : "Send now", action: sendNow)
                if editable { Button("Edit", action: edit).accessibilityHint("Cancels it and puts it back in the composer") }
                Spacer(minLength: 0)
                Button("Cancel", role: .destructive, action: cancel).accessibilityHint("Cancels this scheduled message")
            }
            .buttonStyle(.borderless).font(.footnote.weight(.medium)).tint(accent).disabled(!enabled).padding(.top, 2)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.waitsOnWork(item) ? "Scheduled: " + Self.time(item) : "Scheduled for " + Self.time(item))
    }
}

/// A banked message that is due but held back says so; a failed one says it
/// will not go until it is changed or sent.
private struct CompanionScheduledState: View {
    var item: RemoteValue
    var body: some View {
        switch item["state"].text {
        case "waiting":
            Text("Waiting").font(.caption.weight(.medium)).foregroundStyle(.orange).fixedSize()
        case "failed":
            // Not a Label: a list row lays a Label's icon out in a column of its own.
            HStack(spacing: 3) { Image(systemName: "exclamationmark.triangle.fill"); Text("Failed") }.font(.caption.weight(.medium))
                .foregroundStyle(CompanionTheme.yolo).fixedSize()
        default: EmptyView()
        }
    }
}

/// A small clock on a chat in the list while it holds banked messages, with
/// their count once there are several.
struct CompanionScheduledMark: View {
    var chat: RemoteChat
    var body: some View {
        if let count = chat.scheduledCount, count > 0 {
            // Without a next time, the rest wait on work or failed.
            let next = chat.scheduledNext.map { " · next " + ChatScheduleTime.label(Date(timeIntervalSince1970: $0)) }
                ?? ((chat.scheduledAfter ?? 0) > 0 ? " · waiting on work" : " · failed")
            HStack(spacing: 2) {
                Image(systemName: "clock").font(.system(size: 10, weight: .medium))
                if count > 1 { Text("\(count)").monospacedDigit() }
            }
            .padding(.leading, 6).fixedSize()
            .accessibilityElement(children: .ignore).accessibilityLabel("\(count) scheduled" + next)
        }
    }
}

/// Under a message the Host delivered at a set time: when it was scheduled
/// for, and when it went if that was later. Draws nothing for an ordinary message.
struct CompanionScheduledMeta: View {
    var entry: RemoteEntry
    var size: CGFloat
    var body: some View {
        if let due = entry.scheduledFor {
            HStack(spacing: 4) {
                Image(systemName: "clock").font(.system(size: size * 0.72, weight: .medium))
                Text(ChatScheduleTime.delivered(due, sent: entry.time)).font(.system(size: size * 0.8))
            }
            .foregroundStyle(CompanionTheme.secondary).padding(.trailing, 4)
            .accessibilityElement(children: .combine)
        }
    }
}
