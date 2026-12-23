"""Drive the real Chat composer text view: file drops, input-method compositions, @Name tints and sends."""
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest

from test_chat_transcript import STUBS


CASES = r'''
import AppKit
import SwiftUI
import Combine

/// The drafts a composer binds, one per chat as ChatModel keeps them, and
/// what each send took.
final class Draft: ObservableObject {
    @Published var drafts: [String: String] = [:]
    /// The chat whose draft is shown; nil is the draft shown with no chat.
    @Published var chat: String? = "A"
    @Published var enabled = true
    /// Bumped to make SwiftUI update the composer, as a streamed reply does.
    @Published var unrelated = 0
    var measuredHeight: CGFloat = 0
    var sent: [String] = []
    var text: String {
        get { drafts[chat ?? ""] ?? "" }
        set { drafts[chat ?? ""] = newValue }
    }
}

struct Composer: View {
    @ObservedObject var draft: Draft
    let members: [ChatMentionTarget]
    let menu: ChatMentionMenu
    @State private var height: CGFloat = 22
    var body: some View {
        VStack {
            Text("\(draft.unrelated)")
            ComposerTextView(text: $draft.text, height: $height, placeholder: "Message", enabled: draft.enabled,
                             onSend: { draft.sent.append(draft.text); draft.text = "" },
                             mentions: members, mentionMenu: menu)
                .frame(width: 360, height: 60)
                .onChange(of: height, initial: true) { _, height in draft.measuredHeight = height }
        }
    }
}

@main struct Cases {
    final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        var draggingDestinationWindow: NSWindow?
        var draggingLocation = NSPoint.zero
        let draggingSourceOperationMask = NSDragOperation.copy
        let draggedImageLocation = NSPoint.zero
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        let draggingSequenceNumber = 1
        var draggingFormation = NSDraggingFormation.none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight = NSSpringLoadingHighlight.none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
            classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    @MainActor static func main() {
        var failures: [String] = []
        func check(_ yes: Bool, _ text: String) { if !yes { failures.append(text) } }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let draft = Draft(), menu = ChatMentionMenu()
        let members = [ChatMentionTarget(id: "zh", name: "中文", route: "r1", accent: .systemPurple),
                       ChatMentionTarget(id: "s", name: "Sol", route: "r2", accent: .systemOrange)]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: Composer(draft: draft, members: members, menu: menu))
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        func settle() { for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.03)); host.layoutSubtreeIfNeeded() } }
        settle()
        func composer(_ view: NSView) -> ComposerTextView.SendTextView? {
            if let text = view as? ComposerTextView.SendTextView { return text }
            return view.subviews.lazy.compactMap(composer).first
        }
        guard let text = composer(host) else { fatalError("The composer text view was not found") }
        window.makeFirstResponder(text)
        let none = NSRange(location: NSNotFound, length: 0)
        // What an input method does: commit some text, then show a composition.
        func compose(_ committed: String, _ marked: String) {
            text.insertText(committed, replacementRange: none); settle()
            text.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0), replacementRange: none)
        }
        func tinted(_ location: Int) -> Bool { text.textStorage?.attribute(.chatCodeChip, at: location, effectiveRange: nil) != nil }

        let initialHeight = draft.measuredHeight
        // An empty draft fits its frame: no scroller, nothing to scroll.
        let scroller = text.enclosingScrollView
        func fits() -> Bool { text.frame.height <= (scroller?.contentView.bounds.height ?? 0) + 0.5 }
        check(scroller?.hasVerticalScroller == false && fits() && initialHeight >= 24,
              "an empty draft showed a scroller or outgrew its frame: \(text.frame.height), measured \(initialHeight)")
        draft.text = "one short line"; settle()
        check(scroller?.hasVerticalScroller == false && fits() && draft.measuredHeight == initialHeight,
              "a one-line draft showed a scroller")
        draft.text = String(repeating: "A line of a long prompt.\n", count: 40); settle()
        let cappedHeight = draft.measuredHeight
        check(scroller?.hasVerticalScroller == true, "a draft past the ceiling had no scroller")
        draft.text = String(repeating: "A line of a long prompt.\n", count: 4096); settle()
        check(cappedHeight > initialHeight && draft.measuredHeight == cappedHeight && text.string == draft.text,
              "A large draft lost text or grew beyond the editor ceiling")
        draft.text = "short"; settle()
        check(draft.measuredHeight < cappedHeight, "The editor stayed tall after a large draft was replaced")
        check(scroller?.hasVerticalScroller == false && scroller?.contentView.bounds.origin.y == 0,
              "a short draft kept the long draft's scroller or scroll offset")

        // Finder supplies both a file URL and text. Over the editor that
        // must deliver the original file only once, even over selected text.
        draft.text = "existing draft"; settle()
        text.setSelectedRange(NSRange(location: 0, length: 8))
        var batches: [[URL]] = [], targeted: [Bool] = []
        text.onDropFiles = { batches.append($0); return true }
        text.onDropTargeted = { targeted.append($0) }
        let drag = Drag(), board = drag.draggingPasteboard
        drag.draggingDestinationWindow = window
        let file = URL(fileURLWithPath: "/tmp/Finder image #2.png")
        let finder = NSPasteboardItem()
        finder.setString(file.absoluteString, forType: .fileURL)
        finder.setString(file.path, forType: .string)
        let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 3, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = pixels.representation(using: .png, properties: [:])!
        finder.setData(png, forType: .png)
        let screenshot = NSPasteboardItem()
        screenshot.setData(png, forType: .png)
        board.writeObjects([finder, screenshot])
        check(text.registeredDraggedTypes.contains(.fileURL) && text.registeredDraggedTypes.contains(.png),
              "editor did not register attachment drop types")
        check(text.draggingEntered(drag) == .copy && text.draggingUpdated(drag) == .copy &&
              text.prepareForDragOperation(drag), "editor refused the image drag")
        check(batches.isEmpty && targeted == [true], "hover imported a file or failed to highlight")
        check(text.performDragOperation(drag), "drop failed")
        check(batches.count == 1 && batches[0].count == 2 && batches[0].first == file,
              "file URL and image representations were not handled per item")
        if let raw = batches.first?.last, raw != file {
            let bitmap = (try? Data(contentsOf: raw)).flatMap(NSBitmapImageRep.init(data:))
            check(raw.pathExtension == "png" && bitmap?.pixelsWide == 2 && bitmap?.pixelsHigh == 3,
                  "screenshot did not become a readable PNG")
            try? FileManager.default.removeItem(at: raw)
        }
        check(targeted == [true, false] && text.string == "existing draft" && draft.text == text.string &&
              text.selectedRange() == NSRange(location: 0, length: 8), "drop changed the text, selection, or hover state")
        _ = text.draggingEntered(drag)
        text.draggingEnded(drag)
        check(targeted.suffix(2) == [true, false] && batches.count == 1, "cancelled drag left the target active")
        text.isEditable = false
        check(text.draggingEntered(drag).isEmpty && !text.performDragOperation(drag) && batches.count == 1,
              "disabled editor accepted a drop")
        text.isEditable = true
        // A text-only drag still follows NSTextView's normal insertion path.
        board.clearContents()
        board.setString("dragged words", forType: .string)
        drag.draggingLocation = text.convert(NSPoint(x: 8, y: 8), to: nil)
        check(!text.draggingEntered(drag).isEmpty && text.prepareForDragOperation(drag) && text.performDragOperation(drag),
              "editor refused ordinary dragged text")
        check(text.string.contains("dragged words") && batches.count == 1, "dragged words became an attachment")
        board.releaseGlobally()

        // Exercise the Transferable used by the card around the native editor.
        func cardDrop(_ provider: NSItemProvider) -> URL? {
            var loaded: Result<ComposerFileDrop, Error>?
            _ = provider.loadTransferable(type: ComposerFileDrop.self) { result in
                Task { @MainActor in loaded = result }
            }
            let deadline = Date().addingTimeInterval(3)
            while loaded == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return try? loaded?.get().url
        }
        check(cardDrop(NSItemProvider(object: file as NSURL)) == file, "card failed to import a Finder URL")
        let imageProvider = NSItemProvider(item: png as NSData, typeIdentifier: "public.png")
        if let url = cardDrop(imageProvider) {
            check((try? Data(contentsOf: url)).flatMap(NSBitmapImageRep.init(data:))?.pixelsHigh == 3,
                  "card imported an unreadable screenshot")
            try? FileManager.default.removeItem(at: url)
        } else { check(false, "card failed to import an image-only drop") }

        draft.text = ""; settle()

        // AppKit reports no text change for a composition, yet it is in the
        // draft as soon as it shows, and an update meanwhile (a streamed
        // reply, the @ list closing) leaves it alone.
        compose("@中", "文")
        check(draft.text == "@中文", "the draft lagged a composition: \(draft.text.debugDescription)")
        draft.unrelated += 1; settle()
        check(text.string == "@中文" && text.hasMarkedText(), "an update erased the composition: \(text.string.debugDescription)")

        // ⌘Return sends what is shown, with the tag the composition completes,
        // and the cleared draft ends the composition.
        let commandReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: "\r",
                                             charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        text.keyDown(with: commandReturn); settle()
        check(draft.sent == ["@中文"], "⌘Return dropped the composition: \(draft.sent)")
        check(ChatMentions.resolve(draft.sent.first ?? "", members: members).map(\.target.id) == ["zh"], "the sent tag reaches no member")
        check(text.string.isEmpty && !text.hasMarkedText() && draft.text.isEmpty, "the sent composition stayed: \(text.string.debugDescription)")

        // A tag is tinted once the composition completing it is committed, never during it.
        compose("ask @中", "文"); settle()
        check(!tinted(5), "a tag was tinted mid-composition")
        text.unmarkText(); settle()
        check(draft.text == "ask @中文" && tinted(5), "a committed tag stayed untinted: \(draft.text.debugDescription)")

        // A draft replaced under a composition (another chat, a refused send's
        // restore) ends it, and the old text never flows back into the draft.
        compose(" and ", "x")
        draft.text = "restored"; settle()
        check(text.string == "restored" && !text.hasMarkedText() && draft.text == "restored",
              "a replaced draft kept the old composition: \(text.string.debugDescription), \(draft.text.debugDescription)")

        // Deleting the last chat mid-composition shows the draft with no chat
        // and disables the composer in one update. The composition ends with
        // the deleted chat; none of it flows into the draft now shown.
        draft.text = ""; settle()
        compose("@中", "文")
        check(draft.text == "@中文", "the draft lagged a second composition: \(draft.text.debugDescription)")
        draft.drafts["A"] = nil; draft.chat = nil; draft.enabled = false; settle()
        check(!text.isEditable && text.string.isEmpty && !text.hasMarkedText() && (draft.drafts[""] ?? "").isEmpty,
              "a deleted chat's composition reached the next draft: \(text.string.debugDescription), \(String(describing: draft.drafts[""]))")

        // Disabled mid-composition in the same chat (a lost connection), the
        // draft keeps exactly what was shown, and the @ list closes.
        draft.chat = "B"; draft.enabled = true; settle()
        window.makeFirstResponder(text)
        compose("@中", "文")
        draft.enabled = false; settle()
        check(draft.text == "@中文" && text.string == "@中文",
              "disabling lost a composition: \(text.string.debugDescription), \(draft.text.debugDescription)")
        draft.enabled = true; draft.text = ""; settle()
        window.makeFirstResponder(text)
        text.insertText("@S", replacementRange: none); settle()
        check(menu.current?.id == "s", "the @ list did not open for @S")
        // AppKit can notify selection changes inside text storage's edit
        // processing. Publishing the menu there re-enters SwiftUI layout
        // before TextKit has finished updating its character ranges.
        text.setSelectedRange(NSRange(location: 0, length: 0)); settle()
        check(menu.state == nil, "the @ list did not close when the caret moved away")
        text.textStorage!.beginEditing()
        text.setSelectedRange(NSRange(location: 2, length: 0))
        check(menu.state == nil, "selection published the @ list during a text storage edit")
        text.textStorage!.endEditing()
        settle()
        check(menu.current?.id == "s", "the deferred selection did not open the @ list")
        // Multiple notifications before the queued refresh use the latest
        // caret, rather than reopening the list for an obsolete selection.
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.setSelectedRange(NSRange(location: 2, length: 0))
        settle()
        check(menu.current?.id == "s", "a queued selection refresh used a stale caret")
        draft.enabled = false; settle()
        check(menu.state == nil, "the @ list stayed open over a disabled composer")

        // A colour code gets its swatch as it is typed, from attributes alone:
        // the draft and the send keep every character as typed. Fenced code
        // and a code running on into a word show none.
        draft.enabled = true; draft.text = ""; settle()
        window.makeFirstResponder(text)
        func swatch(_ code: String) -> NSNumber? {
            let at = (text.string as NSString).range(of: code).location
            return at == NSNotFound ? nil : text.textStorage?.attribute(.chatHexSwatch, at: at, effectiveRange: nil) as? NSNumber
        }
        func kern(_ at: Int) -> Double { (text.textStorage?.attribute(.kern, at: at, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0 }
        text.insertText("Make the rim #12121", replacementRange: none); settle()
        check(swatch("#12121") == nil, "a five-digit code has a swatch")
        text.insertText("2", replacementRange: none); settle()
        check(swatch("#121212")?.uint32Value == 0x121212, "a typed code has no swatch")
        check(kern(text.string.utf16.count - 1) == ChatHexSwatch.advance(text.font!.pointSize), "no room was kerned after the code")
        text.insertText("x", replacementRange: none); settle()
        check(swatch("#121212") == nil && kern(text.string.utf16.count - 2) == 0, "a code running into a word kept its swatch")
        text.deleteBackward(nil); settle()
        check(swatch("#121212") != nil, "deleting back to the code did not restore its swatch")
        text.insertText(", the fill #F4F4F6.\n```\n#00ff00\n```", replacementRange: none); settle()
        let typed = "Make the rim #121212, the fill #F4F4F6.\n```\n#00ff00\n```"
        let comma = (text.string as NSString).range(of: ",").location
        check(kern(comma) == 0 && text.textStorage?.attribute(.chatHexSwatch, at: comma, effectiveRange: nil) == nil,
              "text typed after a code took its room")
        check(swatch("#F4F4F6")?.uint32Value == 0xF4F4F6 && swatch("#00ff00") == nil, "fenced code took a swatch, or prose lost one")
        check(draft.text == typed && text.string == typed, "swatches changed the draft: \(draft.text.debugDescription)")
        text.keyDown(with: commandReturn); settle()
        check(draft.sent.last == typed, "the send differs from what was typed: \(String(describing: draft.sent.last))")

        if !failures.isEmpty {
            FileHandle.standardError.write(Data(failures.joined(separator: "\n").utf8))
            exit(1)
        }
        print("composer cases passed")
    }
}
'''



