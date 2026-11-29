import CryptoKit
import Darwin
import Foundation
import NateCore

extension FileStorage {
    /// 业务作用：顺序写入私有临时描述符并校验编码预检证据，失败不能触发原路径替换。
    /// 参数说明:
    /// - content: 已固定的字节或完整可表示的正文快照。
    /// - fd: 发布前只属于本次保存的临时描述符。
    /// - permit: 当前写入仍有效的权限。
    /// 返回：真实输出字节摘要；写入失败、取消或摘要变化时停止整个保存。
    static func writeContents(
        _ content: FileWriteContent,
        to fd: Int32,
        permit: @Sendable () -> Bool
    ) throws -> String {
        var hasher = SHA256()
        try content.forEachChunk(permit: permit) { data in
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else {
                    return
                }
                var written = 0
                while written < raw.count {
                    guard permit() else {
                        throw CancellationError()
                    }
                    let amount = Darwin.write(
                        fd,
                        base.advanced(by: written),
                        min(Self.ioBlockBytes, raw.count - written)
                    )
                    if amount < 0 && errno == EINTR {
                        continue
                    }
                    guard amount > 0 else {
                        throw posix("文件输出未完成")
                    }
                    hasher.update(
                        bufferPointer: UnsafeRawBufferPointer(rebasing: raw[written..<(written + amount)])
                    )
                    written += amount
                }
            }
        }
        let digest = hasher.finalize()
        if let expected = content.expectedDigest, digest != expected {
            throw NateError.message("临时输出与编码预检不一致，原文件未覆盖。")
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
