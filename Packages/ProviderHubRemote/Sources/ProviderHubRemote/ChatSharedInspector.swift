import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Recorded patch totals first, then a preview and per-file diffs on demand.
struct ChatSharedTurnChanges<Action: View>: View {
    var changes: ChatTurnChanges
    var scale: CGFloat = 1
    var ink: Color = .primary
    var secondary: Color = .secondary
    var hairline: Color
    var fill: Color
    var rim: Color
    var disclosure: Binding<Bool>? = nil
    @ViewBuilder var action: (String) -> Action
    @State private var localDisclosure = false
    @State private var showAll = false
    @State private var expanded = Set<String>()
    var body: some View {
        let open = disclosure ?? $localDisclosure
        let files = open.wrappedValue ? (showAll ? changes.files : Array(changes.files.prefix(6))) : []
        VStack(alignment: .leading, spacing: 0) {
            Button { open.wrappedValue.toggle() } label: {
                HStack(spacing: 7 * scale) {
                    Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9 * scale, weight: .semibold)).foregroundStyle(secondary)
                    Text(changes.files.count == 1 ? "1 file changed" : "\(changes.files.count) files changed")
                        .font(.system(size: 12 * scale, weight: .medium))
                    Spacer(minLength: 0)
                    stats(changes.added, changes.removed)
                }.padding(.horizontal, 10).padding(.vertical, 7 * scale).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
                .accessibilityHint("Show or hide recorded patches from this turn")
                .help("Recorded patches from this turn. The Changes inspector shows the current workspace.")
            ForEach(files) { file in
                Rectangle().fill(hairline).frame(height: 1)
                Button { if expanded.contains(file.path) { expanded.remove(file.path) } else { expanded.insert(file.path) } } label: {
                    HStack(spacing: 6 * scale) {
                        Text((file.path as NSString).lastPathComponent).font(.system(size: 11.5 * scale, weight: .medium, design: .monospaced)).lineLimit(1).layoutPriority(1)
                        Text((file.path as NSString).deletingLastPathComponent).font(.system(size: 11 * scale, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 6)
                        Text(file.members.joined(separator: ", ")).font(.system(size: 11 * scale)).foregroundStyle(secondary).lineLimit(1)
                        stats(file.added, file.removed)
                        Image(systemName: "chevron.right").font(.system(size: 8.5 * scale, weight: .semibold)).rotationEffect(.degrees(expanded.contains(file.path) ? 90 : 0)).foregroundStyle(secondary)
                    }.padding(.horizontal, 10).padding(.vertical, 5 * scale).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(file.path + ", changed by " + file.members.joined(separator: ", "))
                if expanded.contains(file.path) {
                    VStack(alignment: .leading, spacing: 6 * scale) {
                        if file.diff.isEmpty {
                            Text("No textual diff was recorded for this file.").font(.system(size: 11.5 * scale)).foregroundStyle(secondary)
                                .padding(.horizontal, 10)
                        } else { patch(file.diff) }
                        action(file.path).padding(.horizontal, 10)
                    }.padding(.vertical, 8 * scale)
                }
            }
            if open.wrappedValue && changes.files.count > files.count {
                Rectangle().fill(hairline).frame(height: 1)
                Button("Show \(changes.files.count - files.count) more") { showAll = true }.buttonStyle(.plain).font(.system(size: 11.5 * scale)).foregroundStyle(secondary).padding(.horizontal, 10).padding(.vertical, 6 * scale)
            }
        }.foregroundStyle(ink)
            .background(RoundedRectangle(cornerRadius: 10 * scale, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 10 * scale, style: .continuous).strokeBorder(rim, lineWidth: 0.5))
    }
    /// A file's diff from edge to edge of the table, its added and removed
    /// lines banded as in the inspector's Changes. A diff that fits scrolls
    /// nowhere; a longer line scrolls sideways. Git ends a diff with a
    /// newline, which would draw as a blank last line.
    private func patch(_ diff: String) -> some View {
        let text = diff.hasSuffix("\n") ? String(diff.dropLast()) : diff
        let lines = ChatSharedPatchText(text: text, size: 11 * scale, ink: ink, secondaryInk: secondary, palette: true)
            .fixedSize(horizontal: true, vertical: true).padding(.horizontal, 10)
        return ViewThatFits(in: .horizontal) {
            lines.frame(maxWidth: .infinity, alignment: .leading).background(ChatSharedPatchBands(text: text))
            ScrollView(.horizontal) { lines.background(ChatSharedPatchBands(text: text)) }
        }
    }
    @ViewBuilder private func stats(_ added: Int, _ removed: Int) -> some View {
        if added + removed > 0 {
            HStack(spacing: 3) { Text("+\(added)").foregroundStyle(ChatSharedPatchText.added); Text("−\(removed)").foregroundStyle(ChatSharedPatchText.removed) }
                .font(.system(size: 11 * scale, design: .monospaced)).fixedSize()
        }
    }
}

struct ChatSharedBlackboardPost<Mark: View>: View {
    var author: String
    var key: String
    var text: String
    var category: String
    var quote: String = ""
    var quoteAuthor: String = ""
    var updated: Date?
    var accent: Color
    var ink: Color
    var secondary: Color
    var fill: Color
    var rim: Color
    @ViewBuilder var mark: () -> Mark
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                HStack(spacing: 3) { mark(); Text(author).lineLimit(1) }.font(.system(size: 10.5, weight: .medium)).foregroundStyle(accent)
                Text(key).font(.system(size: 11, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(category == "do-not-repeat" ? "Do not repeat" : category.capitalized).font(.system(size: 9.5, weight: .medium)).foregroundStyle(tint).fixedSize()
            }
            Text(text).font(.system(size: 11.5)).lineLimit(expanded ? nil : 3).fixedSize(horizontal: false, vertical: true)
            if !quote.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1).fill(rim).frame(width: 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(quoteAuthor).font(.system(size: 10)); Text(quote).font(.system(size: 10.5)).lineLimit(expanded ? nil : 2)
                    }.foregroundStyle(secondary)
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let updated { Text(updated.formatted(.relative(presentation: .named))).font(.system(size: 9.5)).foregroundStyle(secondary) }
                Spacer()
                if text.count > 160 || text.contains("\n") { Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 8.5)).foregroundStyle(secondary) }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(ink)
            .chatSharedCard(fill: fill, rim: rim)
            .contentShape(Rectangle()).onTapGesture { withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() } }
            .accessibilityElement(children: .combine).accessibilityHint("Tap to expand or collapse")
    }
    private var tint: Color {
        switch category { case "decision": return .blue; case "fact": return .green; case "risk": return .orange; case "do-not-repeat": return .red; default: return secondary }
    }
}

