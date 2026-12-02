import Foundation

public enum TextCommand: String, Sendable, CaseIterable {
    case uppercase, lowercase, titlecase, sentencecase, invertCase, randomCase
    case trimLeading, trimTrailing, trimBoth, removeEmpty, removeBlank, joinLines
    case tabsToSpaces, spacesToTabs, leadingSpacesToTabs
    case sortAscending, sortDescending, sortIgnoringCase, sortNumeric, sortLength
    case reverseLines, shuffleLines, uniqueLines, uniqueAdjacent
    case duplicate, deleteLines, moveUp, moveDown, insertAbove, insertBelow, indent, outdent
    case eolLF, eolCRLF, eolCR, maskBlocks, maskDots

    /// 业务作用：掩盖命令的编辑权限只来自真实正文选区，普通转换的全文规则不能用于掩盖。
    /// 参数说明: 无。
    /// 返回：命令需要实际非空选区时为真。
    public var isSelectionMask: Bool {
        self == .maskBlocks || self == .maskDots
    }

    /// 业务作用：标记三种需要实际逻辑列和单一普通选择的制表转换。
    /// 参数说明: 无。
    /// 返回：命令需要按当前语言制表位替换空白时为真。
    public var isTabConversion: Bool {
        self == .tabsToSpaces || self == .spacesToTabs || self == .leadingSpacesToTabs
    }

    /// 业务作用：选择可按当前文件格式保存的掩盖符，正文格式与 BOM 随文档保留。
    /// 参数说明:
    /// - codePage: 当前文档的持久化代码页。
    /// 返回：Unicode 文件采用块或圆点，传统代码页采用可保存的 ASCII 字符。
    func maskSymbol(codePage: UInt32) -> String {
        switch codePage {
        case 65001, 1200, 1201:
            self == .maskBlocks ? "█" : "●"
        default:
            self == .maskBlocks ? "#" : "."
        }
    }

    /// 业务作用：菜单、宏与纯文本转换共享显式行尾目标。
    /// 参数说明: 无。
    /// 返回：指定的物理行尾，其他文本命令为空。
    public var lineEndingTarget: LineEnding? {
        switch self {
        case .eolLF: return .lf
        case .eolCRLF: return .crlf
        case .eolCR: return .cr
        default: return nil
        }
    }
}

public enum LineEditCommand: String, Sendable, CaseIterable {
    case moveLineUp
    case moveLineDown
    case blankAbove
    case blankBelow

    /// 业务作用：菜单与宏详情以同一名称解释针对主选区物理行的操作。
    /// 参数说明: 无。
    /// 返回：对应的显示名称，归档仍使用稳定命令标识。
    public var title: String {
        switch self {
        case .moveLineUp: return "上移行"
        case .moveLineDown: return "下移行"
        case .blankAbove: return "上方插入空行"
        case .blankBelow: return "下方插入空行"
        }
    }
}

public enum CommentEditCommand: String, Sendable {
    case line = "comment"
    case block = "blockComment"

    /// 业务作用：编辑菜单和宏预览统一说明行注释或块注释意图。
    /// 参数说明: 无。
    /// 返回：对应的显示名称，归档保留稳定命令标识。
    public var title: String {
        switch self {
        case .line: return "切换行注释"
        case .block: return "块注释"
        }
    }
}

public enum MatchSelectionCommand: String, Sendable {
    case all = "selectMatches"
    case next = "addMatch"
    case skip = "skipMatch"
    case removeLast = "removeMatchSelection"

    /// 业务作用：菜单与宏动作预览用同一名称说明选区将如何改变。
    /// 参数说明: 无。
    /// 返回：当前语义动作的显示名称。
    public var title: String {
        switch self {
        case .all: "选择全部匹配"
        case .next: "追加下一个匹配"
        case .skip: "跳过当前匹配"
        case .removeLast: "撤回最近选区"
        }
    }
}

extension TextCommand {
    /// 业务作用：已有行命令使用与完整排序表单相同的数值、长度和锚点语义。
    /// 参数说明: 无。
    /// 返回：行重排命令对应的明确选项，其它文本命令为空。
    public var lineSortOptions: LineSortOptions? {
        switch self {
        case .sortAscending: return LineSortOptions()
        case .sortDescending: return LineSortOptions(descending: true)
        case .sortIgnoringCase: return LineSortOptions(kind: .ignoringCase)
        case .sortNumeric: return LineSortOptions(kind: .integer)
        case .sortLength: return LineSortOptions(kind: .length)
        case .reverseLines: return LineSortOptions(kind: .reverse)
        case .shuffleLines: return LineSortOptions(kind: .random)
        default: return nil
        }
    }
}

