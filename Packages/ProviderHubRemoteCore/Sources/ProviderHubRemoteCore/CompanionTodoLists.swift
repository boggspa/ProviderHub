import Foundation

/// The Mac's to-do snapshot (its "todos" control panel) as the lanes the
/// shared views draw: the chat's own list when solo, every member's and the
/// shared list in a Team. A host without to-dos never sends the panel, so the
/// section stays hidden there and no protocol version is needed.
public struct CompanionTodoLists: Equatable {
    public struct Lane: Equatable, Identifiable {
        public var id: String
        public var name: String
        public var route: String
        public var items: [ChatTodoItem]
        public var done: Int
        public var total: Int
    }
    public var team: Bool
    public var lanes: [Lane]
    public var shared: Lane?
    public var all: [Lane] { lanes + (shared.map { [$0] } ?? []) }
    public var isEmpty: Bool { all.allSatisfy { $0.items.isEmpty } }

    public init?(_ value: RemoteValue?) {
        guard let value, case .object = value else { return nil }
        team = value["team"].flag
        lanes = value["lanes"].rows.map(Self.lane)
        shared = value["shared"].object.isEmpty ? nil : Self.lane(value["shared"])
    }

    public static func lane(_ row: RemoteValue) -> Lane {
        let items = row["items"].rows.compactMap { item -> ChatTodoItem? in
            guard let status = ChatTodoItem.Status(rawValue: item["status"].text), !item["content"].text.isEmpty else { return nil }
            return ChatTodoItem(id: item["id"].text, content: item["content"].text, status: status, owner: item["ownerName"].text)
        }
        // The host's counts cover the whole list; a long one may arrive shortened.
        let counted = ChatTodoChecklist.progress(items)
        return Lane(id: row["id"].text.isEmpty ? "shared" : row["id"].text, name: row["name"].text, route: row["route"].text,
                    items: items, done: row["done"].optionalInt ?? counted.done, total: max(row["total"].optionalInt ?? 0, counted.total))
    }
}
