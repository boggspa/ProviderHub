import Foundation

/// The rail's menu commands for a chat, selected or not (host extension 9).
/// Each names its chat exactly; the host checks the title and refuses a chat
/// that is running.
public enum RemoteChatRailCommand {
    /// Renames a chat. The title is trimmed on the host and at most 120 characters.
    public static func rename(chat: String, title: String) -> RemoteCommand {
        RemoteTasksCommand.control("rename", ["title": .string(title)], chat: chat)
    }

    /// Deletes a chat and its saved transcript from the Mac.
    public static func delete(chat: String) -> RemoteCommand {
        RemoteTasksCommand.control("delete", [:], chat: chat)
    }
}
