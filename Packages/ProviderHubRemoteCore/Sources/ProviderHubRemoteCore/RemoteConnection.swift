import CryptoKit
import Foundation
import Network
import Security
#if canImport(UIKit)
import UIKit
#endif

public struct RemoteBootstrap: Codable, Equatable {
    public var host: String
    /// Every address the Mac listens on (its LAN and Tailscale addresses), in
    /// the order to try them; `host` is the first. A pairing made before the
    /// Mac could listen on several has `host` alone.
    public var hosts: [String]?
    public var port: UInt16
    public var sessionId: String
    public var macIdentityPubKey: String

    /// The addresses to dial, in order, each once.
    public var addresses: [String] {
        var seen = Set<String>()
        return ((hosts ?? []) + [host]).filter { seen.insert($0).inserted }
    }

    /// The pairing as the clients save it.
    public var pairingText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }

    public static func decodePairingText(_ text: String) throws -> RemoteBootstrap {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096,
              let bootstrap = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)) else { throw RemotePairingError.invalidCode }
        try bootstrap.validate()
        return bootstrap
    }

    func validate() throws {
        guard port > 0, (hosts?.count ?? 0) <= 8,
              (1...128).contains(sessionId.utf8.count),
              sessionId.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
              Data(base64Encoded: macIdentityPubKey)?.count == 32 else { throw RemotePairingError.invalidCode }
        // Match the Mac's explicit private-interface policy, address by
        // address. A scanned URL is never opened; the payload is data for the
        // authenticated TCP channel.
        for address in addresses {
            if let ipv4 = IPv4Address(address) {
                let bytes = Array(ipv4.rawValue)
                guard bytes[0] == 10 || bytes[0] == 127 ||
                        bytes[0] == 172 && (16...31).contains(bytes[1]) ||
                        bytes[0] == 192 && bytes[1] == 168 ||
                        bytes[0] == 100 && (64...127).contains(bytes[1]) else { throw RemotePairingError.privateNetworkRequired }
            } else if let ipv6 = IPv6Address(address) {
                let tailscalePrefix: [UInt8] = [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
                guard address == "::1" || Array(ipv6.rawValue.prefix(6)) == tailscalePrefix else {
                    throw RemotePairingError.privateNetworkRequired
                }
            } else { throw RemotePairingError.privateNetworkRequired }
        }
    }

    /// Whether `other` pairs with the same Mac, whatever addresses it names.
    public func isSameMac(as other: RemoteBootstrap) -> Bool {
        macIdentityPubKey == other.macIdentityPubKey && sessionId == other.sessionId && port == other.port
    }

    /// This pairing with `address`, the one that last reached the Mac, tried first.
    func preferring(_ address: String) -> RemoteBootstrap {
        guard addresses.first != address else { return self }
        var next = self
        next.hosts = [address] + addresses.filter { $0 != address }
        next.host = address
        return next
    }

    /// This pairing with the addresses the Mac says it listens on now, in its
    /// order but with `address`, the one in use, first. Nil when the list is
    /// not one a pairing may hold.
    func learning(_ hosts: [String], inUse address: String?) -> RemoteBootstrap? {
        guard let first = hosts.first else { return nil }
        var next = self
        next.hosts = hosts
        next.host = first
        guard (try? next.validate()) != nil else { return nil }
        if let address, hosts.contains(address) { return next.preferring(address) }
        return next
    }
}

public enum RemotePairingError: LocalizedError {
    case invalidCode
    case privateNetworkRequired
    public var errorDescription: String? {
        switch self {
        case .invalidCode: return "Use the pairing code shown in Provider Hub’s Devices settings on your Mac."
        case .privateNetworkRequired: return "Pairing requires your Mac’s LAN or Tailscale address."
        }
    }
}

