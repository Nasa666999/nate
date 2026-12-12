import Foundation
import NateCore

public enum MacroActionPresentation {
    /// 业务作用：用可辨认的动作名称展示宏内容，摘要不把控制字符当成空动作。
    /// 参数说明:
    /// - action: 一个完整语义动作。
    /// 返回：用于列表的有界说明；完整内容另由详情读取。
    public static func summary(_ action: MacroAction) -> String {
        switch action {
        case .columnInsertion(.text): return "列编辑 · 固定文字"
        case .columnInsertion(.numbers): return "列编辑 · 数字序列"
        case .jump(let destination):
            switch destination {
            case .line(let row, let column):
                return "跳转至第 \(row) 行、第 \(column) 列"
            case .byteOffset(let offset):
                return "跳转至 UTF-8 字节偏移 \(offset)"
            }
        case .completion(let command):
            let preview = String(String.UnicodeScalarView(command.replacement.unicodeScalars.prefix(60)))
            return "确认补全 · " + visible(preview)
        case .pairInput(let command):
            return "配对输入：" + visible(command.input) + " · "
                + visible(command.pair.opening + command.pair.closing)
        case .clipboardCopy(let cutting, let line):
            return (cutting ? "剪切" : "复制") + "当前选择" + (line ? " · 无选区时整行" : " · 无选区时不复制整行")
        case .search(let search):
            let name = searchName(search.command)
            let preview = String(String.UnicodeScalarView(search.options.query.unicodeScalars.prefix(60)))
            return name + " · " + search.options.mode.rawValue + " · " + visible(preview)
        case .editor(let command):
            return "编辑动作：" + editorName(command)
        case .input(let text):
            let preview = String(String.UnicodeScalarView(text.unicodeScalars.prefix(60)))
            return "输入 " + visible(preview)
        case .command(let name):
            if let command = LineEditCommand(archiveName: name) {
                return command.title
            }
            if let command = CommentEditCommand(rawValue: name) {
                return command.title
            }
            if let command = MatchSelectionCommand(rawValue: name) {
                return command.title
            }
            if let title = BookmarkAction(rawValue: name)?.macroTitle {
                return title
            }
            if let command = DocumentMarkCopyCommand(rawValue: name) {
                return command.title
            }
            if let command = DocumentMarkClearCommand(rawValue: name) {
                return command.title
            }
            if let command = DocumentMarkNavigationCommand(rawValue: name) {
                return command.title
            }
            if let command = DocumentStyleMarkCommand(rawValue: name) {
                return command.title
            }
            if let command = DocumentFoldCommand(rawValue: name) {
                return command.title
            }
            if let command = DocumentLocationCopyCommand(rawValue: name) {
                return command.title
            }
            if let command = WritingDirectionCommand(rawValue: name) {
                return command.title
            }
            if let command = SoftWrappingCommand(rawValue: name) {
                return command.title
            }
            if let command = RangeSelectionCommand(rawValue: name) {
                return command.title
            }
            if let command = ScrollSynchronizationCommand(rawValue: name) {
                return command.title
            }
            if let command = ActiveTabMoveCommand(rawValue: name) {
                return command.title
            }
            if let command = TabNavigationCommand(rawValue: name) {
                return command.title
            }
            if let navigation = BracketNavigation(rawValue: name) {
                return navigation.title
            }
            if let quickFind = QuickFindAction(rawValue: name) {
                return quickFind.title
            }
            if let modification = ModificationNavigation(rawValue: name) {
                return modification.title
            }
            if let direction = EditLocationDirection(rawValue: name) {
                return direction.title
            }
            return "文本命令：" + (commandNames[name] ?? name)
        case .lineSort(let options):
            let direction =
                options.kind == .random || options.kind == .reverse
                ? "" : (options.descending ? " · 降序" : " · 升序")
            return "整行排序：" + sortName(options.kind) + direction
        case .clipboard(let payload, let adapting):
            let kind: String
            switch payload.shape {
            case .stream: kind = "片段"
            case .lines: kind = "整行"
            case .rectangle: kind = "矩形"
            }
            return "粘贴\(kind) · \(payload.fragments.count) 项" + (adapting ? " · 适配换行" : "")
        }
    }

