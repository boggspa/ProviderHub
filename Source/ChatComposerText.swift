import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Finder offers the original file URL. Image-only drags (e.g. a screenshot)
/// need a local file for the same attachment pipeline.
struct ComposerFileDrop: Transferable {
    let url: URL

    init(fileURL data: Data) throws {
        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { throw CocoaError(.fileReadCorruptFile) }
        self.url = url
    }

    init(image data: Data) throws {
        guard let image = NSImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
        self.url = try Self.saveImage(image, named: "Dropped image")
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .fileURL) { try Self(fileURL: $0) }
        DataRepresentation(importedContentType: .image) { try Self(image: $0) }
    }

    static func saveImage(_ image: NSImage, named name: String) throws -> URL {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileReadCorruptFile) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderHubChatPaste")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = directory.appendingPathComponent(name + " " + formatter.string(from: Date()) + ".png")
        try png.write(to: url)
        return url
    }
}

/// A plain NSTextView: Return and ⌘Return send, Shift-Return and Option-Return
/// insert a line, and the view grows with its text from one line to about ten.
struct ComposerTextView: NSViewRepresentable {
    @Environment(\.chatTextStyle) private var textStyle
    @Binding var text: String
    @Binding var height: CGFloat
    var placeholder: String
    var enabled: Bool
    /// The tallest frame the caller gives the editor, when it caps the frame
    /// below the ten-line ceiling. The scroller appears only past it.
    var maxHeight: CGFloat? = nil
    var onSend: () -> Void
    /// ⌘Return. Nil means ⌘Return sends like Return.
    var onSendFresh: (() -> Void)? = nil
    /// Files or an image on the pasteboard; return true to consume the paste.
    var onPasteFiles: (([URL]) -> Bool)? = nil
    var onDropFiles: (([URL]) -> Bool)? = nil
    var onDropTargeted: ((Bool) -> Void)? = nil
    /// Team members `@` can address. Their tags are tinted exactly as the
    /// worker will route them; outside a Team the list is empty.
    var mentions: [ChatMentionTarget] = []
    /// The `@` list's state, when the composer floats one.
    var mentionMenu: ChatMentionMenu? = nil
    /// The text view took or gave up the keyboard, for the composer's rim.
    var onFocus: ((Bool) -> Void)? = nil
    /// Whose draft this is, so a pane can hand the keyboard to its own.
    var chat: String? = nil
    /// Takes the keyboard as it appears.
    var takesKeyboard = true

    /// One line of the default 14 pt editor font with its insets fits with a
    /// point to spare, so an empty or one-line draft never overflows.
    private static let minHeight: CGFloat = 24
    private static let maxLines: CGFloat = 10

    final class SendTextView: NSTextView {
        var chat: String?
        var onSend: (() -> Void)?
        var onSendFresh: (() -> Void)?
        var onPasteFiles: (([URL]) -> Bool)?
        var onDropFiles: (([URL]) -> Bool)? {
            didSet { if (onDropFiles == nil) != (oldValue == nil) { updateDragTypeRegistration() } }
        }
        var onDropTargeted: ((Bool) -> Void)?
        private var dropTargeted = false {
            didSet { if dropTargeted != oldValue { onDropTargeted?(dropTargeted) } }
        }
        var onFocus: ((Bool) -> Void)?
        /// An input method's composition changed. AppKit posts no text change
        /// for marked text, so the draft follows it through here; otherwise a
        /// send would drop it, and the next SwiftUI update would erase it.
        var onComposition: (() -> Void)?
        var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }

        override func keyDown(with event: NSEvent) {
            let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
            if event.keyCode == 36, command, isEditable {
                if let onSendFresh { onSendFresh() } else { onSend?() }
                return
            }
            super.keyDown(with: event)
        }

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { onFocus?(true) }
            return became
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { onFocus?(false) }
            return resigned
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            onComposition?()
        }

        override func unmarkText() {
            super.unmarkText()
            onComposition?()
        }

        /// Pasted files and images become attachments, matching + and drop.
        /// An image with no file behind it (a copied screenshot) is written to
        /// a temporary PNG first. Text still pastes as text.
        override func paste(_ sender: Any?) {
            if isEditable, let onPasteFiles, let urls = Self.pastedFiles(NSPasteboard.general), onPasteFiles(urls) { return }
            super.paste(sender)
        }

        static func pastedFiles(_ board: NSPasteboard) -> [URL]? {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                return urls
            }
            // Text wins over an image unless the text is only the image's URL.
            let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let textIsLink = text.map { $0.range(of: #"^https?://\S+$"#, options: .regularExpression) != nil } ?? true
            guard textIsLink, let image = NSImage(pasteboard: board), let url = try? ComposerFileDrop.saveImage(image, named: "Pasted image") else { return nil }
            return [url]
        }

        private static let attachmentTypes: [NSPasteboard.PasteboardType] = [.fileURL] + NSImage.imageTypes
            .filter { UTType($0)?.conforms(to: .image) == true }
            .map { NSPasteboard.PasteboardType($0) }

        override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
            super.acceptableDragTypes + (onDropFiles == nil ? [] : Self.attachmentTypes)
        }

        private func isAttachmentDrag(_ board: NSPasteboard) -> Bool {
            onDropFiles != nil && board.availableType(from: Self.attachmentTypes) != nil
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard isAttachmentDrag(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
            dropTargeted = isEditable
            return isEditable ? .copy : []
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard isAttachmentDrag(sender.draggingPasteboard) else { return super.draggingUpdated(sender) }
            dropTargeted = isEditable
            return isEditable ? .copy : []
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            dropTargeted = false
            super.draggingExited(sender)
        }

        override func draggingEnded(_ sender: NSDraggingInfo) {
            dropTargeted = false
            super.draggingEnded(sender)
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            isAttachmentDrag(sender.draggingPasteboard) ? isEditable : super.prepareForDragOperation(sender)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let board = sender.draggingPasteboard
            guard isAttachmentDrag(board) else { return super.performDragOperation(sender) }
            dropTargeted = false
            guard isEditable, let onDropFiles else { return false }
            let urls = (board.pasteboardItems ?? []).compactMap { item -> URL? in
                guard let type = item.availableType(from: Self.attachmentTypes), let data = item.data(forType: type) else { return nil }
                let file = try? (type == .fileURL ? ComposerFileDrop(fileURL: data) : ComposerFileDrop(image: data))
                return file?.url
            }
            return !urls.isEmpty && onDropFiles(urls)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !placeholder.isEmpty else { return }
            let attributes: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor]
            let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
            (placeholder as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        /// What the view was last given, so an unchanged SwiftUI update
        /// neither restyles the text nor repaints its tags.
        var font: NSFont?
        var members: [ChatMentionTarget] = []
        /// True while SwiftUI replaces the text, when nothing may be published.
        var applying = false
        /// Selection notifications can arrive while TextKit is still
        /// processing an edit. Publish the menu only after that edit ends.
        private var menuRefreshPending = false
        init(_ parent: ComposerTextView) { self.parent = parent }

        var plain: [NSAttributedString.Key: Any] { [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor] }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            changed(view)
        }

        /// The draft follows the view, an unfinished composition included, so
        /// a send takes exactly what is shown and no update replaces it.
        func changed(_ view: NSTextView) {
            guard !applying else { return }
            parent.text = view.string
            paint(view)
            parent.measure(view)
            scheduleMenuRefresh(view)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !applying, let view = notification.object as? NSTextView else { return }
            scheduleMenuRefresh(view)
        }

        /// Typed text never takes on a neighbouring tag's chip, colour or weight.
        func textView(_ textView: NSTextView, shouldChangeTypingAttributes oldTypingAttributes: [String: Any],
                      toAttributes newTypingAttributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
            plain
        }

        /// Tints each tag the worker would route, the way the transcript will
        /// draw it, and gives each colour code its swatch. Attributes only:
        /// the draft, and so the send, stays exactly what was typed. Only
        /// earlier tags and swatches are cleared; the rest of the text is
        /// never restyled, so a long draft stays cheap to edit.
        func paint(_ view: NSTextView) {
            guard let storage = view.textStorage, let font, !view.hasMarkedText() else { return }
            let whole = NSRange(location: 0, length: storage.length)
            var stale: [NSRange] = []
            for key in [NSAttributedString.Key.chatCodeChip, .kern, .chatHexSwatch] {
                storage.enumerateAttribute(key, in: whole) { value, range, _ in if value != nil { stale.append(range) } }
            }
            let matches = ChatMentions.resolve(view.string, members: parent.mentions)
            let colors = ChatHexColor.find(in: view.string, skippingFences: true)
            guard !stale.isEmpty || !matches.isEmpty || !colors.isEmpty else { return }
            let string = view.string as NSString
            storage.beginEditing()
            for range in stale { storage.setAttributes(plain, range: range) }
            for match in matches {
                storage.addAttributes(ChatMentionStyle.attributes(match.target.accent, font: font),
                                      range: ChatMentions.display(match.range, in: string))
            }
            ChatLayoutManager.padChips(storage)
            ChatLayoutManager.markSwatches(storage, colors)
            storage.endEditing()
        }

        func scheduleMenuRefresh(_ view: NSTextView) {
            guard !menuRefreshPending else { return }
            menuRefreshPending = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.menuRefreshPending = false
                guard let view else { return }
                self.refreshMenu(view)
            }
        }

        private func refreshMenu(_ view: NSTextView) {
            guard let menu = parent.mentionMenu else { return }
            let selection = view.selectedRange()
            let caret = selection.length == 0 && view.isEditable && !view.hasMarkedText() ? selection.location : nil
            menu.update(text: view.string, caret: caret, members: parent.mentions)
        }

        /// The typed tag becomes the member's whole name and a space, as one
        /// undoable step, with the caret after it.
        func accept(_ target: ChatMentionTarget, in view: NSTextView) {
            guard let menu = parent.mentionMenu, let state = menu.state else { return }
            let caret = view.selectedRange(), string = view.string as NSString
            guard caret.length == 0, caret.location > state.start, caret.location <= string.length else { return }
            let next = caret.location < string.length ? string.character(at: caret.location) : 0
            let spaced = [0x20, 0x09, 0x0A].contains(next)
            menu.close()
            view.breakUndoCoalescing()
            view.insertText("@" + target.name + (spaced ? "" : " "),
                            replacementRange: NSRange(location: state.start, length: caret.location - state.start))
            view.breakUndoCoalescing()
            if spaced { view.setSelectedRange(NSRange(location: view.selectedRange().location + 1, length: 0)) }
            view.window?.makeFirstResponder(view)
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            let plainReturn = !flags.contains(.shift) && !flags.contains(.option)
            // While the @ list is open it owns the arrows, Tab, Escape and a plain Return.
            if let menu = parent.mentionMenu, menu.state != nil {
                switch selector {
                case #selector(NSResponder.moveUp(_:)): menu.move(-1); return true
                case #selector(NSResponder.moveDown(_:)): menu.move(1); return true
                case #selector(NSResponder.cancelOperation(_:)): menu.close(); return true
                case #selector(NSResponder.insertTab(_:)):
                    if let target = menu.current { accept(target, in: textView) }
                    return true
                case #selector(NSResponder.insertNewline(_:)) where plainReturn:
                    if let target = menu.current { accept(target, in: textView) }
                    return true
                default: break
                }
            }
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if !plainReturn { return false }
            parent.onSend()
            return true
        }
    }

    /// Nobody is typing here, unless it is in a chat's composer.
    @MainActor static func free(_ responder: NSResponder?) -> Bool { !(responder is NSText) || responder is SendTextView }

    /// Hands the keyboard to a chat's composer on screen, with the caret after
    /// its text: the hidden part's is passed over, and so are other panes'.
    @MainActor static func focusShown(chat: String?, in window: NSWindow? = nil) {
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow, let root = window.contentView else { return }
        func find(_ view: NSView) -> SendTextView? {
            guard !view.isHidden else { return nil }
            if let editor = view as? SendTextView { return editor.chat == chat ? editor : nil }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let view = find(root) else { return }
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        // No scroller until the draft outgrows the ceiling; measure turns it on.
        scroll.hasVerticalScroller = false; scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let view = SendTextView(usingTextLayoutManager: false)
        // The transcript's layout manager, so a tag's chip draws here as it will there.
        view.textContainer?.replaceLayoutManager(ChatLayoutManager())
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 14); view.textColor = .labelColor
        view.isRichText = false; view.allowsUndo = true; view.usesFindBar = false
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 0, height: 3)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("Message")
        view.identifier = NSUserInterfaceItemIdentifier("ProviderHubChatComposer")
        scroll.documentView = view
        let coordinator = context.coordinator
        mentionMenu?.choose = { [weak view, weak coordinator] target in
            if let view { coordinator?.accept(target, in: view) }
        }
        view.onComposition = { [weak view, weak coordinator] in
            if let view { coordinator?.changed(view) }
        }
        view.chat = chat
        DispatchQueue.main.async { [weak coordinator] in
            if coordinator?.parent.takesKeyboard == true { view.window?.makeFirstResponder(view) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let view = scroll.documentView as? SendTextView else { return }
        view.chat = chat
        view.onSend = onSend
        view.onSendFresh = onSendFresh
        view.onPasteFiles = onPasteFiles
        view.onDropFiles = onDropFiles
        view.onDropTargeted = onDropTargeted
        view.onFocus = onFocus
        view.placeholder = placeholder
        var repaint = coordinator.members != mentions
        var refresh = repaint
        coordinator.members = mentions
        if view.isEditable != enabled {
            // Disabling ends a composition. Its text belongs to the draft this
            // update may be replacing (a deleted chat's), which already holds
            // it, never to the draft now bound. A disabled composer lists no one.
            coordinator.applying = true
            view.isEditable = enabled
            coordinator.applying = false
            refresh = true
        }
        // Assigning the font restyles every character, tags included, so only
        // a real change (zoom, or another reading font) does it.
        if coordinator.font != textStyle.editorFont {
            coordinator.font = textStyle.editorFont
            view.font = textStyle.editorFont
            repaint = true
        }
        // Literally, not Swift `==`: an equivalent but differently encoded
        // draft would leave the painted chips out of step with the sent ones.
        if !ChatMentions.same(view.string, text) {
            coordinator.applying = true
            // The draft changed under a composition (a send, a restored draft,
            // another chat): end it here and tell the input method.
            if view.hasMarkedText() { view.unmarkText(); view.inputContext?.discardMarkedText() }
            view.string = text
            coordinator.applying = false
            repaint = true; refresh = true
        }
        if repaint { coordinator.paint(view) }
        // The list publishes state, which must wait until this update ends.
        if refresh {
            coordinator.scheduleMenuRefresh(view)
        }
        measure(view)
    }

    /// Publish the height the text needs, clamped to about ten lines; the
    /// SwiftUI frame follows and the scroll view takes over past the ceiling.
    func measure(_ view: NSTextView) {
        guard let container = view.textContainer, let layout = view.layoutManager else { return }
        // The ceiling is a whole number of lines plus one inset, so the view
        // ends on a line boundary at the top of a long draft and at its end,
        // and no sliver of the next line shows: ten lines, and fewer past
        // twice the size, where ten lines of large print would leave the
        // transcript no room.
        let lines = min(Self.maxLines, (Self.maxLines * 2 / max(CGFloat(textStyle.zoom), 1)).rounded(.down))
        var ceiling = (layout.defaultLineHeight(for: view.font ?? textStyle.editorFont) * lines).rounded(.up) + view.textContainerInset.height
        if let maxHeight { ceiling = min(ceiling, maxHeight) }
        // Text below the height cap cannot change this frame. The editor still
        // owns the full document and lays out the rest as the reader scrolls.
        let visible = CGRect(x: 0, y: 0, width: container.size.width, height: ceiling)
        layout.ensureLayout(forBoundingRect: visible, in: container)
        let used = layout.usedRect(for: container).height + view.textContainerInset.height * 2
        // A scroller (and the rubber band that flashes one) only for a draft
        // past the ceiling: a short draft, or none, fits the frame exactly and
        // has nothing to scroll, whatever the reader's scroll-bar preference.
        let overflows = used > ceiling + 0.5
        if let scroll = view.enclosingScrollView, scroll.hasVerticalScroller != overflows {
            scroll.hasVerticalScroller = overflows
            scroll.verticalScrollElasticity = overflows ? .automatic : .none
            if !overflows, scroll.contentView.bounds.origin.y != 0 {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        // A point of slack below the ceiling absorbs fractional line heights.
        let next = min(max((used + 1).rounded(.up), Self.minHeight), ceiling)
        guard abs(next - height) > 0.5 else { return }
        DispatchQueue.main.async { height = next }
    }
}