/// TaskWraith v1 client handshake and frame codec, independently testable.
public final class RemoteChannel {
    let bootstrap: RemoteBootstrap
    let identity: Curve25519.Signing.PrivateKey
    let deviceName: String
    /// Wire role announced in clientHello. "mac-remote" is a Mac running
    /// Provider Hub Remote; like the phone it executes nothing.
    let role: String
    let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    var transcript: Data?
    var keys: (macToPhone: SymmetricKey, phoneToMac: SymmetricKey)?
    var sent: UInt64 = 0
    var received: UInt64 = 0
    var messageID = 0
    public private(set) var established = false
    public private(set) var confirmCode: String?
    public var emit: (([String: Any]) throws -> Void)?
    public var onMessage: (([String: Any]) throws -> Void)?
    public init(bootstrap: RemoteBootstrap, identity: Curve25519.Signing.PrivateKey, deviceName: String = "iPhone / iPad", role: String = "iphone") {
        self.bootstrap = bootstrap
        self.identity = identity
        self.deviceName = String(deviceName.prefix(60))
        self.role = role == "mac-remote" ? "mac-remote" : "iphone"
    }
    public func start() throws {
        try emit?(["t": "clientHello", "protocol": RemoteE2EE.protocolName,
                   "sessionId": bootstrap.sessionId, "role": role,
                   "ephemeralPubKey": ephemeral.publicKey.rawRepresentation.base64EncodedString(),
                   "nonce": nonce.base64EncodedString()])
    }
    func bytes(_ frame: [String: Any], _ key: String, count: Int? = nil) throws -> Data {
        guard let text = frame[key] as? String, let data = Data(base64Encoded: text),
              count == nil || data.count == count else { throw RemoteProtocolError.rejected }
        return data
    }
    public func receive(_ frame: [String: Any]) throws {
        guard frame["sessionId"] as? String == bootstrap.sessionId else { throw RemoteProtocolError.rejected }
        switch frame["t"] as? String {
        case "serverHello":
            guard keys == nil, frame["protocol"] as? String == RemoteE2EE.protocolName,
                  frame["macIdentityPubKey"] as? String == bootstrap.macIdentityPubKey else { throw RemoteProtocolError.rejected }
            let serverEphemeral = try bytes(frame, "ephemeralPubKey", count: 32)
            let serverNonce = try bytes(frame, "nonce", count: 16)
            keys = try RemoteE2EE.sessionKeys(myEphemeral: ephemeral, peerEphemeral: serverEphemeral, clientNonce: nonce, serverNonce: serverNonce)
            let digest = RemoteE2EE.transcriptHash(sessionId: bootstrap.sessionId,
                clientEphemeralPubKeyB64: ephemeral.publicKey.rawRepresentation.base64EncodedString(),
                serverEphemeralPubKeyB64: serverEphemeral.base64EncodedString(),
                clientNonceB64: nonce.base64EncodedString(), serverNonceB64: serverNonce.base64EncodedString(),
                macIdentityPubKeyB64: bootstrap.macIdentityPubKey,
                iphoneIdentityPubKeyB64: identity.publicKey.rawRepresentation.base64EncodedString())
            transcript = digest
            confirmCode = RemoteE2EE.confirmCode(digest)
            try emit?(["t": "clientAuth", "sessionId": bootstrap.sessionId, "deviceName": deviceName,
                       "iphoneIdentityPubKey": identity.publicKey.rawRepresentation.base64EncodedString(),
                       "confirmCode": confirmCode!, "transcriptSig": try identity.signature(for: digest).base64EncodedString()])
        case "serverAuth":
            guard !established, let transcript, let raw = Data(base64Encoded: bootstrap.macIdentityPubKey) else { throw RemoteProtocolError.rejected }
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
            guard key.isValidSignature(try bytes(frame, "transcriptSig", count: 64), for: transcript) else { throw RemoteProtocolError.rejected }
            established = true
            try send(method: "session.resume", params: ["afterCursor": -1])
        case "enc":
            guard established, let keys, let seq = frame["seq"] as? UInt64, seq == received else { throw RemoteProtocolError.gap }
            let body = try RemoteE2EE.open(key: keys.macToPhone, directionPrefix: 1, sessionId: bootstrap.sessionId, seq: seq,
                nonce: bytes(frame, "nonce", count: 12), ct: bytes(frame, "ct"), tag: bytes(frame, "tag", count: 16))
            guard let message = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  message["v"] as? Int == 1, message["proto"] as? String == "providerhub-remote-app-v1" else { throw RemoteProtocolError.rejected }
            received += 1
            try onMessage?(message)
        default: throw RemoteProtocolError.rejected
        }
    }
    public func send(method: String, params: [String: Any]) throws {
        guard established, let keys else { throw RemoteProtocolError.rejected }
        messageID += 1
        let body = try JSONSerialization.data(withJSONObject: ["v": 1, "proto": "providerhub-remote-app-v1", "msgId": messageID, "method": method, "params": params])
        let box = try RemoteE2EE.seal(key: keys.phoneToMac, directionPrefix: 2, sessionId: bootstrap.sessionId, seq: sent, plaintext: body)
        try emit?(["t": "enc", "sessionId": bootstrap.sessionId, "seq": sent,
                   "nonce": box.nonce.base64EncodedString(), "ct": box.ct.base64EncodedString(), "tag": box.tag.base64EncodedString()])
        sent += 1
    }
}