    /// 业务作用：显示选中动作的完整原文和真实参数，不展开尚未进入正文的虚拟空白。
    /// 参数说明:
    /// - action: 当前明确查看的完整动作。
    /// 返回：包含原始 Unicode、NUL 与换行身份的只读详情，不取得播放资格。
    public static func detail(_ action: MacroAction) -> String {
        switch action {
        case .columnInsertion(.text(let text)):
            return summary(action) + " · \(text.utf8.count) 字节\n按当前选区和 Tab 规则插入或替换。\n\n" + visible(text)
        case .columnInsertion(.numbers(let format)):
            let padding: String
            switch format.padding {
            case .none: padding = "无"
            case .zeros: padding = "前导零"
            case .spaces: padding = "前导空格"
            }
            return summary(action) + "\n按当前目标的文档顺序逐项生成。"
                + "\n起始值（十进制）\(format.start)\n步长（十进制）\(format.step)"
                + "\n输出进制 \(format.radix)\n每值重复次数 \(format.repetitions)"
                + "\n填充 \(padding)\n最小总宽度 \(format.minimumWidth)"
                + "\n十六进制字母 " + (format.uppercase ? "大写" : "小写")
        case .jump:
            return summary(action) + "\n按播放时的当前正文计算位置。字节边界无效时停止后续动作。"
        case .completion(let command):
            return "确认补全\n使用播放时当前光标之前的相同原始前缀。\n\n前缀：\n" + visible(command.prefix)
                + "\n\n确认原文：\n" + visible(command.replacement)
        case .pairInput(let command):
            return "配对输入\n实际字符：" + visible(command.input) + "\n开端：" + visible(command.pair.opening)
                + "\n闭合：" + visible(command.pair.closing) + "\n越过已有闭合符：\(command.skipExisting)"
                + "\n播放采用此完整定义；全部普通选择一次提交，失败时停止后续动作。"
        case .clipboardCopy(let cutting, let line):
            return (cutting ? "剪切" : "复制") + "播放时的完整当前选择\n无普通选区时复制主光标整行：\(line)"
                + "\n成功写入系统剪贴板后才" + (cutting ? "提交删除事务并继续。" : "继续后续动作。")
        case .search(let search):
            let options = search.options
            if let scope = search.fileScope {
                let source =
                    scope.directory.map(visible)
                    ?? scope.projects.map { "面板 \($0.index + 1) · " + visible($0.path ?? "当前未命名项目") }
                    .joined(separator: "\n")
                return searchName(search.command) + "\n" + source + "\n过滤：" + visible(scope.filters)
                    + "\n模式：" + options.mode.rawValue
                    + "\n区分大小写：\(options.caseSensitive)\n全词：\(options.wholeWord)\n点匹配换行：\(options.dotMatchesNewline)"
                    + "\n递归：\(options.recursive)\n隐藏项：\(options.includeHidden)\n按磁盘搜索：\(options.ignoreOpenBuffers)"
                    + "\n\n查找原文：\n" + visible(options.query) + "\n\n替换原文：\n" + visible(options.replacement)
            }
            let marking = search.marking.map {
                "\n清除旧查找标记：\($0.clearPrevious)\n给匹配行加书签：\($0.bookmarkLines)"
            } ?? ""
            return searchName(search.command) + "\n模式：" + options.mode.rawValue
                + "\n区分大小写：\(options.caseSensitive)\n全词：\(options.wholeWord)\n点匹配换行：\(options.dotMatchesNewline)"
                + "\n循环：\(options.wrap)\n反向：\(options.backwards)\n仅选区：\(options.selectionOnly)\n替换后停留：\(search.stayAfterReplace)"
                + "\n匹配上限：\(options.maxMatches)\n计算上限：\(options.stepLimit)" + marking
                + "\n递归目录：\(options.recursive)\n隐藏文件：\(options.includeHidden)\n忽略打开缓冲区：\(options.ignoreOpenBuffers)（目录选项不用于当前文档动作）"
                + "\n\n查找原文：\n" + visible(options.query) + "\n\n替换原文：\n" + visible(options.replacement)
        case .editor(let command):
            return "编辑动作：" + editorName(command) + "\n标识：" + command.rawValue
        case .input(let text):
            return "输入 · \(text.utf8.count) 字节\n\n" + visible(text)
        case .command(let name):
            if let command = LineEditCommand(archiveName: name) {
                return command.title + "\n使用播放时的主选区与物理行，实际提交后继续。"
            }
            if let command = CommentEditCommand(rawValue: name) {
                return command.title + "\n播放使用当前选择与语言规则。缺少对应规则时停止后续动作。"
            }
            if let command = MatchSelectionCommand(rawValue: name) {
                let effect =
                    command == .removeLast
                    ? "撤回播放时的最近选区，保留至少一个光标。"
                    : "使用播放时的正文、选区、光标词及独立的大小写与整词选项。"
                return command.title + "\n" + effect + "\n选区改变后继续。无变化、失效或取消时停止。"
            }
            if let command = BookmarkAction(rawValue: name), let title = command.macroTitle {
                let context = title + "\n使用播放时的当前文档、书签集合及主光标。"
                if command == .deleteOthers {
                    return context + "\n当前文档没有书签时，此动作删除全文。"
                }
                return context
            }
            if let command = DocumentMarkCopyCommand(rawValue: name) {
                return command.title + "\n读取播放时的当前标记和原文，完整写入系统剪贴板后继续。"
            }
            if let command = DocumentMarkClearCommand(rawValue: name) {
                return command.title + "\n按播放时的当前颜色集合清除指定范围，实际有标记移除后继续。"
            }
            if let command = DocumentMarkNavigationCommand(rawValue: name) {
                return command.title + "\n按播放时的当前颜色、光标和原标记范围导航，确认选区后继续。"
            }
            if let command = DocumentStyleMarkCommand(rawValue: name) {
                return command.title + "\n读取播放时的实际选区、当前词和样式选项。完整标记发布后继续。"
            }
            if let command = DocumentFoldCommand(rawValue: name) {
                return command.title + "\n使用播放时的语言结构和当前视图。折叠投影实际改变后继续。"
            }
            if let command = DocumentLocationCopyCommand(rawValue: name) {
                let source = command.isWindowList ? "按播放时当前窗口的标签顺序读取。" : "读取播放时的当前文档。"
                return command.title + "\n" + source + "系统接受完整文本后继续。"
            }
            if let command = WritingDirectionCommand(rawValue: name) {
                return command.title + "\n把当前焦点视图设为此明确方向，已处于目标方向时直接继续。"
            }
            if let command = SoftWrappingCommand(rawValue: name) {
                return command.title + "\n设置当前焦点视图的自动换行，重排后仍按原逻辑行定位。"
            }
            if let command = RangeSelectionCommand(rawValue: name) {
                let point = command.rectangular ? "原生视觉列和物理行" : "当前文档中的原字节位置"
                return command.title + "\n本轮宏按" + point + "处理自己的起点。"
            }
            if let command = ScrollSynchronizationCommand(rawValue: name) {
                return command.title + "\n在当前真实分屏设置这条滚动轴，后续实际滚动使用此状态。"
            }
            if let navigation = BracketNavigation(rawValue: name) {
                return navigation.title + "\n使用播放时的正文、语言和主光标。"
            }
            if let quickFind = QuickFindAction(rawValue: name) {
                let options =
                    quickFind.isVolatile
                    ? "保留查找条件与历史，忽略大小写、允许子串并循环。"
                    : "更新当前查询与历史，采用当前大小写、整词与循环选项。"
                return quickFind.title + "\n查找播放时的实际选区或完整光标词。\n" + options
            }
            if let modification = ModificationNavigation(rawValue: name) {
                return modification.title + "\n使用播放时的修改分类与主光标。实际定位成功后继续。"
            }
            if let direction = EditLocationDirection(rawValue: name) {
                return direction.title + "\n使用播放时的文档编辑位置与视图遍历。定位成功后继续。"
            }
            return "文本命令：" + (commandNames[name] ?? name) + "\n标识：" + name
        case .lineSort(let options):
            let direction =
                options.kind == .random || options.kind == .reverse
                ? "不适用" : (options.descending ? "降序" : "升序")
            let locale = options.localeIdentifier + (options.kind == .locale ? "" : "（当前类型不使用区域比较）")
            return "整行排序\n类型：\(sortName(options.kind))\n方向：\(direction)\n语言地区：\(locale)"
        case .clipboard(let payload, _):
            var value =
                "\(summary(action))\n主项：\(payload.primaryIndex + 1)\n换行：\(payload.lineEnding.rawValue)\n"
            for (index, fragment) in payload.fragments.enumerated() {
                value +=
                    "\n片段 \(index + 1) · 文档顺序 \(fragment.documentOrder + 1) · \(fragment.reversed ? "反向" : "正向")\n"
                value += "定位空白 \(fragment.virtualStart) 列 · 选中尾部 \(fragment.virtualTail) 列\n"
                value += visible(fragment.text) + "\n"
            }
            return value
        }
    }

