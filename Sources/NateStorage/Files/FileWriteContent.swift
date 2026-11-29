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
    /// - permit: 字节预检期间的动作权限。
    /// 返回：原正文快照与经验证的输出摘要；取消或任一字符不可表示时失败。
    public init(
        text: PieceTree,
        encoding: TextEncoding,
        catalog: LegacyCodecCatalog? = nil,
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
        let output = FileTextOutput(text: text, encoding: encoding, catalog: catalog)
        var hasher = SHA256()
        try output.forEachChunk(permit: permit) {
            hasher.update(data: $0)
        }
        self.init(output: output, digest: hasher.finalize())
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
