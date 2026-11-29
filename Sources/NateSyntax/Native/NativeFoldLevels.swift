import NateCore

enum NativeFoldLevels {
    static let numberMask = 4095
    static let whiteFlag = 4096
    static let headerFlag = 8192

    /// 业务作用：把原生逐行层级折叠为同一正文中可隐藏的完整多行范围。
    /// 参数说明:
    /// - metadata: 一个固定原始物理行对应一个原生层级及标志。
    /// - tree: 产生这些层级的同一不可变正文。
    /// - languageName: 已选且可在诊断中展示的内置语言名称。
    /// - compact: 白空行参与折叠；遇到更低层级时让最后一个白空行保留在外层。
    /// - budget: 原生折叠和范围验证共享的额度。
    /// 返回：按行首排序的最多 65536 个范围；来源长度和工作配额不符时抛错。
    static func regions(
        metadata: [Int],
        tree: PieceTree,
        languageName: String,
        compact: Bool = false,
        budget: inout ANSILexingBudget
    ) throws -> [FoldRegion] {
        guard metadata.count == tree.lineCount else {
            throw NateError.invalidRange
        }
        var ends = Array(repeating: metadata.count - 1, count: metadata.count)
        var open: [Int] = []
        for (line, entry) in metadata.enumerated() {
            try budget.consume()
            let level = entry & numberMask
            if !compact || entry & whiteFlag == 0 {
                while let previous = open.last, level <= metadata[previous] & numberMask {
                    var end = line - 1
                    if compact, level < metadata[previous] & numberMask, end > previous,
                        metadata[end] & whiteFlag != 0
                    {
                        end -= 1
                    }
                    ends[previous] = end
                    open.removeLast()
                }
            }
            if entry & headerFlag != 0 {
                open.append(line)
            }
        }
        var result: [FoldRegion] = []
        for (line, entry) in metadata.enumerated() where entry & headerFlag != 0 {
            try budget.consume()
            let end = ends[line]
            if end > line {
                guard result.count < 65_536 else {
                    throw NateError.message("\(languageName) 折叠超过 65536 个完整范围。")
                }
                result.append(
                    FoldRegion(
                        range: ByteRange(tree.lineRange(line).lower, tree.lineRange(end).upper),
                        startLine: line,
                        endLine: end,
                        level: 0
                    )
                )
            }
        }
        // 完整范围及层级先复验再返回，预算或取消失效时不得隐藏部分正文。
        try budget.check()
        return result
    }
}
