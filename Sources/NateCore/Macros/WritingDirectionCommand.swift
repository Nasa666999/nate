public enum WritingDirectionCommand: String, CaseIterable, Sendable {
    case leftToRight = "writingDirection:ltr"
    case rightToLeft = "writingDirection:rtl"

    /// 业务作用：宏详情标明当前动作要求的明确段落基准方向。
    /// 参数说明: 无。
    /// 返回：与对应编辑视图状态一致的显示名称。
    public var title: String {
        switch self {
        case .leftToRight: return "文字从左到右"
        case .rightToLeft: return "文字从右到左"
        }
    }
}
