import Foundation

/// Assembles successive, revision-checked chunks from the paired host.
public struct RemoteFileDownload {
    public let id: String
    public private(set) var bytes = Data()
    private var revision: String?
    private var expectedSize: Int?

    public init(id: String) { self.id = id }

    public var arguments: [String: RemoteValue] {
        var args: [String: RemoteValue] = ["attachment": .string(id), "offset": .number(Double(bytes.count))]
        if let revision { args["revision"] = .string(revision) }
        return args
    }

    public mutating func append(_ part: RemoteValue) throws -> Bool {
        let nextRevision = part["revision"].text
        guard part["id"].text == id, !nextRevision.isEmpty, revision == nil || revision == nextRevision,
              part["offset"].optionalInt == bytes.count, let total = part["size"].optionalInt,
              expectedSize == nil || expectedSize == total, (0...64 * 1024 * 1024).contains(total), let chunk = Data(base64Encoded: part["data"].text),
              bytes.count + chunk.count <= total, part["nextOffset"].optionalInt == bytes.count + chunk.count,
              part["done"] == .bool(bytes.count + chunk.count == total), !chunk.isEmpty || part["done"].flag else {
            throw CocoaError(.fileReadCorruptFile)
        }
        expectedSize = total
        revision = nextRevision
        bytes.append(chunk)
        return part["done"].flag
    }
}
