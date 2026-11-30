public enum RangeSelectionCommand: String, CaseIterable, Sendable {
    case mark = "rangeSelection:mark"
    case complete = "rangeSelection:complete"
    case cancel = "rangeSelection:cancel"

    /// 业务作用：宏预览明确显示选区起点的建立、完成或取消。
    /// 参数说明: 无。
    /// 返回：对应实际状态迁移的可读动作名称。
    public var title: String {
        switch self {
        case .mark: return "标记选区起点"
        case .complete: return "完成两点选区"
        case .cancel: return "取消选区起点"
        }
    }
}