    /// 业务作用：仅预览标明控制字符身份，不修改宏载荷或实际插入内容。
    /// 参数说明:
    /// - text: 所属动作的原文。
    /// 返回：保留真实换行布局的可见表示。
    private static func visible(_ text: String) -> String {
        text.replacingOccurrences(of: "\0", with: "␀")
            .replacingOccurrences(of: "\t", with: "⇥")
            .replacingOccurrences(of: "\r", with: "␍")
            .replacingOccurrences(of: "\n", with: "↵\n")
    }

    /// 业务作用：排序预览使用与编辑任务一致的用户名称，不用协议标识代替实际比较规则。
    /// 参数说明:
    /// - kind: 已验证的排序类型。
    /// 返回：明确区分字符、语言、数值和直接行重排的中文名称。
    private static func sortName(_ kind: LineSortKind) -> String {
        switch kind {
        case .lexicographic: return "字符顺序"
        case .ignoringCase: return "忽略大小写"
        case .locale: return "语言地区规则"
        case .integer: return "带符号整数片段"
        case .decimalComma: return "逗号小数"
        case .decimalDot: return "点号小数"
        case .length: return "行长度"
        case .reverse: return "反转行序"
        case .random: return "随机行序"
        }
    }

    /// 业务作用：方向、选择和删除详情展示实际语义，避免用选择器或光标坐标掩盖执行内容。
    /// 参数说明:
    /// - command: 当前受支持的原生编辑动作。
    /// 返回：不依赖键位配置的中文动作名称。
    private static func editorName(_ command: EditorCommand) -> String {
        switch command {
        case .deleteBackward: return "向前退格"
        case .insertTab: return "按当前规则输入 Tab"
        case .backTab: return "退 Tab 或减少缩进"
        case .insertNewline: return "按当前规则逐光标换行"
        case .insertMarkupTagEnd: return "输入标签结束符并按当前语言闭合"
        case .insertOpeningBrace: return "输入左花括号并按当前语言对齐"
        case .insertClosingBrace: return "输入右花括号并按当前语言对齐"
        case .insertOpeningBracket: return "输入左方括号并按当前语言对齐"
        case .insertClosingBracket: return "输入右方括号并按当前语言对齐"
        case .insertClosingParenthesis: return "输入右圆括号并按当前语言对齐"
        case .deleteForward: return "向后删除"
        case .moveLeft: return "左移一个字形"
        case .moveRight: return "右移一个字形"
        case .moveUp: return "上移一个可见行"
        case .moveDown: return "下移一个可见行"
        case .extendLeft: return "向左扩展一个字形"
        case .extendRight: return "向右扩展一个字形"
        case .extendUp: return "向上扩展一个可见行"
        case .extendDown: return "向下扩展一个可见行"
        case .lineStart: return "移到逻辑行首"
        case .lineEnd: return "移到逻辑行尾"
        case .extendLineStart: return "扩展到逻辑行首"
        case .extendLineEnd: return "扩展到逻辑行尾"
        case .documentStart: return "移到文档开头"
        case .documentEnd: return "移到文档末尾"
        case .extendDocumentStart: return "扩展到文档开头"
        case .extendDocumentEnd: return "扩展到文档末尾"
        case .wordLeft: return "移到前一个词边界"
        case .wordRight: return "移到后一个词边界"
        case .extendWordLeft: return "向前扩展到词边界"
        case .extendWordRight: return "向后扩展到词边界"
        case .paragraphPrevious: return "移到前一个段落边界"
        case .paragraphNext: return "移到后一个段落边界"
        case .extendParagraphPrevious: return "向前扩展到段落边界"
        case .extendParagraphNext: return "向后扩展到段落边界"
        case .subwordLeft: return "移到前一个词段"
        case .subwordRight: return "移到后一个词段"
        case .extendSubwordLeft: return "向前扩展到词段边界"
        case .extendSubwordRight: return "向后扩展到词段边界"
        case .pageUp: return "上移一页"
        case .pageDown: return "下移一页"
        case .extendPageUp: return "向上扩展一页"
        case .extendPageDown: return "向下扩展一页"
        case .pageEdgeUp: return "向上移到页边或翻页"
        case .pageEdgeDown: return "向下移到页边或翻页"
        case .visualLineStart: return "移到视觉行首"
        case .visualLineEnd: return "移到视觉行尾"
        case .extendVisualLineStart: return "扩展到视觉行首"
        case .extendVisualLineEnd: return "扩展到视觉行尾"
        case .wrappedLineStart: return "移到视觉行首或逻辑行首"
        case .wrappedLineEnd: return "移到视觉行尾或逻辑行尾"
        case .extendWrappedLineStart: return "扩展到视觉行首或逻辑行首"
        case .extendWrappedLineEnd: return "扩展到视觉行尾或逻辑行尾"
        case .extendPageEdgeUp: return "向上扩展到页边或翻页"
        case .extendPageEdgeDown: return "向下扩展到页边或翻页"
        case .rectangleLeft: return "向左扩展矩形"
        case .rectangleRight: return "向右扩展矩形"
        case .rectangleUp: return "向上扩展矩形"
        case .rectangleDown: return "向下扩展矩形"
        case .rectanglePageUp: return "向上扩展矩形一页"
        case .rectanglePageDown: return "向下扩展矩形一页"
        case .selectAll: return "全选正文"
        case .collapseSelection: return "只保留主选区"
        }
    }

