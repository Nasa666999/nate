import Foundation
import NateCore

struct FileTextDecoding {
    private static let headerBytes = 4096

    let pathExtension: String
    let explicit: TextEncoding?
    let catalog: LegacyCodecCatalog?
    let readsEncodingDeclarations: Bool
    private var header = Data()
    private var format: FileDecodingFormat?
    private var decoder: FileTextDecoder?
    private var failure: (any Error)?

    /// 业务作用：固定本次读取允许采用的编码证据，后续块不受窗口或设置变化影响。
    /// 参数说明:
    /// - pathExtension: 当前入口的文件扩展名，决定是否检查 HTML 声明。
    /// - explicit: 用户指定的确切源文件编码。
    /// - catalog: 当前使用的代码页资源。
    /// - readsEncodingDeclarations: 是否允许文件首部的 XML 或 HTML 声明确立编码。
    /// 返回：尚未取得文件字节的独立解码状态。
    init(
        pathExtension: String,
        explicit: TextEncoding?,
        catalog: LegacyCodecCatalog?,
        readsEncodingDeclarations: Bool
    ) {
        self.pathExtension = pathExtension
        self.explicit = explicit
        self.catalog = catalog
        self.readsEncodingDeclarations = readsEncodingDeclarations
    }

    /// 业务作用：在同一个描述符读取中累积有界首部和完整字符；失败后仍让原字节读取完成证据复验。
    /// 参数说明:
    /// - bytes: 固定描述符中新读入的原字节。
    /// 返回：更新未发布正文或记下首个解码错误，不提前使用不完整基线。
    mutating func consume(_ bytes: UnsafeRawBufferPointer) {
        guard failure == nil else {
            return
        }
        do {
            var start = 0
            if format == nil {
                start = min(bytes.count, Self.headerBytes - header.count)
                header.append(contentsOf: bytes.prefix(start))
                guard header.count == Self.headerBytes else {
                    return
                }
                try readFormat()
            }
            try decoder?.consume(UnsafeRawBufferPointer(rebasing: bytes[start...]))
        }
        catch {
            // 原描述符仍需完成摘要和身份复验，之后才能发布失败原因、手动候选或固定回退。
            failure = error
            decoder = nil
        }
    }

    /// 业务作用：读取同一字节流已保留的首部，固定编码并只剥离一次真实 BOM。
    /// 参数说明: 无。
    /// 返回：启动已选解码器或保留完整系统转换路径；无法确认声明时失败。
    private mutating func readFormat() throws {
        let selected = try TextEncoding.fileDecodingFormat(
            header,
            pathExtension: pathExtension,
            explicit: explicit,
            readsEncodingDeclarations: readsEncodingDeclarations
        )
        format = selected
        decoder = FileTextDecoder(selected.encoding, catalog: selected.allowsFallback ? nil : catalog)
        let body = header.dropFirst(selected.skip)
        try body.withUnsafeBytes { bytes in
            try decoder?.consume(bytes)
        }
        header.removeAll()
    }

    /// 业务作用：身份复验后完成末尾字符；只有缺少证据的 UTF-8 试读失败才能采用用户指定的回退。
    /// 参数说明:
    /// - original: 同一已复验读取的全部原字节。
    /// - fallbackEncoding: 用户明确选定的受支持传统回退代码页。
    /// - permit: 文件请求继续执行的权限。
    /// 返回：严格解码的完整正文及编码来源，非法、未知或取消时整体失败。
    mutating func finish(
        original: Data,
        fallbackEncoding: TextEncoding?,
        permit: @Sendable () -> Bool
    ) throws -> (tree: PieceTree, encoding: TextEncoding, inferred: Bool) {
        do {
            if let failure {
                throw failure
            }
            if format == nil {
                try readFormat()
            }
            guard let format else {
                throw UnidentifiedFileEncoding()
            }
            let tree: PieceTree
            if let streamed = try decoder?.finish() {
                tree = streamed
            }
            else {
                tree = PieceTree(
                    try format.encoding.decode(Data(original.dropFirst(format.skip)), catalog: catalog)
                )
            }
            return (tree, format.encoding, format.inferred)
        }
        catch {
            // 已采用 BOM、声明或用户显式编码时，错误必须保留该入口的原因。
            guard format?.allowsFallback == true else {
                throw error
            }
            guard permit() else {
                throw CancellationError()
            }
            guard let fallbackEncoding else {
                throw UnidentifiedFileEncoding()
            }
            guard TextEncoding.legacyFileFallbacks.contains(fallbackEncoding),
                var fallback = FileTextDecoder(fallbackEncoding, catalog: catalog)
            else {
                throw NateError.message("配置的文件回退编码不受支持。")
            }
            // 回退复用已经复验的原字节，禁止按当前路径再次读取并拼进先前的磁盘基线。
            decoder = nil
            try original.withUnsafeBytes { bytes in
                for start in stride(from: 0, to: bytes.count, by: FileStorage.readBlockBytes) {
                    guard permit() else {
                        throw CancellationError()
                    }
                    let end = start + min(FileStorage.readBlockBytes, bytes.count - start)
                    try fallback.consume(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
                }
            }
            return (try fallback.finish(), fallbackEncoding, true)
        }
    }
}
