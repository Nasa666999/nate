import Foundation

public struct SubwordNavigation {
    private enum Kind {
        case lower
        case upper
        case digits
        case punctuation
        case whitespace
        case nonASCII
        case other
    }

    private struct Unit {
        let range: ByteRange
        let kind: Kind
        let separator: Bool
    }

    private let text: PieceTree
    private let settings: WordBoundarySettings
    private var navigation: GraphemeNavigation

    /// 业务作用：同一次词内跳转的全部光标读取相同原文和词字符规则，共享完整字形扫描额度。
    /// 参数说明:
    /// - text: 当前操作固定的原字节树。
    /// - settings: 默认及用户启用的附加词字符。
    /// 返回：可复用的词内方向导航，无法建立字形边界预算时失败。
    public init(text: PieceTree, settings: WordBoundarySettings) throws {
        self.text = text
        self.settings = settings
        navigation = try GraphemeNavigation(text: text)
    }

    /// 业务作用：按大小写、数字和词内分隔移动，保持组合字形、连写序列及 CRLF 的完整性。
    /// 参数说明:
    /// - position: 最新光标的原 UTF-8 标量端点。
    /// - forward: 朝右侧原文求下一词段时为真。
    /// 返回：实际移动后的完整字形边界；源端点无效或共享预算耗尽时抛错。
    public mutating func destination(from position: Int, forward: Bool) throws -> Int {
        if forward {
            return try next(from: position)
        }
        return try previous(from: position)
    }

    /// 业务作用：缩写后的大写起始字母保留给后面的词段，下划线和附加词内标点随下一词段处理。
    /// 参数说明:
    /// - position: 完整正文中的实际光标端点。
    /// 返回：下一词段的原始结束；读到文末时停在真实文末。
    private mutating func next(from position: Int) throws -> Int {
        var current = try unit(at: position, forward: true)
        while let separator = current, separator.separator {
            current = try unit(at: separator.range.upper, forward: true)
        }
        guard let first = current else {
            return text.byteCount
        }
        guard first.kind != .other else {
            return first.range.upper
        }
        var last = first
        var following = try unit(at: last.range.upper, forward: true)
        let kind = first.kind == .upper && following?.kind == .lower ? .lower : first.kind
        while let candidate = following, candidate.kind == kind {
            last = candidate
            following = try unit(at: last.range.upper, forward: true)
        }
        if kind == .upper, following?.kind == .lower {
            return last.range.lower
        }
        return last.range.upper
    }

    /// 业务作用：反向先跨各类词内分隔，标题式大小写把词首的一个大写字母保留在当前词段。
    /// 参数说明:
    /// - position: 最新光标的合法原字符端点。
    /// 返回：前一词段起点；读到文首时停在真实文首。
    private mutating func previous(from position: Int) throws -> Int {
        var current = try unit(at: position, forward: false)
        while let separator = current, separator.separator {
            current = try unit(at: separator.range.lower, forward: false)
        }
        guard let first = current else {
            return 0
        }
        guard first.kind != .other else {
            return first.range.lower
        }
        var last = first
        var preceding = try unit(at: last.range.lower, forward: false)
        while let candidate = preceding, candidate.kind == first.kind {
            last = candidate
            preceding = try unit(at: last.range.lower, forward: false)
        }
        if first.kind == .lower, let preceding, preceding.kind == .upper {
            return preceding.range.lower
        }
        return last.range.lower
    }

    /// 业务作用：以原生词段用的 ASCII 类别划分文字，同时让每次结果消费一个完整扩展字形。
    /// 参数说明:
    /// - position: 当前合法原字节端点，必要时包含一个已有的字形内部端点。
    /// - forward: 取当前端点右侧字形为真，左侧为假。
    /// 返回：同一真实字形的原范围和词类别；已达文档边界时为空。
    private mutating func unit(at position: Int, forward: Bool) throws -> Unit? {
        let range = try navigation.range(at: position, forward: forward)
        guard !range.isEmpty, let leading = text.byte(at: range.lower) else {
            return nil
        }
        let kind: Kind
        switch leading {
        case 97...122:
            kind = .lower
        case 65...90:
            kind = .upper
        case 48...57:
            kind = .digits
        case 33...47, 58...64, 91...96, 123...126:
            kind = .punctuation
        case 9...13, 32:
            kind = .whitespace
        case 128...255:
            kind = .nonASCII
        default:
            kind = .other
        }
        return Unit(
            range: range,
            kind: kind,
            separator: kind == .punctuation && settings.contains(UInt32(leading))
        )
    }
}
