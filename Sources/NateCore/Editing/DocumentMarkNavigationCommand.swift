public struct DocumentMarkNavigationCommand: RawRepresentable, Sendable {
    public let style: DocumentMarkStyle
    public let backwards: Bool

    /// 业务作用：将原生颜色导航的颜色和方向独立保存，不能在回放时沿旧字节定位。
    /// 参数说明:
    /// - style: 原生查找颜色或五组持久样式。
    /// - backwards: 为真时移动到上一个标记。
    /// 返回：仅绑定当前明确颜色与移动方向的语义动作。
    public init(style: DocumentMarkStyle, backwards: Bool) {
        self.style = style
        self.backwards = backwards
    }

    /// 业务作用：从稳定菜单标识核对真实颜色与导航方向。
    /// 参数说明:
    /// - rawValue: 原生菜单和宏归档共用的命令标识。
    /// 返回：标识完整且指向合法颜色时返回动作，其它标识为空。
    public init?(rawValue: String) {
        switch rawValue {
        case "nextSearchMark":
            self.init(style: .search, backwards: false)
        case "previousSearchMark":
            self.init(style: .search, backwards: true)
        default:
            if let style = DocumentMarkStyle.numberedMenuStyle(command: rawValue, operation: "next") {
                self.init(style: style, backwards: false)
            }
            else if let style = DocumentMarkStyle.numberedMenuStyle(command: rawValue, operation: "previous")
            {
                self.init(style: style, backwards: true)
            }
            else {
                return nil
            }
        }
    }

    /// 业务作用：保存实际导航语义，播放时重新查询当前文档的完整标记范围。
    /// 参数说明: 无。
    /// 返回：固定原生菜单标识。
    public var rawValue: String {
        if style == .search {
            return backwards ? "previousSearchMark" : "nextSearchMark"
        }
        return "markStyle:\(style.rawValue):\(backwards ? "previous" : "next")"
    }

    /// 业务作用：在宏预览中显示导航方向及实际颜色，用户能区分样式与查找标记。
    /// 参数说明: 无。
    /// 返回：当前颜色导航的中文动作名称。
    public var title: String {
        let movement = backwards ? "上一个" : "下一个"
        return movement + (style == .search ? "查找标记" : "样式 \(style.rawValue) 标记")
    }
}
