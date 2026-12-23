import Foundation

/// Commands a companion device is allowed to ask the Mac to perform. The Mac owns execution.
public protocol CompanionLink: AnyObject {
    func send(_ command: RemoteCommand)
}

public protocol CompanionTransport: CompanionLink {
    func connect(text: String)
    func disconnect()
    func snapshot()
}

extension String {
    /// The same text in Swift's own storage. Text from JSONSerialization is
    /// Foundation's, and every later comparison, search or walk over it goes
    /// through Foundation a character at a time.
    var native: String {
        var text = self
        text.makeContiguousUTF8()
        return text
    }
}

/// JSON values for the versioned, presentation-only inspector protocol.
public enum RemoteValue: Codable, Equatable, Hashable {
    case object([String: RemoteValue]), array([RemoteValue]), string(String), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([RemoteValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: RemoteValue].self)) }
    }
    /// A value as JSONSerialization hands it over. A message is parsed once,
    /// off the main thread; this only takes its parts, where writing it out
    /// for JSONDecoder to parse again tried each type in turn for every value.
    public init(json value: Any) {
        switch value {
        case let text as String: self = .string(text.native)
        case let number as NSNumber: self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        case let fields as [String: Any]: self = .object(fields.mapValues(RemoteValue.init(json:)))
        case let rows as [Any]: self = .array(rows.map(RemoteValue.init(json:)))
        default: self = .null
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> RemoteValue { object[key] ?? .null }
    public var object: [String: RemoteValue] { if case .object(let v) = self { return v }; return [:] }
    public var rows: [RemoteValue] { if case .array(let v) = self { return v }; return [] }
    public var text: String { if case .string(let v) = self { return v }; return "" }
    public var flag: Bool { if case .bool(let v) = self { return v }; return false }
    public var int: Int { if case .number(let v) = self, v.isFinite, abs(v) < Double(Int.max) { return Int(v) }; return 0 }
    public var optionalInt: Int? { if case .number(let v) = self, v.isFinite, abs(v) < Double(Int.max) { return Int(v) }; return nil }
}

public enum RemoteInspectorTab: String, CaseIterable, Identifiable {
    case changes, agents, side, processes, browser
    public var id: String { rawValue }
    public var title: String {
        switch self { case .changes: return "Changes"; case .agents: return "Team"; case .side: return "Side Chat"; case .processes: return "Processes"; case .browser: return "Browser" }
    }
    public var icon: String {
        switch self { case .changes: return "filemenu.and.selection"; case .agents: return "person.2"; case .side: return "bubble.left.and.bubble.right"; case .processes: return "terminal"; case .browser: return "globe" }
    }
}

public struct RemoteQuestion: Codable, Equatable, Identifiable {
    public struct Option: Codable, Equatable, Identifiable { public var label: String; public var description: String; public var id: String { label } }
    public struct Item: Codable, Equatable, Identifiable {
        public var id: String; public var header: String; public var question: String
        public var options: [Option]; public var multiSelect: Bool
    }
    public var id: String; public var status: String; public var mode: String; public var asker: String
    public var questions: [Item]; public var answers: [String: [String]]
}

public struct RemoteAttachment: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: String
    public var size: Int
}

/// One `@Name` tag the composer drew, in UTF-16 units of the sent text. Name and
/// route stay as sent, so a later rename never recolours an earlier message.
public struct CompanionMentionChip: Codable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var route: String
    public var start: Int
    public var length: Int
    public init(id: String, name: String, route: String, start: Int, length: Int) {
        self.id = id; self.name = name; self.route = route; self.start = start; self.length = length
    }
}
