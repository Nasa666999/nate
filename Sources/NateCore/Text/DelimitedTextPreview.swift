public struct DelimitedTextPreview: Sendable {
    public enum Dialect: Sendable {
        case csv
        case tsv
        case quotedTSV

        fileprivate var delimiter: UInt8 {
            self == .csv ? 44 : 9
        }

        fileprivate var usesQuotes: Bool {
            self != .tsv
        }
    }

    public static let maximumSourceBytes = 16 * 1_048_576
    private static let maximumFieldBytes = 256 * 1024
    private static let maximumRows = 100_000
    private static let maximumColumns = 256
    private static let maximumCells = 512_000

    private let cells: [String]
    private let rowOffsets: [Int]
    public let columnCount: Int

    public var rowCount: Int {
        rowOffsets.count - 1
    }

    /// 业务作用：把一份固定正文解释成可独立呈现的只读表格，保留空字段、原字节内容和不等长记录。
    /// 参数说明:
    /// - source: 含合法 UTF-8 的不可变正文快照。
    /// - dialect: 用户选定的分隔符及双引号规则。
    /// - deadline: 正文复制与全部记录解析共用的截止。
    /// - permit: 当前请求仍可继续解析时为真。
    /// 返回：全部记录解析成功时生成表格，语法不完整、超量、取消或超时会拒绝整份结果。
    public init(
        source: PieceTree,
        dialect: Dialect,
        deadline: ContinuousClock.Instant,
        permit: @escaping @Sendable () -> Bool = { true }
    ) throws {
        let check = {
            guard permit() else {
                throw CancellationError()
            }
            guard ContinuousClock.now < deadline else {
                throw NateError.message("表格解析超过计算截止。")
            }
        }
        try check()
        // 全文和字段容量先于相应的分配确认，超长源不会以截取的前缀冒充完整表格。
        guard source.byteCount <= Self.maximumSourceBytes else {
            throw NateError.message("表格预览最多读取 16 MiB 正文。")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(source.byteCount)
        try source.forEachChunk { chunk in
            try check()
            bytes.append(contentsOf: chunk.bytes())
        }

        var cells: [String] = []
        var offsets = [0]
        var width = 0
        var index = 0
        if !bytes.isEmpty {
            while true {
                if cells.count & 255 == 0 {
                    try check()
                }
                let rowStart = offsets[offsets.count - 1]
                guard offsets.count <= Self.maximumRows,
                    cells.count - rowStart < Self.maximumColumns, cells.count < Self.maximumCells
                else {
                    throw NateError.message("表格预览最多包含 100000 行、256 列和 512000 个字段。")
                }
                cells.append(try Self.readField(bytes, index: &index, dialect: dialect, check: check))
                if index < bytes.count && bytes[index] == dialect.delimiter {
                    index += 1
                    continue
                }

                offsets.append(cells.count)
                width = max(width, cells.count - rowStart)
                if index == bytes.count {
                    break
                }
                let consumedCR = bytes[index] == 13
                index += 1
                if consumedCR && index < bytes.count && bytes[index] == 10 {
                    index += 1
                }
                // 末尾的真实换行只结束本行，最后一个分隔符仍产生空字段。
                if index == bytes.count {
                    break
                }
            }
        }
        try check()
        self.cells = cells
        rowOffsets = offsets
        columnCount = width
    }

    /// 业务作用：区分原文中的空字段和不等长记录中不存在的列，供表格和字段详情使用。
    /// 参数说明:
    /// - row: 从零开始的逻辑记录位置。
    /// - column: 从零开始的字段位置。
    /// 返回：位置存在时返回字段原值，包括空串；位置无效或该记录缺少该列时为空。
    public func value(row: Int, column: Int) -> String? {
        guard (0..<rowCount).contains(row), column >= 0,
            column < rowOffsets[row + 1] - rowOffsets[row]
        else {
            return nil
        }
        return cells[rowOffsets[row] + column]
    }

    /// 业务作用：只在实际分隔符或完整物理行尾结束普通字段，避免把畸形 CSV 引号当作新列。
    /// 参数说明:
    /// - bytes: 同次解析的完整合法 UTF-8 字节。
    /// - index: 当前字段起点，成功后停在字段结束边界。
    /// - dialect: 本次预览使用的分隔符及引号规则。
    /// - check: 与全文解析共用的取消及截止检查。
    /// 返回：原始字段值或双引号解码值，超量或引号规则不符时拒绝解析。
    private static func readField(
        _ bytes: [UInt8],
        index: inout Int,
        dialect: Dialect,
        check: () throws -> Void
    ) throws -> String {
        if dialect.usesQuotes && index < bytes.count && bytes[index] == 34 {
            return try readQuotedField(bytes, index: &index, delimiter: dialect.delimiter, check: check)
        }
        let start = index
        let delimiter = dialect.delimiter
        while index < bytes.count {
            let byte = bytes[index]
            if byte == delimiter || byte == 13 || byte == 10 {
                break
            }
            guard index - start < maximumFieldBytes else {
                throw NateError.message("表格字段最多包含 256 KiB 原字节。")
            }
            if dialect.usesQuotes && byte == 34 {
                throw NateError.message("UTF-8 字节位置 \(index) 的双引号未出现在字段开头。")
            }
            if index & 4095 == 0 {
                try check()
            }
            index += 1
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    /// 业务作用：在闭合引号前原样保留所有换行和分隔字节，成对双引号只解码为一个字面引号。
    /// 参数说明:
    /// - bytes: 同次解析的完整合法 UTF-8 字节。
    /// - index: 起始双引号位置，成功后停在结束引号后的分隔位置。
    /// - delimiter: 允许紧随闭合引号的列分隔字节。
    /// - check: 与全文解析共用的取消及截止检查。
    /// 返回：完整的字段值；缺少闭合引号或闭合后出现非分隔文字时抛错。
    private static func readQuotedField(
        _ bytes: [UInt8],
        index: inout Int,
        delimiter: UInt8,
        check: () throws -> Void
    ) throws -> String {
        let quote = index
        index += 1
        let start = index
        var value: [UInt8] = []
        var segmentStart = index
        while index < bytes.count {
            if (index - start) & 4095 <= 1 {
                try check()
            }
            let byte = bytes[index]
            let doubled = byte == 34 && index + 1 < bytes.count && bytes[index + 1] == 34
            if byte == 34 && !doubled {
                value.append(contentsOf: bytes[segmentStart..<index])
                index += 1
                // 只有真实字段或记录边界能结束引号字段，防止吞掉闭合引号后的原文。
                if index < bytes.count && bytes[index] != delimiter && bytes[index] != 13
                    && bytes[index] != 10
                {
                    throw NateError.message("UTF-8 字节位置 \(index) 在字段闭合引号后缺少实际分隔符。")
                }
                return String(decoding: value, as: UTF8.self)
            }
            let next = index + (doubled ? 2 : 1)
            guard next - start <= maximumFieldBytes else {
                throw NateError.message("表格字段最多包含 256 KiB 原字节。")
            }
            if doubled {
                value.append(contentsOf: bytes[segmentStart...index])
                segmentStart = next
            }
            index = next
        }
        throw NateError.message("UTF-8 字节位置 \(quote) 的字段引号未闭合。")
    }
}
