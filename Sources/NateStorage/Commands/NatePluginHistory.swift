import Darwin
import Foundation

struct NatePluginHistoryEntry {
    let name: String
    let metadata: stat
}

enum NatePluginHistory {
    static let marker = Data("NATEINST1".utf8)
    static let maximumCompactionEntries = 32_768

    /// 业务作用：从已锚定的父目录核对旧卸载标记，避免逐条解析路径、哈希和读取卷信息。
    /// 参数说明:
    /// - name: 已由插件仓库约束的登记文件名。
    /// - directory: 当前仍打开的原插件目录描述符。
    /// - observed: 枚举或发布后核对得到的原文件状态。
    /// 返回：原身份未变且精确保存标记字节时为真，损坏或竞态交由正常登记读取反馈。
    static func isMarker(_ name: String, in directory: Int32, observed: stat) -> Bool {
        guard observed.st_mode & S_IFMT == S_IFREG, observed.st_size == marker.count else {
            return false
        }
        // 原条目可在枚举后变成链接或管道，打开时保持无链接及非阻塞，再用描述符复验身份。
        let descriptor = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            return false
        }
        defer {
            Darwin.close(descriptor)
        }
        var current = stat()
        guard fstat(descriptor, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
            FileStorage.sameObservation(observed, current)
        else {
            return false
        }
        let matches = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: marker.count + 1) { buffer in
            let count = pread(descriptor, buffer.baseAddress, buffer.count, 0)
            return count == marker.count && buffer.prefix(count).elementsEqual(marker)
        }
        return matches && fstat(descriptor, &current) == 0 && FileStorage.sameObservation(observed, current)
    }

    /// 业务作用：在插件仓库持有发布资格期间，回收已经逐项确认的历史标记。
    /// 参数说明:
    /// - entries: 已完整核对标记字节的登记及其原状态。
    /// - directory: 当前复验后仍属于原插件仓库的目录描述符。
    /// - permit: 本次清理仍获准的条件。
    /// 返回：本轮已移除的历史文件数，剩余条目可由下次库存读取继续回收。
    static func compact(
        _ entries: [NatePluginHistoryEntry],
        in directory: Int32,
        permit: @Sendable () -> Bool
    ) -> Int {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var removed = 0
        defer {
            if removed > 0 {
                _ = fsync(directory)
            }
        }
        for entry in entries {
            guard permit(), ContinuousClock.now < deadline else {
                break
            }
            var current = stat()
            // 发布后的卸载标记本身已持久化；只有同一普通文件仍在原处时才尝试回收，重试也不触及活动记录。
            guard fstatat(directory, entry.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                current.st_mode & S_IFMT == S_IFREG, current.st_uid == geteuid(), current.st_nlink == 1,
                FileStorage.sameObservation(entry.metadata, current)
            else {
                continue
            }
            if unlinkat(directory, entry.name, 0) == 0 {
                removed += 1
            }
        }
        return removed
    }
}
