import AppKit
import Darwin
import SwiftUI
import SystemConfiguration

/// One of this Mac's private addresses that remote access can listen on,
/// named for what carries it.
struct ChatRemoteAddress: Equatable, Identifiable {
    let address: String
    /// "Tailscale", the interface's name ("Ethernet", "Wi-Fi"), or "LAN" for a
    /// chosen address this Mac does not have now.
    let kind: String
    /// The pairing's order: Tailscale first, because it reaches the Mac from
    /// anywhere and a companion that reads one address takes the first; then
    /// wired, Wi-Fi and anything else.
    let rank: Int
    var present = true
    var id: String { address }

    /// This Mac's LAN and Tailscale addresses now, in the pairing's order.
    static func current() -> [ChatRemoteAddress] {
        var services: [String: (name: String, rank: Int)] = [:]
        for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? else { continue }
            let type = SCNetworkInterfaceGetInterfaceType(interface)
            services[bsd] = (name, type == kSCNetworkInterfaceTypeEthernet ? 2 : type == kSCNetworkInterfaceTypeIEEE80211 ? 3 : 4)
        }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var found: [ChatRemoteAddress] = []
        var cursor = interfaces
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            guard let socketAddress = interface.pointee.ifa_addr,
                  [UInt8(AF_INET), UInt8(AF_INET6)].contains(socketAddress.pointee.sa_family) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socketAddress, socklen_t(socketAddress.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            guard let range = range(of: address), !found.contains(where: { $0.address == address }) else { continue }
            let service = services[String(cString: interface.pointee.ifa_name)]
            found.append(range == "Tailscale"
                ? ChatRemoteAddress(address: address, kind: range, rank: address.contains(":") ? 1 : 0)
                : ChatRemoteAddress(address: address, kind: service?.name ?? String(cString: interface.pointee.ifa_name), rank: service?.rank ?? 4))
        }
        return ordered(found)
    }

    /// In the pairing's order, keeping the interfaces' own order within a rank.
    static func ordered(_ rows: [ChatRemoteAddress]) -> [ChatRemoteAddress] {
        rows.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
    }

    /// "Tailscale" or "LAN" for an address remote access may listen on, as
    /// the worker decides it; nil for loopback, link-local and public ones.
    static func range(of address: String) -> String? {
        var ipv4 = in_addr(), ipv6 = in6_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            if bytes[0] == 100 && (64...127).contains(bytes[1]) { return "Tailscale" }
            if bytes[0] == 10 || bytes[0] == 172 && (16...31).contains(bytes[1]) || bytes[0] == 192 && bytes[1] == 168 { return "LAN" }
        } else if inet_pton(AF_INET6, address, &ipv6) == 1,
                  withUnsafeBytes(of: &ipv6, { Array($0.prefix(6)) }) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] {
            return "Tailscale"
        }
        return nil
    }
}

@MainActor
struct ChatDevicesSettings: View {
    @ObservedObject var model: ChatModel
    var embedded: Bool = false
    @Environment(\.dismiss) private var dismiss
    /// This Mac's addresses, read again every second while the sheet is open,
    /// so one that comes up (Tailscale connecting) appears without reopening it.
    @State private var addresses: [ChatRemoteAddress] = []
    private var listening: Bool { model.remoteStatus["listening"] as? Bool ?? false }
    /// What the switches show: the addresses being listened on while remote
    /// access is on, otherwise the saved choice.
    private var chosen: [String] { listening ? model.remoteStatus["hosts"] as? [String] ?? [] : model.remoteHosts }
    /// This Mac's addresses, and any chosen one it does not have now, which
    /// stays in the list so it can be switched off.
    private var rows: [ChatRemoteAddress] {
        let missing = chosen.filter { address in !addresses.contains { $0.address == address } }.map { address -> ChatRemoteAddress in
            let range = ChatRemoteAddress.range(of: address)
            return ChatRemoteAddress(address: address, kind: range ?? "Address", rank: range == "Tailscale" ? 0 : 5, present: false)
        }
        return ChatRemoteAddress.ordered(addresses + missing)
    }
    private var pending: [String: Any]? { model.remoteStatus["pendingPairing"] as? [String: Any] }
    private var pendingPairings: [[String: Any]] {
        model.remoteStatus["pendingPairings"] as? [[String: Any]] ?? pending.map { [$0] } ?? []
    }
    private var devices: [[String: Any]] { model.remoteStatus["devices"] as? [[String: Any]] ?? [] }
    @State private var pairingImage: CGImage?
    private var pairingText: String? {
        (model.remoteStatus["bootstrap"] as? [String: Any]).flatMap { ChatPairingCode.payload($0) }
    }

    var body: some View {
        Group {
            if embedded {
                embeddedBody
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    HStack { Text("Devices").font(.headline); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
                    Form {
                        Section("Remote access") { remoteAccessControls }
                        if listening { Section("Pair a device") { pairingControls } }
                        if !devices.isEmpty { Section("Paired devices") { pairedDevicesControls } }
                    }.formStyle(.grouped)
                    notices
                }.padding(20).frame(width: 520, height: 620)
            }
        }
            .task(id: pairingText) { pairingImage = pairingText.flatMap { ChatPairingCode.image(for: $0) } }
            .task {
                while !Task.isCancelled {
                    model.refreshDevices()
                    let current = ChatRemoteAddress.current()
                    if current != addresses { addresses = current }
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                }
            }
            .onAppear {
                let current = ChatRemoteAddress.current()
                addresses = current
                // As the single address field once did, a first choice starts
                // on this Mac's Tailscale address.
                if !listening, model.remoteHosts.isEmpty, let tailscale = current.first(where: { $0.kind == "Tailscale" }) {
                    model.remoteHosts = [tailscale.address]
                }
            }
    }

