import NateCore

struct GDScriptWarningState: Equatable, Sendable {
    var line: Int
    var skipsNextLineStart = false
    var pending: Int?
}

struct GDScriptIndentationWarnings {
    private let tree: PieceTree
    private let origin: Int
    var state: GDScriptWarningState
    private(set) var ranges: [ByteRange] = []

    /// 业务作用：把缩进警示绑定到原文本及该词法检查点的实际读头。
    /// 参数说明:
    /// - tree: 当前扫描使用的完整不可变正文。
    /// - origin: 当前词法行组在正文中的实际字节起点。
    /// - state: 同一正文前一行组结算后的警示状态。
    /// 返回：按连续行组复用原生检测位置的独立呈现证据。
    init(tree: PieceTree, origin: Int, state: GDScriptWarningState?) {
        self.tree = tree
        self.origin = origin
        self.state = state ?? GDScriptWarningState(line: tree.lineNumber(at: origin))
    }

    /// 业务作用：只有原生扫描进入真实物理行首时比较本行与上一行的共同水平空白。
    /// 参数说明:
    /// - offset: 进入实际行首时扫描器使用的行组内偏移。
    /// - budget: 词法、前缀比较及呈现共同拥有的额度。
    /// 返回：记录同行实际警示起点，跨过行首的字面处理继续保留先前证据。
    mutating func beginsLine(at offset: Int, budget: inout ANSILexingBudget) throws -> Bool {
        if state.skipsNextLineStart {
            state.skipsNextLineStart = false
            return false
        }
        state.pending = nil
        if state.line > 0, state.line < tree.lineCount {
            let current = tree.lineRange(state.line, includeEnding: false)
            let previous = tree.lineRange(state.line - 1, includeEnding: false)
            let comparable = min(current.count, previous.count)
            for index in 0..<comparable {
                try budget.consume()
                let byte = tree.byte(at: current.lower + index)
                let former = tree.byte(at: previous.lower + index)
                guard (byte == 9 || byte == 32), (former == 9 || former == 32) else {
                    break
                }
                if byte != former {
                    state.pending = origin + offset
                    break
                }
            }
        }
        return true
    }

    /// 业务作用：按原生词法先越过已消费的引号或物理结束符，再确认警示的真实右边界。
    /// 参数说明:
    /// - offset: 词法状态退出后用于判断空白的行组内位置。
    /// 返回：只发布实际原文字节。范围尚无有效结束证据时等待同一来源的后继位置。
    mutating func observes(_ offset: Int) {
        guard let start = state.pending else {
            return
        }
        let position = origin + offset
        guard position <= tree.byteCount else {
            return
        }
        if position < tree.byteCount {
            let next = tree.byte(at: position)
            if next == 9 || next == 32 {
                return
            }
        }
        if position > start {
            ranges.append(ByteRange(start, position))
        }
        state.pending = nil
    }
}
