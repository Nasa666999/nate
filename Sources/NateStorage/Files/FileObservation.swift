import Darwin
import Foundation
import NateCore

public struct FileStamp: Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    let resolvedPath: String
    public let volumeUUID: UUID?
}

public struct FileObservation: Sendable, Equatable {
    public let baseline: DiskBaseline
    public let byteCount: Int64

    /// 业务作用：从已验证基线提供观察来源的卷身份，避免监视与保存读取不同证据。
    /// 参数说明: 无。
    /// 返回：原文件所在卷提供的 UUID，不可取得时为空。
    public var volumeUUID: UUID? {
        baseline.volumeUUID
    }
}

extension FileStorage {
    /// 业务作用：确认摘要读取前后仍是同一文件状态，不以相同长度替代内容时序证据。
    /// 参数说明:
    /// - first: 读取前身份与时间。
    /// - second: 读取后身份与时间。
    /// 返回：身份、长度及纳秒状态时间均相同才允许使用摘要。
    static func sameObservation(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino && first.st_size == second.st_size
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
            && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
            && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }

    /// 业务作用：持续观察只检查轻量元数据，发生变化后再读取完整内容证据。
    /// 参数说明:
    /// - url: 当前绑定的原始路径，符号链接每次重新解析。
    /// - identifyingVolume: 需要核对卷身份时从当前描述符取值，防止设备编号复用。
    /// 返回：包含纳秒修改与状态时间的观察标记；缺失目标明确失败。
    public static func stamp(_ url: URL, identifyingVolume: Bool = false) throws -> FileStamp {
        try validateFileURL(url)
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var value = stat()
        let volume: UUID?
        if identifyingVolume {
            // 卷身份和轻量元数据取自同一已打开文件，避免路径换卷后拼成新的跳读资格。
            let descriptor = Darwin.open(resolved.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            guard descriptor >= 0 else {
                throw posix("无法观察原文件")
            }
            defer {
                Darwin.close(descriptor)
            }
            guard fstat(descriptor, &value) == 0 else {
                throw posix("无法观察原文件")
            }
            volume = volumeUUID(of: descriptor)
        }
        else {
            guard stat(resolved.path, &value) == 0 else {
                throw posix("无法观察原文件")
            }
            volume = nil
        }
        guard value.st_mode & S_IFMT == S_IFREG else {
            throw NateError.message("观察目标已经不是普通文件。")
        }
        return FileStamp(
            device: value.st_dev,
            inode: value.st_ino,
            size: value.st_size,
            modifiedSeconds: value.st_mtimespec.tv_sec,
            modifiedNanos: value.st_mtimespec.tv_nsec,
            changedSeconds: value.st_ctimespec.tv_sec,
            changedNanos: value.st_ctimespec.tv_nsec,
            resolvedPath: resolved.path,
            volumeUUID: volume
        )
    }

    /// 业务作用：从固定文件描述符取得文件系统卷身份，设备号和 inode 复用时仍能区分已确认的原卷。
    /// 参数说明:
    /// - descriptor: 已打开且仍由当前文件操作持有的文件或目录。
    /// 返回：卷提供完整非零 UUID 时返回该值；文件系统缺少属性或读取失败时为空。
    static func volumeUUID(of descriptor: Int32) -> UUID? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        let headerSize = MemoryLayout<UInt32>.size
        let size = headerSize + MemoryLayout<uuid_t>.size
        var payload = [UInt8](repeating: 0, count: size)
        let result = payload.withUnsafeMutableBytes { buffer in
            fgetattrlist(descriptor, &attributes, buffer.baseAddress, buffer.count, 0)
        }
        guard result == 0, payload.dropFirst(headerSize).contains(where: { $0 != 0 }) else {
            return nil
        }
        return payload.withUnsafeBytes { buffer in
            guard buffer.loadUnaligned(as: UInt32.self) == UInt32(size) else {
                return nil
            }
            return UUID(uuid: buffer.loadUnaligned(fromByteOffset: headerSize, as: uuid_t.self))
        }
    }
}
