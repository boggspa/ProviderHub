import Foundation

/// The bounded wire rows as the outline, the Panel cards and the lanes read
/// them, on the iOS companion and the Mac remote alike.
public struct RemoteTranscriptItem: ChatTranscriptItem, Equatable {
    public let entry: RemoteEntry
    public init(entry: RemoteEntry) { self.entry = entry }
    public var id: String { entry.id }
    public var time: Double? { entry.time }
    public var kind: String { entry.role }
    public var text: String { entry.text }
    public var hasAttachments: Bool { !entry.attachments.isEmpty }
    public var presentationRole: String? { entry.presentationRole }
    public var contributionID: String? { entry.contributionID.isEmpty ? nil : entry.contributionID }
    public var route: String { entry.route }
    public var tool: String? { entry.tool.isEmpty ? nil : entry.tool }
    public var summary: String? { entry.summary.isEmpty ? nil : entry.summary }
    public var detail: String? { entry.detail.isEmpty ? nil : entry.detail }
    public var isError: Bool { entry.isError }
    public var memberID: String? { entry.memberID.isEmpty ? (entry.memberName.isEmpty ? nil : entry.memberName) : entry.memberID }
    public var memberName: String? { entry.memberName.isEmpty ? nil : entry.memberName }
    public var agentID: String? { entry.agentID.isEmpty ? nil : entry.agentID }
    /// A Fleet stand-in's members; the wire's rows carry none (docs/chat-fleet.md).
    public var agentIDs: [String]? { entry.fleetMembers.isEmpty ? nil : entry.fleetMembers }
    public var changedFiles: [String] { entry.changedFiles }
    public var dispatchID: String? { entry.dispatchID.isEmpty ? nil : entry.dispatchID }
}