/// Persistent phone identity in Keychain. Pairing text pins the Mac identity.
public final class RemoteConnection: CompanionTransport {
    private let queue = DispatchQueue(label: "providerhub.companion")
    private var connection: NWConnection?
    /// Every address dialled so far, until one of them connects.
    private var dialling: [NWConnection] = []
    /// When every address is stuck, the waiting ones are dialled again after
    /// this long, doubling to 30 s; a connection starts it over.
    private var redialDelay: TimeInterval = 2
    private var redial: DispatchWorkItem?
    /// The pairing in use, with what connections have learned since.
    private var bootstrap: RemoteBootstrap?
    /// The address `connection` reached.
    private var address: String?
    private var channel: RemoteChannel?
    private var buffer = Data()
    private var generation = UUID()
    private let heldIdentity: Curve25519.Signing.PrivateKey?
    public var onMessage: (([String: Any]) -> Void)?
    public var onStatus: ((String, String?) -> Void)?
    /// Raw NWConnection state transitions, for diagnostics ("ready", "waiting", ...).
    public var onState: ((String) -> Void)?
    /// The address in use once one has connected; nil while they are being tried.
    public var onAddress: ((String?) -> Void)?
    /// The pairing with what a connection learned: the address that reached
    /// the Mac goes first, and the addresses the Mac listens on now replace the
    /// old list. Save it in place of the pairing text.
    public var onPairing: ((String) -> Void)?
    /// Wire role for the next connection; Provider Hub Remote sets "mac-remote".
    public var deviceRole = "iphone"
    /// Overrides the auto-detected device name sent during pairing.
    public var deviceNameOverride: String?
    /// `identity` holds this device's identity in memory instead of the
    /// Keychain, so tests never read or write the login Keychain.
    public init(identity: Curve25519.Signing.PrivateKey? = nil) { heldIdentity = identity }
    private func identity() throws -> Curve25519.Signing.PrivateKey {
        if let heldIdentity { return heldIdentity }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ProviderHubCompanion", kSecAttrAccount as String: "identity-v1"]
        var item: CFTypeRef?
        var read = query
        read[kSecReturnData as String] = true
        let result = SecItemCopyMatching(read as CFDictionary, &item)
        if result == errSecSuccess, let data = item as? Data { return try .init(rawRepresentation: data) }
        guard result == errSecItemNotFound else { throw RemoteProtocolError.rejected }
        let key = Curve25519.Signing.PrivateKey()
        var write = query
        write[kSecValueData as String] = key.rawRepresentation
        #if canImport(UIKit)
        write[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #else
        write[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        guard SecItemAdd(write as CFDictionary, nil) == errSecSuccess else { throw RemoteProtocolError.rejected }
        return key
    }
    public func connect(text: String) {
        queue.async {
            do {
                let bootstrap = try RemoteBootstrap.decodePairingText(text)
                self.open(bootstrap, identity: try self.identity())
            } catch { self.onStatus?("Connection failed: \(error.localizedDescription)", nil) }
        }
    }
    private static let waitingStatus = "Waiting for network. Join the Mac’s network or tailnet, and allow access to the Mac’s port."

    private func open(_ bootstrap: RemoteBootstrap, identity: Curve25519.Signing.PrivateKey) {
        connection?.cancel(); connection = nil
        dialling.forEach { $0.cancel() }; dialling = []
        redial?.cancel(); redial = nil
        generation = UUID()
        let current = generation
        buffer.removeAll()
        self.bootstrap = bootstrap
        address = nil
        #if canImport(UIKit)
        let deviceName = deviceNameOverride ?? UIDevice.current.model
        #else
        let deviceName = deviceNameOverride ?? Host.current().localizedName ?? "Mac companion"
        #endif
        let channel = RemoteChannel(bootstrap: bootstrap, identity: identity, deviceName: deviceName, role: deviceRole)
        self.channel = channel
        channel.onMessage = { [weak self] message in
            self?.learn(from: message)
            self?.onMessage?(message)
        }
        onAddress?(nil)
        onStatus?("Connecting…", nil)
        dial(bootstrap.addresses[...], current: current)
    }

    /// Dials the first of `addresses`, and the next 300 ms later, or at once if
    /// this one cannot connect. The first to connect is kept and the rest are
    /// cancelled. The Mac's identity is pinned, so whichever address answers,
    /// the handshake proves it is the paired Mac.
    private func dial(_ addresses: ArraySlice<String>, current: UUID) {
        guard generation == current, connection == nil, let address = addresses.first,
              let bootstrap, let port = NWEndpoint.Port(rawValue: bootstrap.port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // A Tailscale tunnel may be carried by cellular or a metered hotspot.
        parameters.prohibitExpensivePaths = false
        parameters.prohibitConstrainedPaths = false
        let candidate = NWConnection(host: .init(address), port: port, using: parameters)
        dialling.append(candidate)
        var dialledNext = false
        let dialNext = { [weak self] in
            guard !dialledNext else { return }
            dialledNext = true
            self?.dial(addresses.dropFirst(), current: current)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(300)) { dialNext() }
        candidate.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current else { return }
            if self.connection === candidate { self.connected(state, candidate, current: current); return }
            guard self.connection == nil else { return }
            switch state {
            case .ready:
                self.connection = candidate
                self.address = address
                for other in self.dialling where other !== candidate { other.cancel() }
                self.dialling = []
                self.redial?.cancel(); self.redial = nil
                self.redialDelay = 2
                self.onAddress?(address)
                self.connected(state, candidate, current: current)
            case .waiting, .failed:
                // Refused and unreachable addresses wait for the network to
                // change. Only when every address is stuck is it worth saying.
                if case .failed = state { candidate.cancel() }
                dialNext()
                let stuck = self.dialling.allSatisfy {
                    switch $0.state { case .waiting, .failed, .cancelled: return true; default: return false }
                }
                guard stuck, self.dialling.count == bootstrap.addresses.count else { return }
                self.onState?(String(describing: state))
                if self.dialling.contains(where: { if case .waiting = $0.state { return true }; return false }) {
                    self.onStatus?(Self.waitingStatus, nil)
                    self.redialWaiting(current)
                } else {
                    self.onStatus?("Disconnected: \(state). Reconnecting…", nil)
                    self.reopen(current)
                }
            default: break
            }
        }
        candidate.start(queue: queue)
    }

    /// The connection that won the race, from `ready` on.
    private func connected(_ state: NWConnection.State, _ connection: NWConnection, current: UUID) {
        onState?(String(describing: state))
        switch state {
        case .ready:
            guard let channel else { return }
            channel.emit = { [weak connection] frame in
                var data = try JSONSerialization.data(withJSONObject: frame)
                data.append(10)
                connection?.send(content: data, completion: .contentProcessed { _ in })
            }
            do { try channel.start(); read(connection, current: current) }
            catch { onStatus?("Handshake failed", nil); connection.cancel() }
        case .failed(let error):
            onAddress?(nil)
            onStatus?("Disconnected: \(error). Reconnecting…", nil)
            reopen(current)
        case .waiting:
            onStatus?(Self.waitingStatus, nil)
        default: break
        }
    }

    /// A waiting dial is retried only when the network changes, but a Mac that
    /// quits Provider Hub and opens it again refuses and then answers with no
    /// change to the network at all. So while every address is stuck, the
    /// waiting ones are dialled again, backing off from 2 s to 30 s.
    private func redialWaiting(_ current: UUID) {
        guard redial == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == current, self.connection == nil else { return }
            self.redial = nil
            for candidate in self.dialling { if case .waiting = candidate.state { candidate.restart() } }
        }
        redial = item
        queue.asyncAfter(deadline: .now() + redialDelay, execute: item)
        redialDelay = min(redialDelay * 2, 30)
    }

    /// Dials every address again in three seconds, the one that worked last first.
    private func reopen(_ current: UUID) {
        queue.asyncAfter(deadline: .now() + 3) {
            if self.generation == current, let bootstrap = self.bootstrap, let channel = self.channel {
                self.open(bootstrap, identity: channel.identity)
            }
        }
    }

    /// Keeps the pairing current: the address that reached the Mac goes first
    /// once the handshake has proved it, and the Mac's snapshot names the
    /// addresses it listens on now, so one added later needs no new pairing.
    private func learn(from message: [String: Any]) {
        guard message["method"] as? String == "session.snapshot",
              let hosts = (message["params"] as? [String: Any])?["hosts"] as? [String],
              let next = bootstrap?.learning(hosts, inUse: address) else { return }
        save(next)
    }

    private func save(_ next: RemoteBootstrap) {
        guard next != bootstrap else { return }
        bootstrap = next
        onPairing?(next.pairingText)
    }

    private func read(_ connection: NWConnection, current: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, self.generation == current else { return }
            do {
                if let data { self.buffer.append(data) }
                guard self.buffer.count <= 262144 else { throw RemoteProtocolError.rejected }
                while let end = self.buffer.firstIndex(of: 10) {
                    let line = self.buffer.prefix(upTo: end)
                    self.buffer.removeSubrange(...end)
                    guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw RemoteProtocolError.rejected }
                    try self.channel?.receive(frame)
                    let established = self.channel?.established == true
                    if established, let address = self.address, let bootstrap = self.bootstrap { self.save(bootstrap.preferring(address)) }
                    self.onStatus?(established ? "Connected" : "Compare code and approve on your Mac", self.channel?.confirmCode)
                }
                if done || error != nil {
                    connection.cancel()
                    self.onAddress?(nil)
                    self.onStatus?("Disconnected. Reconnecting…", nil)
                    self.reopen(current)
                } else { self.read(connection, current: current) }
            } catch {
                self.onAddress?(nil)
                self.onStatus?("Secure connection rejected: \(error)", nil); self.generation = UUID(); connection.cancel()
            }
        }
    }
    public func send(_ command: RemoteCommand) {
        queue.async {
            do {
                var params: [String: Any] = ["requestId": command.requestId]
                if let value = command.pane { params["pane"] = value }
                if let value = command.chat { params["chat"] = value }
                if let value = command.text { params["text"] = value }
                if let value = command.approvalId { params["approvalId"] = value }
                if let value = command.allow { params["allow"] = value }
                if let value = command.questionId { params["questionId"] = value }
                if let value = command.answers { params["answers"] = value }
                if let value = command.dismiss { params["dismiss"] = value }
                if let value = command.action { params["action"] = value }
                if let value = command.arguments {
                    params["arguments"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
                }
                if let mentions = command.mentions {
                    params["mentions"] = mentions.map { ["id": $0.id, "name": $0.name, "route": $0.route, "start": $0.start, "length": $0.length] }
                }
                try self.channel?.send(method: command.method, params: params)
            } catch { self.onStatus?("Command failed: \(error)", nil) }
        }
    }
    public func snapshot() { queue.async { try? self.channel?.send(method: "session.resume", params: ["afterCursor": -1]) } }
    public func disconnect() {
        queue.async {
            self.generation = UUID()
            self.connection?.cancel(); self.connection = nil
            self.dialling.forEach { $0.cancel() }; self.dialling = []
            self.redial?.cancel(); self.redial = nil
            self.channel = nil
            self.onAddress?(nil)
            self.onStatus?("Disconnected", nil)
        }
    }
}
