import Foundation

enum MarkdownPreviewTable {
    enum Alignment: String {
        case natural, left, center, right
    }

    /// 业务作用：按未转义的管道分割表格列，保留代码片段和文字里的转义管道。
    /// 参数说明:
    /// - line: 候选表格物理行。
    /// - acceptsSingleCell: 表格已经建立，允许没有分隔符的单格表体行。
    /// 返回：去除可选外侧分隔符后的单元格，空行或过宽时结束当前表格。
    static func cells(_ line: String, acceptsSingleCell: Bool = false) -> [String]? {
        guard line.utf8.count <= 65_536 else {
            return nil
        }
        let row = line.trimmingCharacters(in: .whitespaces)
        if !row.contains("|") {
            return acceptsSingleCell && !row.isEmpty ? [row] : nil
        }
        var lastBackticks: [Int: String.Index] = [:]
        var search = row.startIndex
        while let start = row[search...].firstIndex(of: "`") {
            let run = row[start...].prefix { $0 == "`" }
            lastBackticks[run.count] = start
            search = run.endIndex
        }
        var cells: [String] = []
        var cell = ""
        var isEscaped = false
        var code = 0
        var separated = false
        var cursor = row.startIndex
        while cursor < row.endIndex {
            let character = row[cursor]
            if character == "`", code != 0 || !isEscaped {
                let fence = row[cursor...].prefix { $0 == "`" }
                let length = fence.count
                if code == 0, let last = lastBackticks[length], last > cursor {
                    // 只有确认存在同长度的结束标记，代码片段才对列分隔符生效。
                    code = length
                }
                else if code == length {
                    code = 0
                }
                cell += fence
                cursor = fence.endIndex
                isEscaped = false
                continue
            }
            if character == "|", isEscaped {
                // 管道转义属于表格语法，先去掉转义字符，代码样式才能收到真正的单元格文字。
                cell.removeLast()
                cell.append(character)
            }
            else if character == "|", code == 0 {
                separated = true
                if cursor != row.startIndex {
                    cells.append(cell.trimmingCharacters(in: .whitespaces))
                }
                guard cells.count <= 128 else {
                    return nil
                }
                cell = ""
            }
            else {
                cell.append(character)
            }
            isEscaped = character == "\\" && !isEscaped
            row.formIndex(after: &cursor)
        }
        if !cell.isEmpty {
            cells.append(cell.trimmingCharacters(in: .whitespaces))
        }
        return (separated || acceptsSingleCell) && (1...128).contains(cells.count) ? cells : nil
    }

    /// 业务作用：验证表格分隔单元格并取得该列的对齐方式。
    /// 参数说明:
    /// - cell: 表头下方的一个候选分隔单元格。
    /// 返回：合法分隔符声明的列对齐方式，非法分隔符返回空。
    static func alignment(_ cell: String) -> Alignment? {
        let starts = cell.hasPrefix(":")
        let ends = cell.hasSuffix(":")
        let inner = starts ? cell.dropFirst() : cell[...]
        let dashes = ends ? inner.dropLast() : inner
        guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else {
            return nil
        }
        switch (starts, ends) {
        case (true, true):
            return .center
        case (true, false):
            return .left
        case (false, true):
            return .right
        case (false, false):
            return .natural
        }
    }

    /// 业务作用：生成与表头列数一致的语义化表格行，保留与源码的对应关系。
    /// 参数说明:
    /// - cells: 此行的原文单元格。
    /// - columns: 表头分隔行确定的有序列及对齐方式。
    /// - tag: 由渲染器指定的表头或表体标签。
    /// - line: 当前物理行的零基行号。
    /// - context: 本页的行内解析及资源预算。
    /// 返回：完整表格行，缺列按空单元格补齐。
    static func renderRow(
        _ cells: [String],
        columns: [Alignment],
        tag: String,
        line: Int,
        context: inout MarkdownPreviewPage.Context
    ) throws -> String {
        var row = "<tr data-line=\"\(line)\">"
        for column in columns.indices {
            let value = column < cells.count ? cells[column] : ""
            let alignment = columns[column]
            let style = alignment == .natural ? "" : " class=\"align-\(alignment.rawValue)\""
            row +=
                try "<\(tag)\(style)>" + MarkdownPreviewInline.render(value, context: &context) + "</\(tag)>"
        }
        return row + "</tr>\n"
    }
}