/// Blackboard files and links in the Mac and iPhone inspectors. They stay on
/// one row while every tile fits; past that they fill two rows column by
/// column and scroll sideways, so twice as many show before scrolling and a
/// lone file never leaves an empty second row. Tiles keep their own size.
struct ChatSharedBlackboardTiles<Item, ID: Hashable, Tile: View>: View {
    var items: [Item]
    var id: KeyPath<Item, ID>
    var spacing: CGFloat = 8
    @ViewBuilder var tile: (Item) -> Tile
    var body: some View {
        let shown = Array(items.prefix(ChatSharedBlackboardTileLayout.limit))
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: spacing) { ForEach(shown, id: id) { tile($0) } }.padding(.vertical, 2)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(ChatSharedBlackboardTileLayout.columns(shown), id: \.startIndex) { column in
                        VStack(alignment: .leading, spacing: spacing) { ForEach(column, id: id) { tile($0) } }
                    }
                }.padding(.vertical, 2)
            }
        }
    }
}

enum ChatSharedBlackboardTileLayout {
    /// Tiles an inspector lists before "Show all": sixteen columns of two.
    static let limit = 32
    static let rows = 2
    /// Top to bottom, then left to right.
    static func columns<Item>(_ items: [Item]) -> [ArraySlice<Item>] {
        stride(from: 0, to: items.count, by: rows).map { items[$0..<min($0 + rows, items.count)] }
    }
}

