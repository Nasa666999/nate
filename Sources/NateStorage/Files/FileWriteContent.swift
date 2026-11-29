import CryptoKit
import Foundation
import NateCore

public struct FileWriteContent: Sendable {
    private enum Source: Sendable {
        case bytes(Data)
        case text(FileTextOutput)
    }

    private let source: Source
    let expectedDigest: SHA256.Digest?

    /// 业务作用：固定已生成的资源或备份字节，使它共享文档保存的持久化流程。
    /// 参数说明:
    /// - bytes: 已完成编码且不再变化的原始输出。
    /// 返回：可直接写到同目录临时文件的固定内容。
    public init(bytes: Data) {
        source = .bytes(bytes)
        expectedDigest = nil
    }

    /// 业务作用：在取得目标写入权之前逐块验证全部正文，避免编码失败留下部分文件或无效备份。
    /// 参数说明:
    /// - text: 已固定的一次保存正文。
    /// - encoding: 同一次保存所选的代码页和 BOM。
    /// - catalog: 两次遍历共用的严格代码页资源。
    /// - protectsOriginalByteSequences: 同一原文件继续使用原编码时，禁止静默改写其中的替代字节序列。
    /// - permit: 字节预检期间的动作权限。
    /// 返回：原正文快照与经验证的输出摘要；取消或任一字符不可表示时失败。
    public init(
        text: PieceTree,
        encoding: TextEncoding,
        catalog: LegacyCodecCatalog? = nil,
        protectsOriginalByteSequences: Bool = false,
        permit: @Sendable () -> Bool = { true }
    ) throws {
        guard permit() else {
            throw CancellationError()
        }
        if !TextEncoding.available.contains(where: { $0.codePage == encoding.codePage }),
            catalog?.table(for: encoding.codePage) == nil
        {
            // 额外系统转换器可能跨字符携带移位状态，保持既有整段转换语义。
            let bytes = try encoding.encode(text.text(), catalog: catalog)
            guard permit() else {
                throw CancellationError()
            }
            self.init(bytes: bytes)
            return
        }
        let output = FileTextOutput(
            text: text,
            encoding: encoding,
            catalog: catalog,
            protectsOriginalByteSequences: protectsOriginalByteSequences
        )
        var hasher = SHA256()
        try output.forEachChunk(permit: permit) {
            hasher.update(data: $0)
        }
        self.init(output: output, digest: hasher.finalize())
    }

    /// 业务作用：只为可能有多种字节表示的原代码页建立检查，Unicode 及没有替代序列的随包页无需重复解码。
    /// 参数说明: 无。
    /// 返回：用于核对原磁盘字节的解码状态；当前保存或代码页无需检查时为空。
    func originalByteVerifier() -> FileTextDecoder? {
        guard case .text(let output) = source, output.protectsOriginalByteSequences,
            TextEncoding.legacyFileFallbacks.contains(where: { $0.codePage == output.encoding.codePage })
        else {
            return nil
        }
        if let table = output.catalog?.table(for: output.encoding.codePage), !table.hasNoncanonicalBytes {
            return nil
        }
        return FileTextDecoder(output.encoding, catalog: output.catalog, checksCanonicalBytes: true)
    }

    /// 业务作用：闭合原字节检查，给出会被改写的具体位置并引导用户保留原文件。
    /// 参数说明:
    /// - verifier: 已接收同一原磁盘版本的解码状态。
    /// 返回：原字节可按当前编码完整重现时成功；有替代序列或末尾非法时拒绝。
    func confirmOriginalByteRoundTrip(_ verifier: inout FileTextDecoder) throws {
        if verifier.firstNoncanonicalByte == nil {
            _ = try verifier.finish()
        }
        if let offset = verifier.firstNoncanonicalByte, case .text(let output) = source {
            throw NateError.message(
                "原文件的 \(output.encoding.name) 在字节偏移 \(offset) 有不同的合法表示，继续保存会改写原字节。"
                    + "请转换为 UTF-8 后保存，或另存到另一个文件。"
            )
        }
    }

