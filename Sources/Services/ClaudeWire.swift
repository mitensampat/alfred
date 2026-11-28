import Foundation

/// The two places where the Messages API differs by model, kept in one file so every call site
/// agrees: what has to be added to a request, and how a reply's text is read.
enum ClaudeWire {
    /// Add whatever this model needs that the others reject.
    ///
    /// Alfred's prompts and token caps were all tuned on models that answer without thinking
    /// first. Claude Sonnet 5.5 thinks by default, and that thinking is billed against
    /// `max_tokens` — enough to truncate the small JSON replies (a decision batch is capped at
    /// a few hundred tokens). `between_tools` is its thinking-off setting. Only Sonnet 5.5
    /// accepts it; any other model returns a 400, so it is sent to that model alone.
    static func tune(_ body: inout [String: Any], model: String) {
        if model.hasPrefix("claude-sonnet-5-5") {
            body["thinking"] = ["type": "between_tools"]
        }
    }

    /// The reply's text: every `text` block, in order. A reply can open with a `thinking` block,
    /// which has no `text` field, so the first block is not reliably the answer.
    static func text(from content: [[String: Any]]) -> String? {
        let parts = content
            .filter { ($0["type"] as? String ?? "text") == "text" }
            .compactMap { $0["text"] as? String }
        return parts.isEmpty ? nil : parts.joined()
    }
}