/// The running mark wherever a chat, a Team member or a process works: a
/// small arc turning in the provider's accent, which the system spinner
/// cannot wear on macOS. Reduce Motion gets the arc at rest. It has no track:
/// a context ring is a track with an arc in the same accent, and a still
/// spinner must not read as one.
struct ChatSharedSpinner: View {
    var accent: Color
    var size: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatAnimationsActive) private var animationsActive
    @State private var turning = false
    var body: some View {
        let line = max(1.5, size / 7)
        Circle().trim(from: 0, to: 0.7).stroke(accent, style: StrokeStyle(lineWidth: line, lineCap: .round))
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(turning ? .linear(duration: 0.8).repeatForever(autoreverses: false) : nil, value: turning)
            .padding(line / 2).frame(width: size, height: size)
            .onChange(of: animationsActive && !reduceMotion, initial: true) { _, animate in turning = animate }
            .accessibilityLabel("Working")
    }
}

/// A state capsule for a Team member or a background process. The label stays
/// in ink so it reads on a light window; the tone tints the capsule and its
/// mark. A quiet chip is a resting state: a fainter tint, the label secondary.
struct ChatSharedStatusChip: View {
    enum Mark { case none, spinner, dot, check, hand, warning }
    var label: String
    var mark: Mark = .none
    var tone: Color?
    var quiet = false
    var ink: Color = .primary
    var secondary: Color = .secondary
    var body: some View {
        let tinted = tone != nil && !quiet
        let colour = tone ?? secondary
        HStack(spacing: 4) {
            switch mark {
            case .none: EmptyView()
            case .spinner: ChatSharedSpinner(accent: colour, size: 9).accessibilityHidden(true)
            case .dot: Circle().fill(colour).frame(width: 6, height: 6)
            case .check: Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(colour)
            case .hand: Image(systemName: "hand.raised.fill").font(.system(size: 8.5)).foregroundStyle(colour)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8.5)).foregroundStyle(colour)
            }
            Text(label).font(.system(size: 10.5, weight: .medium)).monospacedDigit().foregroundStyle(tinted ? ink : secondary)
        }
        .lineLimit(1).fixedSize().padding(.horizontal, 7).frame(height: 18)
        .background(Capsule().fill(colour.opacity(tinted ? 0.18 : 0.12)))
        .accessibilityElement(children: .ignore).accessibilityLabel(label)
    }
}

extension View {
    /// The inspectors' card: radius 10, a tonal fill and a hairline rim. A
    /// card whose subject is working passes its accent, which takes the rim.
    func chatSharedCard(fill: Color, rim: Color, working: Color? = nil) -> some View {
        background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(working?.opacity(0.35) ?? rim, lineWidth: working == nil ? 0.5 : 1))
    }
}

private extension Color {
    /// An entry of the code palette every surface shares (ChatCodeHighlight).
    static func chatCode(_ kind: ChatCodeHighlight.Kind, dark: Bool) -> Color {
        let value = ChatCodeHighlight.colour(kind, dark: dark)
        return Color(.sRGB, red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255,
                     blue: Double(value & 255) / 255, opacity: 1)
    }
}

/// Canonical patch renderer for Mac and iOS. Selection copies plain diff text.
struct ChatSharedPatchText: View {
    var text: String
    var onDark = false
    var size: CGFloat = 11.5
    var ink: Color = .primary
    var secondaryInk: Color = .secondary
    /// The code palette in place of system green and red, for a diff on a
    /// code well with `ChatSharedPatchBands` behind it.
    var palette = false
    @Environment(\.colorScheme) private var scheme
    static let lineLimit = 600

    enum Line { case added, removed, meta, plain }