extension DocumentBuffer {
    /// 业务作用：以命令授权的范围执行可撤销文本转换，正文掩盖只接受实际非空选区。
    /// 参数说明:
    /// - command: 用户选择的具体转换。
    /// - tabWidth: 当前语言的视觉 Tab 停靠间距。
    /// - indentWithTabs: 增加缩进是否使用真实 Tab，空格方式使用完整停靠间距。
    /// 返回：实际变更形成一个事务，显式换行转换覆盖全文并保留原行内容的锚点。
    public func perform(_ command: TextCommand, tabWidth: Int = 4, indentWithTabs: Bool = false) throws {
        if command.isSelectionMask {
            try maskSelection(command)
            return
        }
        if command.isTabConversion {
            // 保护期间不为过期来源准备整份正文的空白替换。
            guard !isReadOnly else {
                throw NateError.readOnly
            }
            guard !isEditingSuspended else {
                throw NateError.message("当前文档无法发布制表转换。")
            }
            let transaction = try PreparedTransaction(
                convertingTabsIn: snapshot,
                command: command,
                tabWidth: tabWidth
            )
            if transaction.hasTextEdits {
                try commit(transaction)
            }
            return
        }
        if let target = command.lineEndingTarget {
            let transaction = try PreparedTransaction(
                convertingLineEndingsIn: snapshot,
                to: target,
                name: command.rawValue
            )
            try commit(transaction)
            return
        }
        if let options = command.lineSortOptions {
            let plan = try PreparedLineSort(
                snapshot: snapshot,
                selections: selections,
                options: options,
                marks: markSnapshot,
                bookmarks: bookmarkSnapshot
            )
            try commit(plan.transaction)
            return
        }
        let selections = normalizedSelections()
        let width = max(1, tabWidth)
        let lineCommands: Set<TextCommand> = [
            .trimLeading, .trimTrailing, .trimBoth, .removeEmpty, .removeBlank,
            .joinLines, .sortAscending, .sortDescending, .sortIgnoringCase, .sortNumeric, .sortLength,
            .reverseLines, .shuffleLines, .uniqueLines, .uniqueAdjacent, .deleteLines, .indent, .outdent,
        ]
        var ranges = selections.map(\.range)
        if [.duplicate, .deleteLines, .indent, .outdent].contains(command) && ranges.allSatisfy(\.isEmpty) {
            ranges = ranges.map {
                text.lineRange(text.lineNumber(at: $0.lower))
            }
        }
        else if lineCommands.contains(command) {
            if ranges.allSatisfy(\.isEmpty) {
                ranges = [ByteRange(0, text.byteCount)]
            }
            else {
                ranges = ranges.map {
                    let first = text.lineNumber(at: $0.lower)
                    let last = text.lineNumber(at: max($0.lower, $0.upper - 1))
                    return ByteRange(text.lineStart(first), text.lineRange(last).upper)
                }
            }
        }
        else if ranges.allSatisfy(\.isEmpty) {
            ranges = [ByteRange(0, text.byteCount)]
        }
        var merged: [ByteRange] = []
        for range in ranges.sorted(by: {
            $0.lower < $1.lower
        }) {
            if let last = merged.last, range.lower <= last.upper {
                merged[merged.count - 1] = ByteRange(last.lower, max(last.upper, range.upper))
            }
            else {
                merged.append(range)
            }
        }
        let edits = try merged.map {
            range in
            TextEdit(
                range,
                try TextTransforms.apply(
                    command,
                    to: text.text(in: range),
                    tabWidth: width,
                    indentWithTabs: indentWithTabs
                )
            )
        }
        try commit(edits, name: command.rawValue)
    }
}

