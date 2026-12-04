import Foundation
import FolmiCore

/// A local filter over the commits already loaded. Ref matches name the labelled commits, not branch ancestry.
enum HistoryFilter {
    static func matches(_ commits: [CommitNode], query: String) -> [CommitNode] {
        matches(commits, fields: commits.map(Fields.init), query: query)
    }

    struct Fields: Sendable {
        private let values: [String]
        private let folded: [String?]

        init(_ commit: CommitNode) {
            values = [commit.id, commit.shortID, commit.subject, commit.author, commit.email] + commit.refs
            folded = values.map(HistoryFilter.foldASCII)
        }

        fileprivate func contains(_ word: String, foldedWord: String?) -> Bool {
            for (value, field) in zip(values, folded) {
                if let foldedWord, let field {
                    if field.contains(foldedWord) { return true }
                } else if value.localizedCaseInsensitiveContains(word) {
                    return true
                }
            }
            return false
        }
    }

    static func matches(_ commits: [CommitNode], fields: [Fields], query: String) -> [CommitNode] {
        let words = query.split(whereSeparator: \.isWhitespace).map { word in
            let value = String(word)
            return (value, foldASCII(value))
        }
        guard !words.isEmpty else { return commits }
        return zip(commits, fields).compactMap { commit, fields in
            words.allSatisfy { fields.contains($0.0, foldedWord: $0.1) } ? commit : nil
        }
    }

    private static func foldASCII(_ value: String) -> String? {
        // Keep the localized search for Unicode and control characters, which collation may handle specially.
        guard value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        // The uppercase I has a locale-dependent fold even in an ASCII field.
        return value.utf8.contains(73) ? value.folding(options: .caseInsensitive, locale: .current) : value.lowercased()
    }
}