    static var added: Color {
        #if os(iOS)
        return Color(uiColor: .systemGreen)
        #else
        return Color(nsColor: .systemGreen)
        #endif
    }
    static var removed: Color {
        #if os(iOS)
        return Color(uiColor: .systemRed)
        #else
        return Color(nsColor: .systemRed)
        #endif
    }
    /// Each drawn line's kind, in order; every line is plain unless the text is a patch.
    static func lines(_ text: String) -> [Line] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let patch = lines.contains { $0.hasPrefix("@@") || $0.hasPrefix("+++ ") || $0.hasPrefix("--- ") || $0.hasPrefix("*** ") }
        return lines.prefix(lineLimit).map { line in
            if !patch { return .plain }
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") || line.hasPrefix("*** ") { return .meta }
            return line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : .plain
        } + (lines.count > lineLimit ? [.meta] : [])
    }
    var body: some View {
        Text(palette ? attributed(dark: scheme == .dark) : attributed).font(.system(size: size, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    var attributed: AttributedString { attributed(dark: nil) }
    private func attributed(dark: Bool?) -> AttributedString {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kinds = Self.lines(text)
        var result = AttributedString()
        for (index, line) in lines.prefix(Self.lineLimit).enumerated() {
            var piece = AttributedString(String(line))
            piece.foregroundColor = color(kinds[index], dark: dark)
            result.append(piece)
            if index < lines.count - 1 { result.append(AttributedString("\n")) }
        }
        if lines.count > Self.lineLimit {
            var more = AttributedString("… \(lines.count - Self.lineLimit) more lines")
            more.foregroundColor = color(.meta, dark: dark); result.append(more)
        }
        return result
    }
    private func color(_ line: Line, dark: Bool?) -> Color {
        switch line {
        case .added: return dark.map { .chatCode(.added, dark: $0) } ?? Self.added
        case .removed: return dark.map { .chatCode(.removed, dark: $0) } ?? Self.removed
        case .meta: return dark.map { .chatCode(.meta, dark: $0) } ?? (onDark ? .white.opacity(0.5) : secondaryInk)
        case .plain: return onDark ? .white.opacity(0.88) : ink
        }
    }
}

/// Faint green and red behind a patch's added and removed lines. It goes
/// behind one `ChatSharedPatchText` of the same text, with no vertical padding
/// between them, so the selection still spans the whole diff.
struct ChatSharedPatchBands: View {
    var text: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let lines = ChatSharedPatchText.lines(text)
        let dark = scheme == .dark
        Canvas { context, size in
            guard !lines.isEmpty else { return }
            let height = size.height / CGFloat(lines.count)
            var start = 0
            // One rectangle per run of like lines: neighbours would leave a seam.
            while start < lines.count {
                var end = start + 1
                while end < lines.count, lines[end] == lines[start] { end += 1 }
                if lines[start] == .added || lines[start] == .removed {
                    let tint = Color.chatCode(lines[start] == .added ? .added : .removed, dark: dark)
                    context.fill(Path(CGRect(x: 0, y: CGFloat(start) * height, width: size.width, height: CGFloat(end - start) * height)),
                                 with: .color(tint.opacity(dark ? 0.14 : 0.10)))
                }
                start = end
            }
        }.accessibilityHidden(true)
    }
}

/// `+12 −7` for a changed file or a commit, in digits that line up down a
/// list. A side with nothing to count goes quiet.
struct ChatSharedLineCounts: View {
    var added: Int
    var deleted: Int
    var secondary: Color = .secondary
    var body: some View {
        HStack(spacing: 4) {
            DigitOdometer(value: added, sign: "+", size: 11, color: added > 0 ? ChatSharedPatchText.added : secondary.opacity(0.6))
            DigitOdometer(value: deleted, sign: "−", size: 11, color: deleted > 0 ? ChatSharedPatchText.removed : secondary.opacity(0.6))
        }.fixedSize()
            .accessibilityElement(children: .ignore).accessibilityLabel("\(added) added, \(deleted) removed")
    }
}

/// One changed file: a status letter, its name, then its folder, the line
/// counts, and the diff on a code well when opened.
struct ChatSharedDiffDisclosure<Author: View>: View {
    var path: String
    var oldPath: String?
    /// Git's status letter (M, A, D, R, and ? for a new untracked file).
    /// Without one only a rename, which `oldPath` implies, is marked.
    var status = ""
    var added: Int
    var deleted: Int
    var binary: Bool
    var diff: String
    var ink: Color = .primary
    var secondary: Color = .secondary
    var fill: Color = Color.primary.opacity(0.06)
    var rim: Color = Color.primary.opacity(0.1)
    @Binding var expanded: Bool
    @ViewBuilder var author: () -> Author
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var wellWidth: CGFloat = 0

    private var letter: String {
        let value = status.isEmpty && oldPath != nil ? "R" : status
        return value == "?" ? "A" : String(value.prefix(1))
    }
    private var change: String {
        switch status.isEmpty && oldPath != nil ? "R" : status.prefix(1) {
        case "A": return "Added"
        case "?": return "New file"
        case "D": return "Deleted"
        case "R": return "Renamed"
        case "C": return "Copied"
        case "T": return "Type changed"
        case "U": return "Unmerged"
        case "M": return "Modified"
        default: return ""
        }
    }
    private var tone: Color {
        switch letter {
        case "A": return .chatCode(.added, dark: scheme == .dark)
        case "D", "U": return .chatCode(.removed, dark: scheme == .dark)
        default: return secondary
        }
    }
    var body: some View {
        let summary = [path, change, binary ? "binary" : "\(added) added, \(deleted) removed"].filter { !$0.isEmpty }.joined(separator: ", ")
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() } } label: { row }
                .buttonStyle(.plain).onHover { hovering = $0 }
                .help((oldPath.map { $0 + " → " + path } ?? path) + (change.isEmpty ? "" : " · " + change))
                .accessibilityLabel(summary).accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                if binary { Text("Binary file").font(.system(size: 11)).foregroundStyle(secondary).padding(.bottom, 2) }
                else { well }
            }
        }
    }
    private var row: some View {
        let folder = (path as NSString).deletingLastPathComponent
        return HStack(spacing: 6) {
            if !letter.isEmpty {
                Text(letter).font(.system(size: 9, weight: .bold, design: .rounded)).foregroundStyle(tone)
                    .frame(width: 15, height: 15)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(tone.opacity(0.16)))
            }
            Text((path as NSString).lastPathComponent).font(.system(size: 12, weight: .semibold)).foregroundStyle(ink)
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            // The whole folder path, else its last folder, else nothing: never a clipped stub.
            ViewThatFits(in: .horizontal) {
                Text(folder)
                if folder.contains("/") { Text("…/" + (folder as NSString).lastPathComponent) }
                Color.clear.frame(width: 0, height: 0)
            }.font(.system(size: 11)).foregroundStyle(secondary).lineLimit(1)
            author()
            Spacer(minLength: 4)
            if binary { Text("Binary").font(.system(size: 11)).foregroundStyle(secondary).fixedSize() }
            else { ChatSharedLineCounts(added: added, deleted: deleted, secondary: secondary) }
            Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(secondary)
                .rotationEffect(.degrees(expanded ? 90 : 0)).opacity(hovering || expanded ? 1 : 0.5)
        }.contentShape(Rectangle())
    }
    /// The bands reach the well's far edge even when every line is short, so
    /// the content is at least as wide as the well it scrolls in. Git ends a
    /// diff with a newline, which would draw as a blank last line.
    private var well: some View {
        let patch = diff.hasSuffix("\n") ? String(diff.dropLast()) : diff
        return ScrollView([.horizontal, .vertical]) {
            ChatSharedPatchText(text: patch, size: 11, ink: ink, secondaryInk: secondary, palette: true)
                .fixedSize(horizontal: true, vertical: true).padding(.horizontal, 10)
                .frame(minWidth: wellWidth, alignment: .leading)
                .background(ChatSharedPatchBands(text: patch))
                .padding(.vertical, 8)
        }
        .frame(maxHeight: 300)
        .background(GeometryReader { proxy in
            Color.clear.onAppear { wellWidth = proxy.size.width }.onChange(of: proxy.size.width) { _, width in wellWidth = width }
        })
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(rim, lineWidth: 0.5))
    }
}

