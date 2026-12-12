import Foundation

public struct HistoryEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case directory, file, symlink, submodule }
    public let name: String
    public let path: String
    public let kind: Kind
    public let object: String
    public let size: Int?
    public var id: String { path }
}

extension GitRepository {
    /// Read only one level, even in large repositories. A symlink is a blob, never a directory to follow.
    public func historyDirectory(commit: String, path: String = "") async throws -> [HistoryEntry] {
        try await read { git in
            let id = try self.verifiedCommit(commit, git: git)
            let tree = path.isEmpty ? id : id + ":" + path
            let listing = try git.run(["ls-tree", "-lz", tree]).text
            var entries: [HistoryEntry] = []
            for entry in listing.split(separator: "\0") {
                guard let tab = entry.firstIndex(of: "\t") else { continue }
                let info = entry[..<tab].split(separator: " ")
                guard info.count == 4 else { continue }
                let name = String(entry[entry.index(after: tab)...])
                let kind: HistoryEntry.Kind
                switch info[1] {
                case "tree": kind = .directory
                case "commit": kind = .submodule
                default: kind = info[0] == "120000" ? .symlink : .file
                }
                entries.append(HistoryEntry(name: name, path: path.isEmpty ? name : path + "/" + name,
                                            kind: kind, object: String(info[2]), size: Int(info[3])))
            }
            return entries.sorted {
                if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }
}
