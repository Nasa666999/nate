import CryptoKit
import Darwin
import Foundation
import NateCore

extension FileStorage {
    /// 业务作用：以同一原描述符复验磁盘基线并核对原编码字节，变化的文件不能借旧字节证据取得写入权。
    /// 参数说明:
    /// - content: 固定保存内容及原编码保护要求。
    /// - url: 将要替换的原路径。
    /// - expected: 本次允许替换的完整磁盘基线。
    /// - permit: 读取与后续发布的资格。
    /// 返回：原文件身份和可逆编码均经确认；内容变化或不能重现原字节时失败。
    static func verifyOriginalForSave(
        _ content: FileWriteContent,
        at url: URL,
        expected: DiskBaseline,
        permit: @Sendable () -> Bool
    ) throws {
        guard var verifier = content.originalByteVerifier() else {
            guard try baseline(url, permit: permit) == expected else {
                throw NateError.message("外部冲突：磁盘身份或内容已经改变，自动保存已暂停。")
            }
            return
        }
        var decodingFailure: (any Error)?
        let current = try readEvidence(
            url,
            collectBytes: false,
            maximumBytes: Int.max,
            consume: { bytes in
                guard decodingFailure == nil, verifier.firstNoncanonicalByte == nil else {
                    return
                }
                do {
                    try verifier.consume(bytes)
                }
                catch {
                    decodingFailure = error
                }
            },
            permit: permit
        ).baseline
        // 旧解码提示只属于匹配的原版本，必须先证明当前磁盘证据。
        guard current == expected else {
            throw NateError.message("外部冲突：磁盘身份或内容已经改变，自动保存已暂停。")
        }
        guard permit() else {
            throw CancellationError()
        }
        if let decodingFailure {
            throw decodingFailure
        }
        try content.confirmOriginalByteRoundTrip(&verifier)
    }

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
