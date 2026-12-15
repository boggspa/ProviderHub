"""Verify macOS fenced code block height folding and native hosting bounds."""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest


STUBS = r'''
import SwiftUI
enum HubTheme {
    enum Semantic {
        static let ink = Color.primary
        static let nsInk = NSColor.labelColor
        static let hairline = Color.primary.opacity(0.12)
        static let selection = Color.primary.opacity(0.065)
        static let raisedSurface = Color.primary.opacity(0.045)
        static let cardFill = Color.black.opacity(0.065)
        static let cardRim = Color.orange.opacity(0.20)
        static let secondaryInk = Color.secondary
        static let surface = Color.white
        static func dynamicNS(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
        }
    }
}
'''

CASES = r'''
import AppKit
import SwiftUI

@main struct Cases {
    @MainActor static func main() {
        _ = NSApplication.shared
        func check(_ condition: Bool, _ message: String) { if !condition { fatalError(message) } }

        let twenty = (1...20).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let twentyTwo = (1...22).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let twentyThree = (1...23).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let sixty = (1...60).map { "let line\($0) = \($0) // 🦉" }.joined(separator: "\n")

        check(ChatCodePreview.fold("") == nil, "Empty code folded")
        check(ChatCodePreview.fold("single line") == nil, "Single line folded")
        check(ChatCodePreview.fold(twenty) == nil, "20-line code block folded")
        check(ChatCodePreview.fold(twentyTwo) == nil, "22-line code block folded for only 2 hidden lines")

        guard let threshold = ChatCodePreview.fold(twentyThree) else {
            fatalError("23-line code block did not fold")
        }
        check(threshold.text == twenty, "Folded prefix changed")
        check(threshold.totalLines == 23 && threshold.hiddenLines == 3, "Threshold counts wrong: \(threshold)")
        check(threshold.expandLabel == "Show 3 more lines", "Threshold label wrong: \(threshold.expandLabel)")

        guard let tall = ChatCodePreview.fold(sixty) else {
            fatalError("60-line code block did not fold")
        }
        check(tall.totalLines == 60 && tall.hiddenLines == 40, "Tall counts wrong: \(tall)")
        check(tall.expandLabel == "Show 40 more lines", "Tall label wrong: \(tall.expandLabel)")
        check(tall.text.components(separatedBy: "\n").count == 20, "Preview did not hold 20 lines")

        let crlf = (1...25).map { "row \($0)" }.joined(separator: "\r\n")
        guard let crlfFold = ChatCodePreview.fold(crlf) else { fatalError("CRLF code did not fold") }
        check(crlfFold.text == (1...20).map { "row \($0)" }.joined(separator: "\r\n"), "CRLF cut left stray CR or wrong lines")
        check(crlfFold.totalLines == 25 && crlfFold.hiddenLines == 5, "CRLF counts wrong")

        guard let singular = ChatCodePreview.fold("a\nb\nc", visibleLines: 2, minimumHidden: 1) else {
            fatalError("Custom fold limit ignored")
        }
        check(singular.text == "a\nb" && singular.expandLabel == "Show 1 more line", "Singular label wrong: \(singular.expandLabel)")

        // Rendered height check: a collapsed 60-line block stays bounded near
        // a 20-line block rather than expanding to all 60 lines, while keeping
        // the complete original source on its model.
        let shortCode = ChatMarkdownCode(language: "swift", body: twenty, indent: 0, closed: true, source: "```swift\n" + twenty + "\n```")
        let longCode = ChatMarkdownCode(language: "swift", body: sixty, indent: 0, closed: true, source: "```swift\n" + sixty + "\n```")
        let shortHost = NSHostingView(rootView: ChatTranscriptCode(code: shortCode).frame(width: 520))
        let longHost = NSHostingView(rootView: ChatTranscriptCode(code: longCode).frame(width: 520))
        let shortHeight = shortHost.fittingSize.height
        let longHeight = longHost.fittingSize.height
        check(shortHeight > 200, "Unexpected short code height: \(shortHeight)")
        // Long block adds only the footer hairline + Show N more bar (~29pt) over 20 lines.
        check(longHeight > shortHeight && longHeight < shortHeight + 60,
              "Collapsed 60-line code block height was not capped near 20 lines: short=\(shortHeight), long=\(longHeight)")
        check(longCode.body == sixty, "Full code source altered")
        print("Code block fold checks passed")
    }
}
'''


class ChatCodeFoldTests(unittest.TestCase):
    def test_code_block_fold_boundaries_and_capped_height(self):
        source = Path(__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Stubs.swift").write_text(STUBS)
            (root / "Cases.swift").write_text(CASES)
            binary = root / "code-fold-tests"
            files = [
                "ChatFonts.swift", "ChatHues.swift", "ChatMentions.swift",
                "ChatSharedHexColor.swift", "ChatCodeHighlight.swift",
                "ChatSelectableText.swift", "ChatTranscriptText.swift",
            ]
            compiled = subprocess.run([
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", platform.machine() + "-apple-macosx14.0",
                "-module-cache-path", str(root / "cache"),
                str(root / "Stubs.swift"), *(str(source / name) for name in files),
                str(root / "Cases.swift"), "-framework", "AppKit", "-framework", "SwiftUI",
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertIn("Code block fold checks passed", ran.stdout)


if __name__ == "__main__":
    unittest.main()
