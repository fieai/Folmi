import CryptoKit
import Foundation
import FolmiCore

/// The last Git status of each project, saved on the way out, so the next launch draws the window from it at once
/// and the real status replaces it a moment later. Changes are never made from it: every Git write re-checks the
/// fingerprint against the repository first.
/// The folder of the settings file the app (or a test) is using; every other file of ours lives beside it.
enum AppFiles {
    nonisolated(unsafe) static var directory = RuntimeOptions.workspaceURL.deletingLastPathComponent()
}

enum SnapshotCache {
    private static let writes = DispatchQueue(label: "Folmi.snapshots", qos: .utility)

    struct Read {
        let root: String
        let task: Task<RepositorySnapshot?, Never>

        init(root: String, appDirectory: URL) {
            self.root = root
            task = Task.detached(priority: .userInitiated) { SnapshotCache.load(root: root, appDirectory: appDirectory) }
        }
    }

    private static func directory(in appDirectory: URL) -> URL {
        appDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }
    /// One spelling per folder: Git reports /private/var/…, while a standardized URL of an existing path drops /private.
    static func key(_ root: String) -> String { URL(fileURLWithPath: root).resolvingSymlinksInPath().path }
    private static func url(_ root: String, in directory: URL) -> URL {
        let name = SHA256.hash(data: Data(key(root).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
    static func load(root: String, appDirectory: URL) -> RepositorySnapshot? {
        guard let data = try? Data(contentsOf: url(root, in: directory(in: appDirectory))), data.count < 8 * 1024 * 1024,
              let snapshot = try? JSONDecoder().decode(RepositorySnapshot.self, from: data),
              key(snapshot.root.path) == key(root), FileManager.default.fileExists(atPath: root) else { return nil }
        return snapshot
    }
    static func scheduleSave(_ snapshot: RepositorySnapshot, appDirectory: URL) {
        // Huge change sets are cheaper to read again than to decode.
        guard snapshot.files.count <= 5_000 else { return }
        writes.async {
            // The per-file revisions make this cache larger than the settings. Keep its writes out
            // of the preferences queue so switching projects never waits behind snapshot encoding.
            Perf.measure("Encode and save snapshot cache") {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                let directory = directory(in: appDirectory)
                AppLog.attempt("启动缓存写入失败") {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try data.write(to: url(snapshot.root.path, in: directory), options: .atomic)
                }
            }
        }
    }

    static func finishWrites() { writes.sync {} }
}

struct CommitToast: Equatable {
    let id: String
    let subject: String
    let date = Date()
}
