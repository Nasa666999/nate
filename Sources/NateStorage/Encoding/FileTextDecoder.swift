import Foundation
import NateCore

struct FileDecodingFormat {
    let encoding: TextEncoding
    let skip: Int
    let inferred: Bool
    let allowsFallback: Bool
}

struct FileTextDecoder {
    private let encoding: TextEncoding
    private let table: LegacyCodePage?
    private let catalog: LegacyCodecCatalog?
    private let checksCanonicalBytes: Bool
    private var fragments: [PieceTree] = []
    private var pending = Data()
    private var offset = 0
    private(set) var firstNoncanonicalByte: Int?

    /// 业务作用：固定流式文件解释的具体规则；额外显式系统代码页仍使用其完整原文转换语义。
    /// 参数说明:
    /// - encoding: 已选的具体代码页，BOM 已由文件首部处理。
    /// - catalog: 随包严格映射。
    /// - checksCanonicalBytes: 核对原字节能否逐字节回写时仅记录差异位置，无需累积旧正文树。
    /// 返回：已支持连续分块的解码器；状态未知的额外系统编码返回空。
    init?(_ encoding: TextEncoding, catalog: LegacyCodecCatalog?, checksCanonicalBytes: Bool = false) {
        let table = catalog?.table(for: encoding.codePage)
        guard table != nil || TextEncoding.available.contains(where: { $0.codePage == encoding.codePage })
        else {
            return nil
        }
        self.encoding = encoding
        self.table = table
        self.catalog = catalog
        self.checksCanonicalBytes = checksCanonicalBytes
    }

    /// 业务作用：只向正文树追加完整字符，尚未完成的序列留到下一次原字节读取。
    /// 参数说明:
    /// - bytes: 属于同一文件描述符的下一块原字节，调用结束后不再持有其缓冲区。
    /// 返回：完整部分进入未发布正文；发现非法字节时拒绝此次解码。
    mutating func consume(_ bytes: UnsafeRawBufferPointer) throws {
        guard !bytes.isEmpty else {
            return
        }
        var data = pending
        data.append(contentsOf: bytes)
        try decode(data, last: false)
    }

    /// 业务作用：只有最终原字节也合法才交付合并后的正文，截断序列不会成为替代字符。
    /// 参数说明: 无。
    /// 返回：按原顺序拼接的完整正文；末尾非法时失败。
    mutating func finish() throws -> PieceTree {
        if !pending.isEmpty {
            try decode(pending, last: true)
        }
        return PieceTree.joining(fragments)
    }

    /// 业务作用：按固定代码页解释有界数据块并记录绝对原字节进度。
    /// 参数说明:
    /// - data: 已拼接上次未完成前缀的连续原字节。
    /// - last: 只有确认文件已结束时才能为真。
    /// 返回：追加完整字符，刷新最多一个未完成序列；非法输入整体失败。
    private mutating func decode(_ data: Data, last: Bool) throws {
        let decoded: (text: String, consumed: Int)
        if let table {
            let result = try data.withUnsafeBytes { bytes in
                try table.decode(
                    bytes.bindMemory(to: UInt8.self),
                    page: encoding.codePage,
                    offset: offset,
                    last: last,
                    checksCanonicalBytes: checksCanonicalBytes
                )
            }
            firstNoncanonicalByte = firstNoncanonicalByte ?? result.firstNoncanonicalByte
            decoded = (result.text, result.consumed)
        }
        else {
            let length =
                last ? data.count : data.withUnsafeBytes { completePrefix($0.bindMemory(to: UInt8.self)) }
            let text = length == 0 ? "" : try encoding.decode(data.prefix(length))
            decoded = (text, length)
            if checksCanonicalBytes && length > 0 && firstNoncanonicalByte == nil {
                // 系统实现同样可能有多个字节序列映射到同一字符，按实际严格编码核对已完成的原段。
                let original = data.prefix(length)
                let reencoded = (try? encoding.encode(text, catalog: catalog)) ?? Data()
                if original != reencoded {
                    let equalPrefix = zip(original, reencoded).prefix { $0.0 == $0.1 }.count
                    firstNoncanonicalByte = offset + equalPrefix
                }
            }
        }
        if !checksCanonicalBytes && !decoded.text.isEmpty {
            fragments.append(PieceTree(decoded.text))
        }
        offset += decoded.consumed
        pending = Data(data.dropFirst(decoded.consumed))
    }

    /// 业务作用：只定位可交给现有严格转换器的完整前缀，字节是否合法仍由实际代码页验证。
    /// 参数说明:
    /// - bytes: 从已确认字符边界开始的原序列。
    /// 返回：完整前缀字节数；长度在块内未闭合的字符保留到下一块。
    private func completePrefix(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        switch encoding.codePage {
        case 65001:
            let first = max(0, bytes.count - 3)
            for index in (first..<bytes.count).reversed() where bytes[index] & 0xC0 != 0x80 {
                let lead = bytes[index]
                let width: Int
                switch lead {
                case 0xC2...0xDF: width = 2
                case 0xE0...0xEF: width = 3
                case 0xF0...0xF4: width = 4
                default: width = 1
                }
                return bytes.count - index < width ? index : bytes.count
            }
            return bytes.count
        case 1200, 1201:
            let end = bytes.count & ~1
            guard end >= 2 else {
                return 0
            }
            let highByte = bytes[encoding.codePage == 1200 ? end - 1 : end - 2]
            return (0xD8...0xDB).contains(highByte) ? end - 2 : end
        case 932, 936, 949, 950, 51949, 54936:
            return multibytePrefix(bytes)
        default:
            return bytes.count
        }
    }

    /// 业务作用：定位系统东亚代码页的字符边界，使严格转换器可跨块读取原双字节和 GB18030 四字节序列。
    /// 参数说明:
    /// - bytes: 一次连续系统代码页输入。
    /// 返回：已形成完整字节组的前缀长度，合法映射随后由严格转换器检查。
    private func multibytePrefix(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let lead: Bool
            switch encoding.codePage {
            case 932:
                lead = (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
            case 51949:
                lead = (0xA1...0xFE).contains(byte)
            default:
                lead = (0x81...0xFE).contains(byte)
            }
            if !lead {
                index += 1
                continue
            }
            guard index + 1 < bytes.count else {
                break
            }
            let width = encoding.codePage == 54936 && (0x30...0x39).contains(bytes[index + 1]) ? 4 : 2
            guard bytes.count - index >= width else {
                break
            }
            index += width
        }
        return index
    }
}
