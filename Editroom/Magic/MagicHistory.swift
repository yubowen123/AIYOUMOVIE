import Foundation

/// Stored by older versions. Keep this format when opening or saving their projects.
enum MagicHistory {
    struct Entry: Codable, Equatable, Hashable, Identifiable {
        var text: String
        /// The Magic tab it was sent from (claude, chatgpt, local).
        var tab: String
        var date: Date
        var id: String { text }
    }
}