public enum TextTransforms {
    /// 业务作用：将文本按真实换行分割，行内容和行终止符分别保留。
    /// 参数说明:
    /// - text: 原始文本。
    /// 返回：不丢末尾换行、空行或 CRLF 的行列表。
    public static func lines(_ text: String) -> [(body: String, ending: String)] {
        var result: [(String, String)] = []
        var body = ""
        for ch in text {
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                result.append((body, String(ch)))
                body = ""
            }
            else {
                body.append(ch)
            }
        }
        if !body.isEmpty || result.isEmpty {
            result.append((body, ""))
        }
        return result
    }

    /// 业务作用：实现独立于界面的文本变换，副作用由事务入口统一发布。
    /// 参数说明:
    /// - command: 变换类型。
    /// - text: 固定输入片段。
    /// - tabWidth: Tab 视觉停靠间距。
    /// - indentWithTabs: 增加缩进使用真实 Tab，其它转换仍按实际停靠间距处理。
    /// 返回：完整转换文本，不触碰磁盘或文档历史；行排序超量或换行边界无法完整保持时失败。
    public static func apply(
        _ command: TextCommand,
        to text: String,
        tabWidth: Int,
        indentWithTabs: Bool = false
    ) throws -> String {
        if let target = command.lineEndingTarget {
            return lines(text).map {
                $0.body + ($0.ending.isEmpty ? "" : target.text)
            }.joined()
        }
        if command.isTabConversion {
            let selection = try SelectionState(selections: [TextSelection(anchor: 0, head: 0)])
            let snapshot = DocumentSnapshot(
                id: UUID(),
                revision: 0,
                text: PieceTree(text),
                selectionState: selection,
                selectionGeneration: UUID()
            )
            return try PreparedTransaction(convertingTabsIn: snapshot, command: command, tabWidth: tabWidth)
                .resultingText.text()
        }
        if let options = command.lineSortOptions {
            let snapshot = DocumentSnapshot(id: UUID(), revision: 0, text: PieceTree(text))
            return try PreparedLineSort(
                snapshot: snapshot,
                selections: [TextSelection(anchor: 0, head: 0)],
                options: options
            ).transaction.resultingText.text()
        }
        switch command {
        case .uppercase: return text.uppercased()
        case .lowercase: return text.lowercased()
        case .titlecase: return text.capitalized
        case .sentencecase:
            var capital = true
            return text.lowercased().map {
                ch in
                defer {
                    if ch.isLetter {
                        capital = false
                    }
                    if ".!?。！？".contains(ch) {
                        capital = true
                    }
                }
                return capital ? String(ch).uppercased() : String(ch)
            }.joined()
        case .invertCase:
            return text.map {
                String($0) == String($0).uppercased() ? String($0).lowercased() : String($0).uppercased()
            }.joined()
        case .randomCase:
            return text.map {
                Bool.random() ? String($0).uppercased() : String($0).lowercased()
            }.joined()
        case .maskBlocks, .maskDots:
            let mask = command.maskSymbol(codePage: DocumentFormat.utf8.codePage)
            return text.unicodeScalars.map {
                $0.value == 13 || $0.value == 10 ? String($0) : mask
            }.joined()
        default: break
        }
        var rows = lines(text)
        let defaultEnding =
            rows.first(where: {
                !$0.ending.isEmpty
            })?.ending ?? "\n"
        switch command {
        case .uniqueLines, .uniqueAdjacent:
            var seen = Set<[UInt8]>()
            var previous: [UInt8]?
            rows = rows.filter {
                let bytes = Array($0.body.utf8)
                defer {
                    previous = bytes
                }
                return command == .uniqueLines ? seen.insert(bytes).inserted : previous != bytes
            }
        case .removeEmpty:
            rows.removeAll {
                $0.body.isEmpty
            }
        case .removeBlank:
            rows.removeAll {
                $0.body.allSatisfy {
                    $0 == " " || $0 == "\t"
                }
            }
        case .joinLines: return rows.map(\.body).joined(separator: " ")
        case .duplicate:
            return text + (text.hasSuffix("\n") || text.hasSuffix("\r") ? "" : defaultEnding) + text
        case .deleteLines: return ""
        default:
            rows = rows.map {
                row in
                var body = row.body
                switch command {
                case .trimLeading, .trimBoth:
                    body = String(
                        body.drop(while: {
                            $0 == " " || $0 == "\t"
                        })
                    )
                    if command == .trimBoth {
                        body = String(
                            body.reversed().drop(while: {
                                $0 == " " || $0 == "\t"
                            }).reversed()
                        )
                    }
                case .trimTrailing:
                    body = String(
                        body.reversed().drop(while: {
                            $0 == " " || $0 == "\t"
                        }).reversed()
                    )
                case .indent: body = (indentWithTabs ? "\t" : String(repeating: " ", count: tabWidth)) + body
                case .outdent:
                    if body.first == "\t" {
                        body.removeFirst()
                    }
                    else {
                        body = String(
                            body.dropFirst(
                                min(
                                    tabWidth,
                                    body.prefix(while: {
                                        $0 == " "
                                    }).count
                                )
                            )
                        )
                    }
                default: break
                }
                return (body, row.ending)
            }
        }
        return rows.map {
            $0.body + $0.ending
        }.joined()
    }
}
