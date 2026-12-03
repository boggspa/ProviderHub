"""Exercise the native launch code with a real subprocess and no provider account."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


BRIDGE = Path(__file__).with_name("MistralBridge.swift")

SWIFT = r'''
import Foundation

struct WorkerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor final class BridgeModel {
    let helper: URL
    let python: String? = CommandLine.arguments[1]
    let workerEnvironment = ProcessInfo.processInfo.environment
    var gatewayState = "Stopped"
    var running: Bool { gatewayState == "Ready" }
    var credentialSource = ""
    var shuttingDown = false
    var activeRequests = 0
    var notice = ""
    var noticeIsError = false
    var onGatewayStarted: (() -> Void)?

    init(helper: URL) { self.helper = helper }
    func tell(_ message: String, error: Bool = false) {
        notice = message
        noticeIsError = error
    }

    // PRODUCTION METHODS
}

@main struct Cases {
    @MainActor static func main() async throws {
        let worker = URL(fileURLWithPath: CommandLine.arguments[2])
        let log = worker.deletingLastPathComponent().appendingPathComponent("launches")
        let bridge = BridgeModel(helper: worker)
        let measureOnly = CommandLine.arguments.contains("--measure-only")
        func install(_ script: String) throws {
            let prefix = "import json, sys, time\nwith open('launches', 'a') as log: log.write('1\\n')\n"
            try (prefix + script).write(to: worker, atomically: true, encoding: .utf8)
        }
        func settle() async throws {
            for _ in 0..<200 where bridge.gatewayProcess != nil { try await Task.sleep(for: .milliseconds(10)) }
            precondition(bridge.gatewayProcess == nil, "Gateway process was not released")
        }
        try install("""
        time.sleep(.025)
        for _ in range(2): print(json.dumps({'ready': True, 'credential_source': 'fixture'}), flush=True)
        sys.stdin.buffer.read()
        """)
        var handoffs: [Double] = []
        var launchTimes: [Double] = []
        for _ in 0..<7 {
            var announced: [TimeInterval] = []
            bridge.onGatewayStarted = { announced.append(ProcessInfo.processInfo.systemUptime) }
            let began = ProcessInfo.processInfo.systemUptime
            if measureOnly {
                try await bridge.startGateway()
            } else {
                async let first: Void = bridge.startGateway()
                async let second: Void = bridge.startGateway()
                _ = try await (first, second)
            }
            let ended = ProcessInfo.processInfo.systemUptime
            precondition(announced.count == 1 && bridge.running && bridge.credentialSource == "fixture")
            launchTimes.append((ended - began) * 1000)
            handoffs.append((ended - announced[0]) * 1000)
            try await bridge.startGateway()
            precondition(announced.count == 1, "Reopening a running gateway announced it again")
            await bridge.stopGateway()
        }
        let launchCount = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
        precondition(launchCount == 7, "Concurrent starts launched duplicate processes")
        let median = handoffs.sorted()[3]
        print("median gateway start \(launchTimes.sorted()[3]) ms, readiness handoff \(median) ms")
        if measureOnly { return }
        precondition(median < 100, "Gateway readiness handoff took \(median) ms")

        @MainActor @Sendable func expectStartupFailure(_ text: String) async {
            do {
                try await bridge.startGateway()
                preconditionFailure("Expected startup failure")
            } catch {
                precondition(error.localizedDescription.contains(text), "Unexpected error: \(error)")
            }
        }
        try install("print(json.dumps({'error': 'Fixture port is in use'}), flush=True)\nsys.exit(1)\n")
        async let firstError: Void = expectStartupFailure("Fixture port is in use")
        async let secondError: Void = expectStartupFailure("Fixture port is in use")
        _ = await (firstError, secondError)
        try await settle()

        try install("sys.exit(2)\n")
        await expectStartupFailure("The gateway could not start")
        try await settle()

        try install("sys.stdin.buffer.read()\n")
        let stopped = Task { await expectStartupFailure("stopped during startup") }
        for _ in 0..<200 where bridge.gatewayState != "Starting" { try await Task.sleep(for: .milliseconds(10)) }
        precondition(bridge.gatewayState == "Starting")
        await bridge.stopGateway()
        await stopped.value
        try await settle()

        try install("print(json.dumps({'ready': True}), flush=True)\nsys.stdin.buffer.read()\n")
        try await bridge.startGateway()
        precondition(bridge.running, "Retry after failure or stop did not restore the gateway")
        await bridge.stopGateway()
    }
}
'''


def compile_probe(source, directory):
    fields = source.split("    var gatewayProcess: Process?", 1)[1].split("    var pollTimer:", 1)[0]
    fields = "    var gatewayProcess: Process?" + fields
    scrub = source.split("    nonisolated static func scrubWorkerCaches", 1)[1].split("    nonisolated static func execute", 1)[0]
    methods = source.split("    func startGateway()", 1)[1].split("    func toggleGateway()", 1)[0]
    implementation = fields + "    nonisolated static func scrubWorkerCaches" + scrub + "    func startGateway()" + methods
    probe = directory / "GatewayProbe.swift"
    probe.write_text(SWIFT.replace("    // PRODUCTION METHODS", implementation))
    executable = directory / "gateway-probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(probe), "-o", str(executable)],
                   check=True, capture_output=True, text=True, timeout=90)
    return executable


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Native gateway test needs macOS")
class GatewayStartupTests(unittest.TestCase):
    def test_event_driven_start_coalesces_calls_and_recovers_after_exit(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            try:
                probe = compile_probe(BRIDGE.read_text(), folder)
            except subprocess.CalledProcessError as error:
                self.fail(error.stderr)
            result = subprocess.run([str(probe), sys.executable, str(folder / "gateway.py")],
                                    cwd=folder, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