struct ChatSharedMemberControl: View {
    var name: String
    var start: Bool
    var disabled = false
    var action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: start ? "play.circle" : "stop.circle").font(.system(size: 13))
            #if os(iOS)
                .frame(minWidth: 32, minHeight: 32).contentShape(Rectangle())
            #endif
        }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(disabled)
            .help(start ? "Start another contribution with the current Team context" : "Stop this member’s current run")
            .accessibilityLabel((start ? "Start " : "Stop ") + name)
    }
}

/// One Team member as a card: mark, name and state on the first line, then
/// the model, what the member is for and about to do, and its context window.
struct ChatSharedMemberRow<Mark: View>: View {
    var name: String
    var model: String
    var status: String
    var responsibility: String
    var nextStep: String
    var failure: String
    var waitReason: String
    var pendingLabel: String?
    var pending: Bool
    /// The pending edit takes this member off the Team.
    var removing = false
    var used: Int?
    var limit: Int?
    var canControl: Bool
    var stoppedByUser = false
    var needsInput = false
    var accent: Color
    var fill: Color
    var ink: Color = .primary
    var secondary: Color = .secondary
    var rim: Color = Color.primary.opacity(0.1)
    /// Context pressure from 80% and from 95%; also a member waiting on the
    /// user and one that failed.
    var warn: Color = .orange
    var critical: Color = ChatSharedPatchText.removed
    /// False when the caller draws the card, to keep more rows inside it.
    var framed = true
    var control: (Bool) -> Void
    @ViewBuilder var mark: () -> Mark

