"""Exercise the production JSONL framer/reader with real pipe-sized fragments."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Swift reader test needs macOS")
class ChatEventReaderTests(unittest.TestCase):
    def test_fragmentation_order_and_large_record(self):
        source = Path(__file__).with_name("ChatModel.swift").read_text()
        # Compile the actual transport classes without the AppKit model. This
        # keeps the performance regression independent of SwiftUI and decoding.
        transport = source[source.index("struct ChatLineFramer {"):
                           source.index("/// One top-level field of a worker event")]
        cases = r'''
import Foundation
import Darwin
struct ChatParsedEvent {
    let line: Data
    let event: [String: Any]
    init(delta: [String: Any]) { self.line = Data(); self.event = delta }
    init?(line: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        self.line = line; self.event = event
    }
}
''' + transport + r'''
@main struct Cases {
    static func main() async {
        let unicode = Data("{\"text\":\"👩🏽‍💻é東京\"}\r\n\ninvalid\n{\"event\":\"state\",\"busy\":false}\n".utf8)
        let expected = [Data("{\"text\":\"👩🏽‍💻é東京\"}\r".utf8), Data(), Data("invalid".utf8),
                        Data("{\"event\":\"state\",\"busy\":false}".utf8)]
        for split in 0...unicode.count {
            var framer = ChatLineFramer()
            let lines = framer.lines(appending: unicode.prefix(split)) + framer.lines(appending: unicode.dropFirst(split))
            precondition(lines == expected, "split, CRLF, empty line or nonzero Data index failed")
            precondition(framer.lines(appending: Data()).isEmpty)
            precondition(framer.lines(appending: Data("tail".utf8)).isEmpty, "partial record was emitted")
            precondition(framer.lines(appending: Data([10])) == [Data("tail".utf8)], "tail was lost")
        }
        var byteFramer = ChatLineFramer()
        let byteLines = unicode.flatMap { byteFramer.lines(appending: Data([$0])) }
        precondition(byteLines == expected, "byte-by-byte UTF-8 framing failed")

        // Compare against the captured 56 MB selection snapshot, with 4 KiB
        // reads. The former reader rescanned hundreds of GB for this record.
        let size = 56 * 1024 * 1024
        let large = Data("{\"event\":\"selected\",\"text\":\"".utf8)
            + Data(repeating: 97, count: size) + Data("\"}\n".utf8)
        var framer = ChatLineFramer()
        let began = ProcessInfo.processInfo.systemUptime
        var records = 0
        for offset in stride(from: 0, to: large.count, by: 4096) {
            for line in framer.lines(appending: large.subdata(in: offset..<min(offset + 4096, large.count))) {
                precondition(line.count == large.count - 1 && line.last == 125)
                records += 1
            }
        }
        let seconds = ProcessInfo.processInfo.systemUptime - began
        precondition(records == 1 && seconds < 5, "fragmented framing regressed")
        print("56 MiB framing seconds: \(seconds)")

        // Include invalid/blank records, multiple records in a read, and a
        // Blackboard, roster acknowledgement and turn-ended after the history.
        let selected = Data("{\"event\":\"selected\",\"text\":\"".utf8)
            + Data(repeating: 97, count: 8 * 1024 * 1024) + Data("\"}\n".utf8)
        let controls = Data("\ninvalid\n{\"event\":\"blackboard\"}\n{\"event\":\"team\",\"request\":\"roster\"}\n{\"event\":\"state\",\"busy\":false}\n".utf8)
        let wire = selected + controls
        let reader = ChatEventReader()
        var received: [String] = []
        var mainQueueRan = false
        DispatchQueue.main.async { mainQueueRan = true }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            for offset in stride(from: 0, to: wire.count, by: 4096) {
                reader.consume(wire.subdata(in: offset..<min(offset + 4096, wire.count))) { parsed in
                    precondition(mainQueueRan, "reader blocked the main queue")
                    let event = parsed.event["event"] as! String
                    received.append(event)
                    if event == "team" { precondition(parsed.event["request"] as? String == "roster") }
                    if event == "state" {
                        precondition(parsed.event["busy"] as? Bool == false)
                        precondition(received == ["selected", "blackboard", "team", "state"], "controls lost or reordered")
                        done.resume()
                    }
                }
            }
        }
        print("Fragmented reader and ordered controls passed")

        // Rapid consecutive deltas with contiguous offsets coalesce at 30 Hz,
        // emit the first word immediately, and flush strictly before any non-delta event.
        let deltaReader = ChatEventReader()
        var deltaEvents: [(String, String)] = []
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var burst = Data()
            var off = 0
            for i in 0..<20 {
                let piece = "w\(i) "
                burst.append(Data("{\"event\":\"delta\",\"chat\":\"c1\",\"id\":\"e1\",\"text\":\"\(piece)\",\"offset\":\(off)}\n".utf8))
                off += piece.unicodeScalars.count
            }
            burst.append(Data("{\"event\":\"state\",\"chat\":\"c1\",\"busy\":false}\n".utf8))
            deltaReader.consume(burst) { parsed in
                let kind = parsed.event["event"] as! String
                deltaEvents.append((kind, parsed.event["text"] as? String ?? ""))
                if kind == "state" { done.resume() }
            }
        }
        precondition(deltaEvents.count == 2 && deltaEvents[0].0 == "delta" && deltaEvents[1].0 == "state",
                     "contiguous delta burst must coalesce ahead of following state event: \(deltaEvents)")
        precondition(deltaEvents[0].1 == (0..<20).map { "w\($0) " }.joined(),
                     "coalesced delta lost or reordered text")
        print("Delta coalescing and strict FIFO order passed")

        func readBurst(_ wire: Data) async -> [[String: Any]] {
            let reader = ChatEventReader()
            var events: [[String: Any]] = []
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                reader.consume(wire) { events.append($0.event) }
                reader.finish { done.resume() }
            }
            return events
        }
        var burst = Data()
        let pieces = ["👩🏽‍💻", "é", "漢", "Ω"]
        for index in 0..<120 {
            for (pane, piece) in pieces.enumerated() {
                let offset = 7 + index * piece.unicodeScalars.count
                let seq = index * pieces.count + pane
                burst.append(Data("{\"event\":\"delta\",\"chat\":\"c\(pane)\",\"id\":\"same\",\"text\":\"\(piece)\",\"offset\":\(offset),\"seq\":\(seq)}\n".utf8))
            }
        }
        let interleaved = await readBurst(burst)
        guard interleaved.count == pieces.count else {
            fatalError("480 interleaved text chunks reached the main actor as \(interleaved.count) events instead of 4")
        }
        for (pane, event) in interleaved.enumerated() {
            precondition(event["chat"] as? String == "c\(pane)" && event["offset"] as? Int == 7)
            precondition(event["text"] as? String == String(repeating: pieces[pane], count: 120))
            precondition(event["seq"] as? Int == 476 + pane, "The resume cursor must include merged chunks")
        }
        let boundaries = await readBurst(Data(#"""
        {"event":"delta","chat":"a","id":"1","text":"a","seq":1}
        {"event":"delta","chat":"b","id":"1","text":"other","seq":2}
        {"event":"delta","chat":"a","id":"1","text":"b","seq":3}
        {"event":"approval","chat":"b","seq":4}
        {"event":"delta","chat":"a","id":"1","text":"c","seq":5}
        {"event":"delta","chat":"a","id":"1","offset":3,"text":"d","seq":6}
        {"event":"delta","chat":"a","id":"1","offset":5,"text":"gap","seq":7}
        {"event":"delta","chat":"a","id":"1","offset":5,"text":"replay","seq":8}
        {"event":"delta","chat":"a","id":"2","offset":0,"text":"second","seq":9}
        {"event":"delta","chat":"a","id":"1","offset":11,"text":"last","seq":10}
        """#.utf8) + Data([10]))
        precondition(boundaries.map { $0["seq"] as! Int } == Array(2...10))
        precondition(boundaries.map { $0["text"] as? String ?? "control" } ==
                     ["other", "ab", "control", "c", "d", "gap", "replay", "second", "last"])
        print("Interleaved reader: 480 chunks, \(interleaved.count) main-actor events; boundary cases passed")
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            swift = root / "Cases.swift"
            swift.write_text(cases)
            binary = root / "reader-tests"
            compiled = subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", str(swift),
                                       "-o", str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertIn("ordered controls passed", ran.stdout)
            print(ran.stdout.strip())


if __name__ == "__main__":
    unittest.main()
