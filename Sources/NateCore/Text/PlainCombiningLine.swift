import Foundation

public struct PlainCombiningLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    public let cellCount: Int
    public let independentScalars: [UInt16]
    public let combiningPairs: [UInt32]
    public let combiningTriples: [UInt64]
    public let tabWidth: Int?
    let containsASCIIPunctuation: Bool
    let containsHan: Bool

    private struct Position: Sendable {
        var byte = 0
        var character = 0
        var cell = 0
    }

    private enum Qualification: Error {
        case unsupported
    }

    private static let interval = 2048
    private static let pairs: Set<UInt32> = {
        let ranges: [ClosedRange<UInt32>] = [0xC0...0x17F, 0x386...0x3CE, 0x400...0x481]
        let latinMarks: Set<UInt16> = [0x300, 0x301, 0x302, 0x303, 0x308, 0x30A, 0x327]
        return Set(
            ranges.joined().compactMap { value in
                guard let scalar = UnicodeScalar(value) else {
                    return nil
                }
                let units = Array(String(scalar).decomposedStringWithCanonicalMapping.utf16)
                guard units.count == 2 else {
                    return nil
                }
                let base = units[0]
                let mark = units[1]
                let asciiLetter = (65...90).contains(base) || (97...122).contains(base)
                let supported =
                    asciiLetter
                    ? latinMarks.contains(mark)
                    : PlainNarrowUnicodeLine.contains(base) && (0x300...0x33F).contains(mark)
                return supported ? UInt32(base) << 16 | UInt32(mark) : nil
            }
        )
    }()
    private static let triples: Set<UInt64> = {
        let ranges: [ClosedRange<UInt32>] = [0x1E00...0x1EFF, 0x1F00...0x1FFF, 0x400...0x481]
        return Set(
            ranges.joined().compactMap { value in
                guard let scalar = UnicodeScalar(value) else {
                    return nil
                }
                let units = Array(String(scalar).decomposedStringWithCanonicalMapping.utf16)
                guard units.count == 3, units.dropFirst().allSatisfy({ (0x300...0x36F).contains($0) }) else {
                    return nil
                }
                let base = units[0]
                guard
                    (65...90).contains(base) || (97...122).contains(base)
                        || PlainNarrowUnicodeLine.contains(base)
                else {
                    return nil
                }
                return UInt64(base) << 32 | UInt64(units[1]) << 16 | UInt64(units[2])
            }
        )
    }()

    private let text: PieceTree
    private let sourceIdentity: UUID
    private let checkpoints: [Position]

    /// 业务作用：确认有规范分解依据的拉丁、希腊和西里尔组合，用稀疏索引保留完整字形、UTF-16 和原字节。
    /// 参数说明:
    /// - source: 当前视图的固定原文。
    /// - range: 不含物理结束符的完整逻辑行。
    /// - tabWidth: 当前语言采用的实际制表间隔。
    /// - requiresHan: 混排资格必须包含由第二种实测字体呈现的独立汉字时为真。
    /// - deadline: 此行原文及其它排版资格检查共用的截止。
    /// 返回：全部单元可定位且确实含组合字形时交付索引。未知组合或方向控制不取得资格。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        tabWidth: Int = 4,
        requiresHan: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws {
        guard range.lower >= 0, range.upper > range.lower, range.upper <= source.byteCount,
            range.count <= ASCIITabColumns.maximumBytes, source.isBoundary(range.lower),
            source.isBoundary(range.upper), (1...32).contains(tabWidth)
        else {
            return nil
        }
        let text = try source.slicing(range)
        guard text.byteCount > text.utf16Count else {
            return nil
        }
        var position = Position()
        var checkpoints = [position]
        var independent: Set<UInt16> = []
        var combinations: Set<UInt32> = []
        var doubleMarks: Set<UInt64> = []
        var precedingBase: UInt16?
        var pendingPair: UInt32?
        var glyphs = 0
        var containsTab = false
        var hasPunctuation = false
        var foundHan = false
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                try Self.check(deadline)
                let bytes = chunk.bytes()
                var offset = 0
                while offset < bytes.count {
                    let leading = bytes[offset]
                    let ascii = (32...126).contains(leading)
                    let tab = leading == 9
                    let size = Self.scalarSize(leading)
                    guard size > 0, offset + size <= bytes.count, size != 1 || ascii || tab else {
                        throw Qualification.unsupported
                    }
                    let scalar: UInt16
                    switch size {
                    case 1:
                        scalar = UInt16(leading)
                    case 2:
                        scalar = UInt16(leading & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                    default:
                        scalar =
                            UInt16(leading & 15) << 12
                            | UInt16(bytes[offset + 1] & 63) << 6
                            | UInt16(bytes[offset + 2] & 63)
                    }
                    if Self.isMarkLead(leading) {
                        // 分块可以落在任意两个标量间。取得下一个基字母或第二个附标后才确认完整组合。
                        if let pair = pendingPair {
                            let triple = UInt64(pair) << 16 | UInt64(scalar)
                            guard Self.triples.contains(triple) else {
                                throw Qualification.unsupported
                            }
                            doubleMarks.insert(triple)
                            pendingPair = nil
                        }
                        else {
                            guard let base = precedingBase else {
                                throw Qualification.unsupported
                            }
                            pendingPair = UInt32(base) << 16 | UInt32(scalar)
                            precedingBase = nil
                        }
                    }
                    else {
                        if let pair = pendingPair {
                            guard Self.pairs.contains(pair) else {
                                throw Qualification.unsupported
                            }
                            combinations.insert(pair)
                            pendingPair = nil
                        }
                        if size == 2 {
                            guard PlainNarrowUnicodeLine.contains(scalar) else {
                                throw Qualification.unsupported
                            }
                            independent.insert(scalar)
                        }
                        else if size == 3 {
                            // 汉字只取得独立字形资格，附标只能依附通过规范组合验证的窄字母。
                            guard requiresHan, PlainHanLine.usesHanFont(scalar) else {
                                throw Qualification.unsupported
                            }
                            foundHan = true
                        }
                        if glyphs > 0, glyphs.isMultiple(of: Self.interval) {
                            checkpoints.append(position)
                        }
                        containsTab = containsTab || tab
                        if ascii, leading != 32, !PieceNode.isASCIIAlphanumeric(leading) {
                            hasPunctuation = true
                        }
                        position.cell += ASCIITabColumns.advance(
                            for: leading,
                            from: position.cell,
                            tabWidth: tabWidth
                        )
                        glyphs += 1
                        precedingBase = size == 3 ? nil : scalar
                    }
                    offset += size
                    position.byte += size
                    position.character += 1
                }
            }
            if let pair = pendingPair {
                guard Self.pairs.contains(pair) else {
                    throw Qualification.unsupported
                }
                combinations.insert(pair)
            }
        }
        catch Qualification.unsupported {
            return nil
        }
        try Self.check(deadline)
        guard foundHan == requiresHan, !combinations.isEmpty || !doubleMarks.isEmpty else {
            return nil
        }
        checkpoints.append(position)
        self.text = text
        self.range = range
        sourceIdentity = source.sourceIdentity
        characterCount = position.character
        cellCount = position.cell
        independentScalars = independent.sorted()
        combiningPairs = combinations.sorted()
        combiningTriples = doubleMarks.sorted()
        self.tabWidth = containsTab ? tabWidth : nil
        containsASCIIPunctuation = hasPunctuation
        containsHan = foundHan
        self.checkpoints = checkpoints
    }

    /// 业务作用：排版与编辑只接受同一原文根及实际制表网格的组合字形证据。
    /// 参数说明:
    /// - source: 当前视图或编辑请求使用的完整正文。
    /// - width: 当前语言采用的真实制表列数。
    /// 返回：原文及实际使用的制表网格一致时为真。
    public func matches(_ source: PieceTree, tabWidth width: Int = 4) -> Bool {
        sourceIdentity == source.sourceIdentity && (tabWidth == nil || tabWidth == width)
    }

    /// 业务作用：由实际视觉列取得完整组合字形端点，窗口裁剪不分离字母及附标。
    /// 参数说明:
    /// - cell: 相对逻辑行首的可见字形列。
    /// 返回：不越过目标列的相对 UTF-16 边界，Tab 内部返回该 Tab 的左端。
    public func character(atCell cell: Int) -> Int? {
        guard (0...cellCount).contains(cell) else {
            return nil
        }
        if cell == cellCount {
            return characterCount
        }
        return seek(from: checkpoint(atOrBefore: cell, using: \.cell)) { $0.cell <= cell }.before.character
    }

    /// 业务作用：窗口的 UTF-16 裁剪范围向前收束到实际组合字形边界。
    /// 参数说明:
    /// - character: 相对完整逻辑行首的原始 UTF-16 偏移。
    /// 返回：可安全裁剪的相对 UTF-16 端点，行外为空。
    public func boundary(atOrBefore character: Int) -> Int? {
        position(atOrBefore: character)?.character
    }

    /// 业务作用：选择可见原字节右端时保留最右处组合字形的全部附标。
    /// 参数说明:
    /// - character: 相对完整逻辑行首的原始 UTF-16 偏移。
    /// 返回：不早于请求的首个完整组合边界，行外为空。
    public func boundary(atOrAfter character: Int) -> Int? {
        guard let bounds = characterBounds(at: character) else {
            return nil
        }
        return bounds.before.character == character ? character : bounds.after?.character
    }

    /// 业务作用：完整行的横向前缀沿原生插入点度量，一个受支持组合只占一列。
    /// 参数说明:
    /// - character: 行内 UTF-16 端点，含基础字母与附标之间的原位置。
    /// 返回：视觉列，簇内位置沿原生插入语义采用右端。行外为空。
    public func cell(at character: Int) -> Int? {
        position(atOrBefore: character).map { character == $0.character ? $0.cell : $0.cell + 1 }
    }

    /// 业务作用：把显示使用的真实 UTF-16 端点换回完整正文中的原字节位置。
    /// 参数说明:
    /// - character: 完整逻辑行内的 UTF-16 端点。
    /// 返回：有效时为绝对原字节位置，超出行范围时为空。
    public func byte(at character: Int) -> Int? {
        text.byteOffset(utf16: character).map { range.lower + $0 }
    }

    /// 业务作用：缩进操作必须在完整组合字形之外取得逻辑列。
    /// 参数说明:
    /// - byte: 完整正文的原字节端点。
    /// 返回：字形边界对应的编辑列。簇内、标量中间及行外位置均为空。
    func cell(atByte byte: Int) -> Int? {
        guard (range.lower...range.upper).contains(byte),
            let character = text.utf16Offset(byte: byte - range.lower),
            let position = position(atOrBefore: character), position.character == character
        else {
            return nil
        }
        return position.cell
    }

    /// 业务作用：定位请求字符附近的稀疏检查点，最多解码一个有限区间。
    /// 参数说明:
    /// - character: 相对行首的原始 UTF-16 端点。
    /// 返回：不越过请求字符的完整组合边界，行外为空。
    private func position(atOrBefore character: Int) -> Position? {
        characterBounds(at: character)?.before
    }

    /// 业务作用：同时确认 UTF-16 请求位置两侧的完整组合端点，调用者可以向任一方向裁剪。
    /// 参数说明:
    /// - character: 相对行首的原始 UTF-16 端点。
    /// 返回：最近的前侧边界和可用的后侧边界，行外为空。
    private func characterBounds(at character: Int) -> (before: Position, after: Position?)? {
        guard (0...characterCount).contains(character) else {
            return nil
        }
        return seek(from: checkpoint(atOrBefore: character, using: \.character)) { $0.character <= character }
    }

    /// 业务作用：组合索引与换行扫描共用已确认的附标首字节范围，避免分割原字形。
    /// 参数说明:
    /// - byte: 当前 UTF-8 标量的首字节。
    /// 返回：属于附标候选区时为真；扫描资格仍需确认完整原始序列。
    static func isMarkLead(_ byte: UInt8) -> Bool {
        byte == 204 || byte == 205
    }

    /// 业务作用：按实际字形列或 UTF-16 端点查找同一个原字节检查点区间。
    /// 参数说明:
    /// - value: 已收束到完整原行的目标坐标。
    /// - coordinate: 本次采用的单调检查点坐标。
    /// 返回：目标位置之前最近的合法检查点编号。
    private func checkpoint(atOrBefore value: Int, using coordinate: KeyPath<Position, Int>) -> Int {
        var lower = 0
        var upper = checkpoints.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if checkpoints[middle][keyPath: coordinate] <= value {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        return lower
    }

    /// 业务作用：在已确认且不截断组合字形的检查点区间内解码原字节。
    /// 参数说明:
    /// - checkpoint: 请求坐标前的已验证检查点编号。
    /// - fits: 给定下一完整边界是否仍处于请求坐标内。
    /// 返回：最后一个不越过请求的边界和可用的首个后继边界。
    private func seek(
        from checkpoint: Int,
        fits: (Position) -> Bool
    ) -> (before: Position, after: Position?) {
        var position = checkpoints[checkpoint]
        guard checkpoint + 1 < checkpoints.count else {
            return (position, nil)
        }
        let base = position.byte
        let end = checkpoints[checkpoint + 1].byte
        let bytes = text.bytes(in: ByteRange(base, end))
        while position.byte < end {
            let local = position.byte - base
            var end = local + Self.scalarSize(bytes[local])
            var characters = 1
            while end < bytes.count, Self.isMarkLead(bytes[end]) {
                end += 2
                characters += 1
            }
            let next = Position(
                byte: base + end,
                character: position.character + characters,
                cell: position.cell
                    + ASCIITabColumns.advance(for: bytes[local], from: position.cell, tabWidth: tabWidth ?? 4)
            )
            guard fits(next) else {
                return (position, next)
            }
            position = next
        }
        return (position, nil)
    }

    /// 业务作用：恢复已验证的 BMP 标量字节宽度，使完整组合端点不跨越后继汉字。
    /// 参数说明:
    /// - leading: 固定原文中的候选标量首字节。
    /// 返回：可接受的 UTF-8 首字节宽度，超出当前资格范围时为零。
    private static func scalarSize(_ leading: UInt8) -> Int {
        if leading < 128 {
            return 1
        }
        if (194...223).contains(leading) {
            return 2
        }
        if (224...239).contains(leading) {
            return 3
        }
        return 0
    }

    /// 业务作用：扫描取消或超过时限时撤销整行资格，局部证据不能授予远端排版。
    /// 参数说明:
    /// - deadline: 同一原文准备动作的整体截止。
    /// 返回：有效时继续。取消或超过时限时抛出错误。
    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长组合字形行测量超过五秒预算。")
        }
    }
}