    private var working: Bool { status == "working" && !pending && !stoppedByUser }
    /// How much of a next step or a wait reason shows. A pointer can hover a
    /// clipped line for the rest; a finger cannot, so a phone shows it whole.
    private static var stepLines: Int? {
        #if os(iOS)
        return nil
        #else
        return 2
        #endif
    }
    private var chip: ChatSharedStatusChip {
        func state(_ label: String, _ mark: ChatSharedStatusChip.Mark = .none, _ tone: Color? = nil, quiet: Bool = false) -> ChatSharedStatusChip {
            ChatSharedStatusChip(label: label, mark: mark, tone: tone, quiet: quiet, ink: ink, secondary: secondary)
        }
        if pending { return state(removing ? "Removing…" : "Applying…", .spinner) }
        switch status {
        case "working": return stoppedByUser ? state("Stopping…", .spinner) : state("Working", .spinner, accent)
        case "done": return state("Done", .check, ChatSharedPatchText.added, quiet: true)
        case "needs_input": return state("Needs input", .hand, warn)
        case "limit_reached": return state("Limit reached", .dot, warn)
        case "error": return state("Failed", .warning, critical)
        default: return state(status.replacingOccurrences(of: "_", with: " ").capitalized)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    mark()
                    Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
                    Spacer(minLength: 4)
                    chip
                    if status == "working" {
                        ChatSharedMemberControl(name: name, start: false, disabled: !canControl || stoppedByUser) { control(false) }
                    } else if ["done", "ready", "stopped", "interrupted", "error", "limit_reached"].contains(status) {
                        ChatSharedMemberControl(name: name, start: true, disabled: !canControl || needsInput || pending) { control(true) }
                    }
                }
                Text(model).font(.system(size: 11)).foregroundStyle(secondary).lineLimit(2)
                if let pendingLabel { Text("→ " + pendingLabel).font(.system(size: 11)).foregroundStyle(secondary).lineLimit(1) }
            }
            if !responsibility.isEmpty || !nextStep.isEmpty || !failure.isEmpty || !waitReason.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if !responsibility.isEmpty { Text(responsibility).font(.system(size: 12)).foregroundStyle(ink).lineLimit(3) }
                    if status == "error", !failure.isEmpty {
                        Text(failure).font(.system(size: 11.5)).foregroundStyle(critical).lineLimit(2).textSelection(.enabled).help(failure)
                    } else if !nextStep.isEmpty, status != "done" {
                        Text(nextStep).font(.system(size: 11.5)).foregroundStyle(secondary).lineLimit(Self.stepLines).textSelection(.enabled).help(nextStep)
                    }
                    if !waitReason.isEmpty, status != "done" {
                        Text(waitReason).font(.system(size: 11)).foregroundStyle(secondary).lineLimit(Self.stepLines).textSelection(.enabled).help(waitReason)
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if let used { meter(used) }
        }
        .padding(framed ? 10 : 0).frame(maxWidth: .infinity, alignment: .leading)
        .chatSharedCard(fill: framed ? fill : .clear, rim: framed ? rim : .clear, working: framed && working ? accent : nil)
    }
    /// The member's own context window: a bar that turns amber, then red, as
    /// it fills, and the count beside it.
    private func meter(_ used: Int) -> some View {
        let fraction = limit.flatMap { $0 > 0 ? min(1, max(0, Double(used) / Double($0))) : nil }
        let exact = "Context " + used.formatted() + (limit.map { " of " + $0.formatted() } ?? "") + " tokens"
        return HStack(spacing: 8) {
            if let fraction {
                GeometryReader { geometry in
                    Capsule().fill(secondary.opacity(0.18)).overlay(alignment: .leading) {
                        Capsule().fill(fraction >= 0.95 ? critical : fraction >= 0.8 ? warn : accent)
                            .frame(width: max(3, geometry.size.width * fraction))
                    }
                }.frame(height: 3)
            }
            Text(Self.tokens(used) + (limit.map { " / " + Self.tokens($0) } ?? " tokens"))
                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(secondary).fixedSize()
            if fraction == nil { Spacer(minLength: 0) }
        }
        .help(exact).accessibilityElement(children: .ignore).accessibilityLabel(exact)
    }
    /// 172,900 as "172.9K", 950,000 as "950K", 1,000,000 as "1M".
    static func tokens(_ count: Int) -> String {
        func short(_ value: Double) -> String {
            let text = String(format: "%.1f", value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
        if count >= 999_950 { return short(Double(count) / 1_000_000) + "M" }
        if count >= 1_000 { return short(Double(count) / 1_000) + "K" }
        return String(count)
    }
}

struct ChatSharedInspectorTabs: View {
    struct Item: Identifiable { var id: String; var label: String; var title: String; var icon: String; var count = 0 }
    var items: [Item]
    var selected: String
    var accent: Color
    var choose: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: String?
    var body: some View {
        ViewThatFits(in: .horizontal) { bar(compact: false); bar(compact: true); bar(compact: true, iconsOnly: true) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.top, 6)
    }
    private func bar(compact: Bool, iconsOnly: Bool = false) -> some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let active = item.id == selected
                Button { choose(item.id) } label: {
                    VStack(spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: item.icon).frame(width: 18)
                            if !iconsOnly, active || !compact { Text(item.label) }
                            if item.count > 0 {
                                Text("\(item.count)").font(.system(size: 9.5, weight: .semibold)).monospacedDigit()
                                    .foregroundStyle(accent).padding(.horizontal, 4.5).padding(.vertical, 1).background(accent.opacity(0.14), in: Capsule())
                            }
                        }
                        .font(.system(size: 11.5, weight: active ? .medium : .regular)).lineLimit(1).fixedSize()
                        .padding(.horizontal, iconsOnly ? 4 : 8).frame(maxWidth: .infinity, minHeight: 28)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(hovered == item.id && !active ? 0.06 : 0)))
                        Capsule().fill(active ? accent : .clear).frame(height: 2).padding(.horizontal, 8)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(active ? .primary : .secondary).help(item.title)
                    .onHover { over in hovered = over ? item.id : hovered == item.id ? nil : hovered }
                    .accessibilityLabel(item.title).accessibilityValue(item.count > 0 ? "\(item.count) running" : "")
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

