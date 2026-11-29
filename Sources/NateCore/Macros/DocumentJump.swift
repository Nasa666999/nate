import Foundation

public enum DocumentJump: Codable, Equatable, Sendable {
    case line(Int, column: Int)
    case byteOffset(Int)

    /// 业务作用：严格区分逻辑行列和 UTF-8 偏移，避免不完整字段被忽略后跳到意外目标。
    /// 参数说明:
    /// - input: 用户输入的行号、行列或明确以前导 @ 表示的字节偏移。
    /// 返回：唯一完整的导航动作，空值、符号、溢出或多余字段整体失败。
    public init(_ input: String) throws {
        guard input.utf8.count <= 128 else {
            throw NateError.message("跳转位置超过 128 字节。")
        }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "@", let offset = Self.number(value.dropFirst()) {
            self = .byteOffset(offset)
            return
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1, let row = Self.number(parts[0]), row > 0 {
            self = .line(row, column: 1)
            return
        }
        if parts.count == 2, let row = Self.number(parts[0]), row > 0,
            let column = Self.number(parts[1]), column > 0
        {
            self = .line(row, column: column)
            return
        }
        throw NateError.message("请用行号、行号:列号或 @字节偏移。行号与列号从 1 开始，偏移从 0 开始。")
    }

    /// 业务作用：直接调用和宏归档也必须校验具体位置，不能借助解码绕过输入约束。
    /// 参数说明: 无。
    /// 返回：明确有效的正行列或非负字节偏移通过；非法值拒绝整个动作。
    public func validate() throws {
        switch self {
        case .line(let row, let column):
            guard row > 0, column > 0 else {
                throw NateError.invalidRange
            }
        case .byteOffset(let offset):
            guard offset >= 0 else {
                throw NateError.invalidRange
            }
        }
    }

    /// 业务作用：将语义位置解析到当前固定正文，行列采用完整字形，字节不能落在标量或 CRLF 内部。
    /// 参数说明:
    /// - text: 该跳转已固定的实际正文树。
    /// 返回：精确 UTF-8 光标边界；行列沿用文末或行末限位，非法字节和字形证据不足时失败。
    public func offset(in text: PieceTree) throws -> Int {
        try validate()
        switch self {
        case .byteOffset(let offset):
            // 字节导航不能把一对已经存在的物理行尾拆为两个独立位置。
            guard text.isBoundary(offset),
                offset == 0 || text.byte(at: offset - 1) != 13
                    || text.byte(at: offset) != 10
            else {
                throw NateError.message("字节偏移超出正文，或位于 UTF-8 标量、CRLF 内部。")
            }
            return offset
        case .line(let row, let column):
            let line = text.lineRange(min(row, text.lineCount) - 1, includeEnding: false)
            guard column > 1, !line.isEmpty else {
                return line.lower
            }
            if column - 1 >= line.count {
                return line.upper
            }
            let requested = column - 1
            if text.isPrintableASCII(in: line) {
                return line.lower + requested
            }
            var navigator = try GraphemeNavigation(text: text)
            var cursor = line.lower
            for _ in 0..<requested {
                cursor = try navigator.boundary(from: cursor, forward: true)
                if cursor >= line.upper {
                    return line.upper
                }
            }
            return cursor
        }
    }

    /// 业务作用：界面输入位置只接纳十进制 ASCII 数字，溢出不能模糊转为其它有效位置。
    /// 参数说明:
    /// - value: 恰好一个由边界分隔的原始数字字段。
    /// 返回：可由当前平台安全表示的非负整数；任何其它字段为空。
    private static func number(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
            return nil
        }
        return Int(value)
    }
}
