public struct DocumentStyleMarkCommand: RawRepresentable, Sendable {
    public let style: DocumentMarkStyle
    public let allOccurrences: Bool

    /// 业务作用：固定用户添加样式的实际颜色和作用范围，不将当前原文保存成样式参数。
    /// 参数说明:
    /// - style: 用户选择的五组持久样式之一。
    /// - allOccurrences: 为真时按当前选区或词匹配全文。
    /// 返回：合法的持久样式语义；查找标记使用独立命令，不能从此入口创建。
    public init?(style: DocumentMarkStyle, allOccurrences: Bool) {
        guard style != .search else {
            return nil
        }
        self.style = style
        self.allOccurrences = allOccurrences
    }

    /// 业务作用：从宏或已有菜单读出完整颜色编号与添加模式，拒绝未知动作或非规范标识。
    /// 参数说明:
    /// - rawValue: 样式菜单使用的稳定命令。
    /// 返回：在五组样式中添加指示区时返回完整语义，其余输入为空。
    public init?(rawValue: String) {
        if let style = DocumentMarkStyle.numberedMenuStyle(command: rawValue, operation: "all") {
            self.init(style: style, allOccurrences: true)
        }
        else if let style = DocumentMarkStyle.numberedMenuStyle(command: rawValue, operation: "selection") {
            self.init(style: style, allOccurrences: false)
        }
        else {
            return nil
        }
    }

    /// 业务作用：归档只保存受支持的颜色与机制，由回放重新获取选区、当前词和样式偏好。
    /// 参数说明: 无。
    /// 返回：与实际菜单一致的命令标识。
    public var rawValue: String {
        "markStyle:\(style.rawValue):\(allOccurrences ? "all" : "selection")"
    }

    /// 业务作用：宏预览区分仅当前原文与查找所有匹配，并显示真实颜色。
    /// 参数说明: 无。
    /// 返回：实际样式号和作用范围的中文说明。
    public var title: String {
        "样式 \(style.rawValue) · " + (allOccurrences ? "标记所有匹配" : "标记选区或当前词")
    }
}