    /// 业务作用：已保留原字节的批量操作在创建备份前核对实际编码，防止静默改写原序列。
    /// 参数说明:
    /// - bytes: 已复验的同一原文件完整字节。
    /// - permit: 请求仍有效的权限。
    /// 返回：原字节可按选择的原编码重现时成功；无权、非法或非规范字节时停止。
    public func verifyOriginalByteRoundTrip(in bytes: Data, permit: @Sendable () -> Bool = { true }) throws {
        guard var verifier = originalByteVerifier() else {
            return
        }
        try bytes.withUnsafeBytes { raw in
            for start in stride(from: 0, to: raw.count, by: FileStorage.ioBlockBytes) {
                guard permit() else {
                    throw CancellationError()
                }
                let end = start + min(FileStorage.ioBlockBytes, raw.count - start)
                try verifier.consume(UnsafeRawBufferPointer(rebasing: raw[start..<end]))
                if verifier.firstNoncanonicalByte != nil {
                    break
                }
            }
        }
        guard permit() else {
            throw CancellationError()
        }
        try confirmOriginalByteRoundTrip(&verifier)
    }

    /// 业务作用：固化已完成完整预检的正文与其预期输出证据。
    /// 参数说明:
    /// - output: 生成同一份已验证输出所需的完整快照。
    /// - digest: 预检时覆盖 BOM 与全部正文的 SHA-256。
    /// 返回：可进行写入前复验的准备结果。
    private init(output: FileTextOutput, digest: SHA256.Digest) {
        source = .text(output)
        expectedDigest = digest
    }

    /// 业务作用：顺序输出固定的保存字节，供临时文件写入及摘要复验共用。
    /// 参数说明:
    /// - permit: 临时写入的取消权限。
    /// - consume: 同步消费原输出字节的接收者。
    /// 返回：完整内容顺序交付；权限或接收失败时停止。
    func forEachChunk(permit: @Sendable () -> Bool, _ consume: (Data) throws -> Void) throws {
        switch source {
        case .bytes(let bytes):
            guard permit() else {
                throw CancellationError()
            }
            try consume(bytes)
        case .text(let output):
            try output.forEachChunk(permit: permit, consume)
        }
    }
}

private struct FileTextOutput: Sendable {
    let text: PieceTree
    let encoding: TextEncoding
    let catalog: LegacyCodecCatalog?
    let protectsOriginalByteSequences: Bool

    /// 业务作用：沿完整 Unicode 标量边界输出无损正文，编码前缀只在整份文件起点产生一次。
    /// 参数说明:
    /// - permit: 当前预检或写入阶段的有效权限。
    /// - consume: 顺序接收有界的已编码字节。
    /// 返回：正文按原顺序完整输出；不可表示、取消或接收失败时停止。
    func forEachChunk(permit: @Sendable () -> Bool, _ consume: (Data) throws -> Void) throws {
        guard permit() else {
            throw CancellationError()
        }
        if text.byteCount == 0 {
            try consume(encoding.encode("", catalog: catalog))
        }
        else {
            let hasTable = catalog?.table(for: encoding.codePage) != nil
            let prefix = hasTable ? [] : encoding.byteOrderMark
            if !prefix.isEmpty {
                try consume(Data(prefix))
            }
            var bodyEncoding = encoding
            bodyEncoding.bom = false
            try text.forEachChunk(maximumBytes: FileStorage.ioBlockBytes) { chunk in
                // 正文树提供完整 UTF-8 标量，不能让缓冲区边缘触发编码器对半个字符的转换。
                guard permit() else {
                    throw CancellationError()
                }
                let raw = chunk.bytes()
                if encoding.codePage == 65001 && !hasTable {
                    try consume(Data(raw))
                }
                else {
                    let fragment = String(decoding: raw, as: UTF8.self)
                    try consume(bodyEncoding.encode(fragment, catalog: catalog))
                }
            }
        }
        guard permit() else {
            throw CancellationError()
        }
    }
}
