import Foundation

extension CompanionModel {
    public var configuration: RemoteValue { store.controls["configuration"] ?? .null }
    public var team: RemoteValue { store.controls["team"] ?? .null }
    public var members: [RemoteValue] { team["members"].rows }
    public var models: [RemoteValue] { fullModelCatalogue.isEmpty ? store.controls["models"]?.rows ?? [] : fullModelCatalogue }
    public var controlSurfaceAvailable: Bool { (store.controls["version"]?.int ?? 0) >= 1 }
    @discardableResult
    public func control(_ action: String, _ arguments: [String: RemoteValue] = [:]) -> String? {
        guard isConnected, let chat = selectedChatID, store.selectedID == chat else { return nil }
        var command = RemoteCommand(method: "chat.control", requestId: UUID().uuidString, chat: chat)
        command.action = action; command.arguments = arguments
        link?.send(command)
        return command.requestId
    }
    public func refreshInspector(_ tab: RemoteInspectorTab) {
        switch tab {
        case .changes: control("inspect_git")
        case .processes: control("processes")
        case .browser: control("remote_browser", ["tool": .string("browser_list"), "arguments": .object([:])])
        default: control("remote_inspect")
        }
    }
    public func configure(_ values: [String: RemoteValue]) {
        guard !configuration["busy"].flag else { composeNotice = "Stop this chat before changing its settings, as on your Mac."; return }
        guard !configuration["workspace"].text.isEmpty else { composeNotice = "Refresh this chat’s Mac connection before changing settings."; return }
        let owner = selectedChatID
        let arguments = values.merging(["expectedWorkspace": configuration["workspace"]]) { _, new in new }
        Task { @MainActor in
            do {
                _ = try await performControl("configure", arguments, chat: owner)
                _ = try await performControl("remote_inspect", chat: owner)
                composeNotice = ""
            } catch { composeNotice = error.localizedDescription }
        }
    }
    public func configureMembers(_ rows: [RemoteValue], enabled: Bool = true, execution: RemoteValue? = nil) {
        var arguments: [String: RemoteValue] = ["enabled": .bool(enabled), "members": .array(rows.map { row in
            .object(row.object.filter { ["id", "name", "choice", "effort", "speed", "responsibility"].contains($0.key) })
        })]
        if let execution { arguments["execution"] = execution }
        else if case .object = team["execution"] { arguments["execution"] = team["execution"] }
        control("configure_team", arguments)
    }
}