/// One background process as a card: who started it and its state, the
/// command, and its output when opened.
struct ChatSharedProcessRow<Mark: View, Status: View, Detail: View>: View {
    var owner: String
    var command: String
    var canStop: Bool
    var stopDisabled = false
    var fill: Color = Color.primary.opacity(0.05)
    var rim: Color = Color.primary.opacity(0.1)
    @Binding var expanded: Bool
    var stop: () -> Void
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var status: () -> Status
    @ViewBuilder var detail: () -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    /// The stop control's place at the end of the first line.
    private var stopSlot: CGFloat {
        #if os(iOS)
        return 32
        #else
        return 16
        #endif
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() } } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        mark()
                        Text(owner).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        status()
                        if canStop { Color.clear.frame(width: stopSlot, height: 18) }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(command).font(.system(size: 11.5, design: .monospaced)).lineLimit(expanded ? 6 : 2).truncationMode(.middle)
                            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0)).opacity(hovering || expanded ? 1 : 0.5).frame(width: 16)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hovering = $0 }.help(command).accessibilityLabel(owner + ": " + command)
                .accessibilityHint(expanded ? "Hides output" : "Shows output")
                // Above the row's button, not inside it, and centred on its first line.
                .overlay(alignment: .topTrailing) {
                    if canStop {
                        ChatSharedMemberControl(name: command, start: false, disabled: stopDisabled, action: stop)
                            .frame(width: stopSlot, height: 18)
                    }
                }
            if expanded { detail() }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .chatSharedCard(fill: fill, rim: rim)
    }
}

