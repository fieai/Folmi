import Darwin
import Foundation

/// Includes ctime to detect same-size writes even when an editor restores mtime.
public struct FileStamp: Equatable, Sendable {
    private let device: Int32
    private let inode: UInt64
    private let mode: UInt16
    private let size: Int64
    private let mtimeSeconds, mtimeNanoseconds, ctimeSeconds, ctimeNanoseconds: Int

    public init?(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.init(info)
    }

    public init(_ info: stat) {
        device = info.st_dev; inode = info.st_ino; mode = info.st_mode; size = info.st_size
        mtimeSeconds = info.st_mtimespec.tv_sec; mtimeNanoseconds = info.st_mtimespec.tv_nsec
        ctimeSeconds = info.st_ctimespec.tv_sec; ctimeNanoseconds = info.st_ctimespec.tv_nsec
    }

    var key: String {
        "\(device):\(inode):\(mode):\(size):\(mtimeSeconds):\(mtimeNanoseconds):\(ctimeSeconds):\(ctimeNanoseconds)"
    }

    public func hasPreciseChangeTime(on device: Int32?) -> Bool { self.device == device && ctimeNanoseconds != 0 }

    public static func preciseDevice(at path: String) -> Int32? {
        var volume = statfs()
        guard statfs(path, &volume) == 0,
              withUnsafeBytes(of: volume.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "apfs"
        else { return nil }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_dev
    }
}