    private var embeddedBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Remote access").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                remoteAccessControls
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubCard(cornerRadius: HubTheme.Radius.panel)

            if listening {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Pair a device").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                    pairingControls
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hubCard(cornerRadius: HubTheme.Radius.panel)
            }

            if !devices.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Paired devices").font(.system(size: 13, weight: .semibold)).foregroundStyle(HubTheme.Semantic.ink)
                    pairedDevicesControls
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hubCard(cornerRadius: HubTheme.Radius.panel)
            }

            notices
        }
    }

    @ViewBuilder
    private var remoteAccessControls: some View {
        // Only this Mac's own addresses: a typed one it does not have
        // could never be listened on. One that is down keeps its row.
        ForEach(rows) { row in
            Toggle(isOn: isChosen(row)) {
                HStack(spacing: 6) {
                    Text(row.kind)
                    Text(row.address).monospacedDigit().foregroundStyle(.secondary)
                    if !row.present { Text("· unavailable").foregroundStyle(.orange) }
                }
            }.disabled(listening)
        }
        if rows.isEmpty {
            Text("This Mac has no LAN or Tailscale address right now.").foregroundStyle(.secondary)
        } else {
            Text("LAN works on this network. Tailscale also works away from home.")
                .font(.caption).foregroundStyle(.secondary)
            if rows.contains(where: { !$0.present }) {
                Text(listening ? "Turn off remote access to change unavailable addresses." : "Reconnect to the network or deselect unavailable addresses.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        HStack {
            Text(connectionStatus)
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(listening ? "Turn off" : "Enable") {
                if listening { model.stopRemote() }
                else { model.startRemote(hosts: rows.map(\.address).filter(chosen.contains)) }
            }.disabled(!model.connected || !listening && chosen.isEmpty)
        }
        DisclosureGroup("Connection help") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Keep Provider Hub running on this Mac. For Tailscale, allow TCP port 8765 in your tailnet policy.")
                Text("If your LAN address changes, select the new address. You can reserve an address in your router’s DHCP settings.")
                Text("Pair each device separately. Each keeps its own chat selection and tries the addresses in the pairing code until one connects.")
                Text("Removed devices need a new matching code. Compatible app versions can pair across releases.")
            }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var pairingControls: some View {
        HStack(alignment: .center, spacing: 16) {
            if let pairingImage {
                Image(decorative: pairingImage, scale: 1).resizable().interpolation(.none)
                    .frame(width: 168, height: 168)
                    .accessibilityLabel("Pairing QR code")
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Scan the QR code on iPhone or iPad, or paste the pairing text into the companion app or Provider Hub Remote on Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Copy pairing text") { copyBootstrap() }
                Text("Pair only if the codes on both devices match.").font(.caption).fontWeight(.medium)
            }
        }
        ForEach(Array(pendingPairings.enumerated()), id: \.offset) { _, pairing in
            if let identity = pairing["identity"] as? String, let code = pairing["confirmCode"] as? String {
                Text(code).font(.system(.title2, design: .monospaced))
                HStack {
                    Button("Codes match · Pair") { model.confirmDevice(identity: identity, code: code, allow: true) }
                    Button("Reject") { model.confirmDevice(identity: identity, code: code, allow: false) }
                }
            }
        }
    }

    @ViewBuilder
    private var pairedDevicesControls: some View {
        ForEach(Array(devices.enumerated()), id: \.offset) { _, device in
            if device["revoked"] as? Bool != true, let identity = device["identity"] as? String {
                HStack(spacing: 10) {
                    // A Mac paired through Provider Hub Remote reports its kind; phones and tablets predate the field.
                    Image(systemName: device["kind"] as? String == "mac-remote" ? "laptopcomputer" : "iphone")
                        .font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text(device["label"] as? String ?? "Device")
                        Text(String(identity.prefix(8)) + " · " + (device["connected"] as? Bool == true ? "Connected" : "Offline"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") { model.revokeDevice(identity: identity) }
                }
            }
        }
    }

    @ViewBuilder
    private var notices: some View {
        if !model.remoteNotice.isEmpty { Text(model.remoteNotice).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        if let error = model.remoteStatus["error"] as? String, !error.isEmpty {
            Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
        }
    }
    /// A switch adds its address to the saved choice or takes it out, in the
    /// pairing's order. Switching off one this Mac no longer has drops its row.
    private func isChosen(_ row: ChatRemoteAddress) -> Binding<Bool> {
        Binding(get: { chosen.contains(row.address) }, set: { on in
            let next = Set(chosen.filter { $0 != row.address } + (on ? [row.address] : []))
            model.remoteHosts = rows.map(\.address).filter(next.contains)
        })
    }
    private var connectionStatus: String {
        let count = model.remoteStatus["connectedCount"] as? Int ?? (model.remoteStatus["connected"] as? Bool == true ? 1 : 0)
        return count > 0 ? "\(count) \(count == 1 ? "device" : "devices") connected" : listening ? "Waiting for a device" : "Off"
    }
    private func copyBootstrap() {
        guard let text = pairingText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