PANE_FOCUS_CASES = r'''
import WebKit

struct FocusBrowser: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

@main struct PaneFocusCases {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures: [String] = []
        func check(_ yes: Bool, _ message: String) { if !yes { failures.append(message) } }
        let left = Draft(), right = Draft()
        right.chat = "B"
        let leftMenu = ChatMentionMenu(), rightMenu = ChatMentionMenu()
        let browser = WKWebView()
        let controller = ChatNativeWorkspaceController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 1000),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        var layout = ChatWorkspaceLayout.initial(chatID: "a")
        let a = layout.focusedPaneID
        layout.splitRight(a, assignment: .chat(id: "b"))
        let b = layout.focusedPaneID
        var request: (pane: UUID, token: UUID)?
        func settle() {
            for _ in 0..<8 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
                controller.view.layoutSubtreeIfNeeded()
            }
        }
        func update(_ focusedOnly: Bool = false, settleAfter: Bool = true) {
            controller.update(layout: layout, focused: layout.focusedPaneID, focusedOnly: focusedOnly,
                content: { _, assignment in
                    switch assignment {
                    case .chat(let chat):
                        return AnyView(Composer(draft: chat == "a" ? left : right, members: [],
                                                menu: chat == "a" ? leftMenu : rightMenu))
                    case .browser: return AnyView(FocusBrowser(view: browser))
                    case nil: return AnyView(Text("Open a chat"))
                    }
                }, onFocus: { _ in }, onDrop: { _, _, _ in }, onResize: { _, _ in },
                keyboardFocusRequest: request)
            if settleAfter { settle() }
        }
        func findEditor(_ view: NSView) -> ComposerTextView.SendTextView? {
            if let editor = view as? ComposerTextView.SendTextView { return editor }
            return view.subviews.lazy.compactMap(findEditor).first
        }
        func editor(_ pane: UUID) -> ComposerTextView.SendTextView {
            guard let leaf = controller.leafController(pane), let editor = findEditor(leaf.view) else {
                fatalError("Missing composer for pane \(pane)")
            }
            return editor
        }
        func navigate(_ pane: UUID, maximized: Bool = false) {
            layout.focus(paneID: pane)
            request = (pane, UUID())
            update(maximized)
        }
        update()
        window.makeFirstResponder(editor(a))
        navigate(b)
        check(window.firstResponder === editor(b), "next pane left the caret in the old composer")
        let destination = window.firstResponder as! ComposerTextView.SendTextView
        destination.insertText("for the right chat", replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
        check(left.text.isEmpty && right.text == "for the right chat", "typing edited the wrong chat")
        let send = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "\r",
                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        destination.keyDown(with: send)
        settle()
        check(left.sent.isEmpty && right.sent == ["for the right chat"], "Return sent to the wrong chat")

        // A mouse focus and subsequent streamed update do not replay an old
        // keyboard request. Asking for that same destination again still works.
        layout.focus(paneID: a)
        update()
        window.makeFirstResponder(editor(a))
        right.unrelated += 1
        update()
        check(window.firstResponder === editor(a), "a streamed update stole keyboard focus")
        navigate(b)
        check(window.firstResponder === editor(b), "a repeated destination did not receive keyboard focus")

        // A click that supersedes a queued navigation cancels the old handoff.
        layout.focus(paneID: a)
        request = (a, UUID())
        update(settleAfter: false)
        layout.focus(paneID: b)
        update(settleAfter: false)
        window.makeFirstResponder(editor(b))
        settle()
        check(window.firstResponder === editor(b), "a stale navigation stole focus after a newer selection")

        // One that opens beside the pane with the focus leaves the caret there,
        // and a pane can take it back for its own chat, after what it holds.
        let quiet = NSHostingView(rootView: ComposerTextView(text: .constant("half a thought"), height: .constant(24), placeholder: "", enabled: true,
                                                             onSend: {}, chat: "quiet", takesKeyboard: false).frame(width: 200, height: 24))
        quiet.frame = NSRect(x: 0, y: 0, width: 200, height: 24); controller.view.addSubview(quiet); settle()
        guard let shy = findEditor(quiet) else { fatalError("the quiet composer is missing") }
        check(window.firstResponder === editor(b), "a composer without the pane's focus took the caret as it opened")
        check(ComposerTextView.free(shy) && ComposerTextView.free(nil) && !ComposerTextView.free(NSTextView()), "a search field keeps the caret from a tab switch, a composer does not")
        quiet.isHidden = true; ComposerTextView.focusShown(chat: "quiet", in: window)
        check(window.firstResponder === editor(b), "a hidden composer took the caret")
        quiet.isHidden = false; ComposerTextView.focusShown(chat: "quiet", in: window)
        check(window.firstResponder === shy && shy.selectedRange().location == 14, "the caret is not after the chat's own draft: \(shy.selectedRange())")
        quiet.removeFromSuperview()

        navigate(a, maximized: true)
        check(window.firstResponder === editor(a), "maximized navigation did not focus the mounted composer")
        navigate(b, maximized: true)
        check(window.firstResponder === editor(b), "cycling maximized panes left focus in a detached composer")

        // An empty pane has no composer, but must stop the previous chat from
        // receiving text. Browser panes direct their keyboard input to WebKit.
        layout.splitBelow(b)
        let empty = layout.focusedPaneID
        navigate(empty)
        let emptyRoot = controller.leafController(empty)!.view
        let emptyResponder = window.firstResponder as? NSView
        check(emptyResponder === emptyRoot || emptyResponder?.isDescendant(of: emptyRoot) == true,
              "empty navigation left the old composer active")
        window.makeFirstResponder(editor(a))
        layout.assignBrowser(paneID: empty, surface: "a")
        navigate(empty)
        let browserResponder = window.firstResponder as? NSView
        check(browserResponder === browser || browserResponder?.isDescendant(of: browser) == true,
              "browser navigation did not transfer keyboard focus")

        if !failures.isEmpty {
            FileHandle.standardError.write(Data(failures.joined(separator: "\n").utf8))
            exit(1)
        }
        print("pane keyboard focus cases passed")
    }
}
'''