    /// 业务作用：搜索预览明确区分导航、单项替换和整批替换，防止只看表达式而误判修改范围。
    /// 参数说明:
    /// - command: 当前文档搜索动作。
    /// 返回：实际执行范围的中文名称。
    private static func searchName(_ command: MacroSearchCommand) -> String {
        switch command {
        case .next: return "查找下一处"
        case .previous: return "查找上一处"
        case .count: return "计数"
        case .all: return "当前文档全部查找"
        case .open: return "全部打开文档查找"
        case .highlight: return "标记全部匹配"
        case .replaceOne: return "替换当前完整匹配"
        case .replaceAll: return "替换当前文档全部适用匹配"
        case .replaceOpen: return "替换全部打开文档"
        case .files: return "在目录中查找"
        case .replaceFiles: return "在目录中替换"
        case .projects: return "在项目中查找"
        case .replaceProjects: return "在项目中替换"
        }
    }

    private static let commandNames: [String: String] = [
        "uppercase": "大写", "lowercase": "小写", "titlecase": "词首大写", "sentencecase": "句首大写",
        "titlecaseBlend": "词首大写（保留原大小写）", "sentencecaseBlend": "句首大写（保留原大小写）",
        "invertCase": "反转大小写", "randomCase": "随机大小写", "trimLeading": "去行首空白",
        "trimTrailing": "去行尾空白", "trimBoth": "去两端空白", "removeEmpty": "移除空行",
        "removeBlank": "移除空白行", "joinLines": "合并行", "tabsToSpaces": "Tab 转空格",
        "eolToSpaces": "换行转空格", "trimAndEOLToSpaces": "裁剪两端并将换行转空格",
        "spacesToTabs": "全部空格转 Tab", "leadingSpacesToTabs": "行首空格转 Tab", "sortAscending": "升序排序",
        "sortDescending": "降序排序", "sortIgnoringCase": "忽略大小写排序", "sortNumeric": "整数片段排序",
        "sortLength": "按行长度排序", "reverseLines": "反转行序", "shuffleLines": "随机行序",
        "uniqueLines": "去除重复行", "uniqueAdjacent": "去除相邻重复行", "duplicate": "复制选择或整行",
        "deleteLines": "删除整行", "indent": "增加缩进", "outdent": "减少缩进", "eolLF": "转换为 LF",
        "eolCRLF": "转换为 CRLF", "eolCR": "转换为 CR", "maskBlocks": "掩盖为块字符", "maskDots": "掩盖为圆点",
    ]
}
