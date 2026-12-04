import Foundation

enum ChatProviderActivity {
    /// Both the Codex CLI and the OpenAI API use the canonical Codex route.
    static func supports(route: String) -> Bool {
        let path = route.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 2, !path[1].isEmpty else { return false }
        return path[0] == "codex" || (path[0] == "openai" && path[1].hasPrefix("gpt-") && path[1].count > 4)
    }
}

extension ChatEntry {
    var usesProviderActivity: Bool {
        kind == "assistant" && ChatProviderActivity.supports(route: route)
    }

    /// Current records carry one published line. Older records can carry
    /// several paragraphs from the same stream.
    var providerActivityLine: String? {
        guard usesProviderActivity, let reasoningSummary else { return nil }
        for line in reasoningSummary.split(whereSeparator: \.isNewline).reversed() {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }
}