/// A to-do checklist, in both inspectors and in a to-do tool's transcript row:
/// finished items quiet and struck through, the one in progress in the
/// lane's accent.
struct ChatSharedTodoChecklist: View {
    var items: [ChatTodoItem]
    var scale: CGFloat = 1
    var accent: Color
    var ink: Color = .primary
    var secondary: Color = .secondary
    var body: some View {
        VStack(alignment: .leading, spacing: 4 * scale) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6 * scale) {
                    Image(systemName: Self.symbol(item.status)).font(.system(size: 10.5 * scale))
                        .foregroundStyle(item.status == .inProgress ? accent : secondary).frame(width: 13 * scale)
                    Text(item.content)
                        .font(.system(size: 11.5 * scale, weight: item.status == .inProgress ? .medium : .regular))
                        .strikethrough(item.status == .completed, color: secondary)
                        .foregroundStyle(item.status == .completed ? secondary : ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !item.owner.isEmpty {
                        Text(item.owner).font(.system(size: 10 * scale)).foregroundStyle(secondary).lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine).accessibilityLabel(Self.label(item))
            }
        }
    }
    static func symbol(_ status: ChatTodoItem.Status) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .inProgress: return "circle.lefthalf.filled"
        case .pending: return "circle"
        }
    }
    static func label(_ item: ChatTodoItem) -> String {
        let state: String
        switch item.status { case .completed: state = "Done"; case .inProgress: state = "In progress"; case .pending: state = "To do" }
        return state + ": " + item.content + (item.owner.isEmpty ? "" : ", " + item.owner)
    }
}

/// One lane's to-do list: who keeps it, its progress and its checklist. A long
/// list opens at the last finished item, so the one in progress is in view,
/// and expands in place. Counts come from the caller: a phone's list may be
/// shortened in transit while the Mac's counts stay exact.
struct ChatSharedTodoLane<Mark: View>: View {
    var title: String
    var items: [ChatTodoItem]
    var done: Int
    var total: Int
    var limit = 6
    var accent: Color
    var ink: Color = .primary
    var secondary: Color = .secondary
    var fill: Color
    var rim: Color = Color.primary.opacity(0.1)
    @ViewBuilder var mark: () -> Mark
    @State private var expanded = false
    private var shown: [ChatTodoItem] {
        guard !expanded, items.count > limit else { return items }
        let next = items.firstIndex { $0.status != .completed } ?? items.count
        let start = min(max(0, next - 1), items.count - limit)
        return Array(items[start..<start + limit])
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    mark()
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(done)/\(total)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(secondary)
                        .accessibilityLabel("\(done) of \(total) done")
                }
                GeometryReader { geometry in
                    Capsule().fill(secondary.opacity(0.18))
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent).frame(width: total > 0 ? geometry.size.width * CGFloat(done) / CGFloat(total) : 0)
                        }
                }.frame(height: 2).accessibilityHidden(true)
            }
            if items.isEmpty {
                Text("No to-dos yet.").font(.system(size: 11.5)).foregroundStyle(secondary)
            } else {
                ChatSharedTodoChecklist(items: shown, accent: accent, ink: ink, secondary: secondary)
                if items.count > limit {
                    Button(expanded ? "Show less" : "Show all \(items.count)") { expanded.toggle() }
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(secondary)
                }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .chatSharedCard(fill: fill, rim: rim)
    }
}