@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "the native composer needs macOS")
class ComposerTests(unittest.TestCase):
    def test_drops_attach_and_compositions_send_as_shown(self):
        self.run_cases(CASES, "composer cases passed")

    def test_keyboard_navigation_types_and_sends_in_the_destination_pane(self):
        cases = CASES.split("@main struct Cases", 1)[0] + PANE_FOCUS_CASES
        self.run_cases(cases, "pane keyboard focus cases passed", workspace=True)

    def run_cases(self, cases, expected, workspace=False):
        source = Path(__file__).parent
        files = ["ChatFonts.swift", "ChatHues.swift", "ChatMentions.swift", "ChatSharedHexColor.swift", "ChatCodeHighlight.swift", "ChatSelectableText.swift", "ChatTranscriptText.swift",
                 "ChatComposerText.swift"]
        if workspace:
            files += ["ChatWorkspaceLayout.swift", "ChatSplitWorkspace.swift"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Stubs.swift").write_text(STUBS)
            (root / "Cases.swift").write_text(cases)
            binary = root / "composer-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0", "-module-cache-path", str(root / "cache"),
                str(root / "Stubs.swift"), *(str(source / name) for name in files), str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI", "-o", str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn(expected, ran.stdout)


if __name__ == "__main__": unittest.main()
