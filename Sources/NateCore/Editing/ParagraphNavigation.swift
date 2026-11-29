import Foundation

public struct ParagraphNavigation {
    private let text: PieceTree
    private var remainingLines = 100_000
    private var remainingBytes = 1_048_576

    /// 业务作用：同一次段落导航的所有光标使用同一份原文和共同扫描预算。
    /// 参数说明:
    /// - text: 执行命令时的固定正文。
    /// 返回：能够解析当前正文段落边界且不会改变原文的导航状态。
    public init(text: PieceTree) {
        self.text = text
    }

    /// 业务作用：以空行或只含 ASCII 空格与 Tab 的物理行为分隔，按实际方向移动到段落边界。
    /// 参数说明:
    /// - position: 当前光标的合法原字节位置。
    /// - forward: 向后寻找下一段时为真，向前寻找当前或上一段时为假。
    /// 返回：目标段落的原字节起点或文档边界；非法位置、取消和扫描超限均报错。
    public mutating func destination(from position: Int, forward: Bool) throws -> Int {
        try Task.checkCancellation()
        guard text.isBoundary(position), text.byte(at: position - 1) != 13 || text.byte(at: position) != 10
        else {
            throw NateError.invalidRange
        }
        var line = text.lineNumber(at: position)
        if forward {
            while line < text.lineCount, try !isBlank(line) {
                line += 1
            }
            while line < text.lineCount, try isBlank(line) {
                line += 1
            }
            return text.lineStart(line)
        }
        if position == text.lineStart(line) {
            line -= 1
        }
        while line >= 0, try isBlank(line) {
            line -= 1
        }
        while line >= 0, try !isBlank(line) {
            line -= 1
        }
        return text.lineStart(line + 1)
    }

    /// 业务作用：仅凭受限原字节判断当前物理行是否能作为段落分隔符，不展开整份长行。
    /// 参数说明:
    /// - line: 同一正文内实际存在的物理行。
    /// 返回：排除原换行后只含空格与 Tab 时为真；预算不足时保留调用者原选择。
    private mutating func isBlank(_ line: Int) throws -> Bool {
        // 所有光标共用预算，不能在前一选择已更新后才发现后一个超长分隔范围不完整。
        guard remainingLines > 0 else {
            throw NateError.message("按段落导航超过物理行扫描预算，原选择保持不变。")
        }
        if remainingLines.isMultiple(of: 128) {
            try Task.checkCancellation()
        }
        remainingLines -= 1
        let range = text.lineRange(line, includeEnding: false)
        var offset = range.lower
        while offset < range.upper {
            try Task.checkCancellation()
            guard remainingBytes > 0 else {
                throw NateError.message("按段落导航超过空白扫描预算，原选择保持不变。")
            }
            let page = offset == range.lower ? 64 : 4096
            let end = min(range.upper, offset + min(page, remainingBytes))
            let prefix = text.bytes(in: ByteRange(offset, end))
            if let index = prefix.firstIndex(where: { $0 != 9 && $0 != 32 }) {
                remainingBytes -= index + 1
                return false
            }
            remainingBytes -= prefix.count
            offset = end
        }
        return true
    }
}
