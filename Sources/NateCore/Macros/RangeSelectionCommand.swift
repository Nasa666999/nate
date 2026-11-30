public enum RangeSelectionCommand: String, CaseIterable, Sendable {
    case mark = "rangeSelection:mark"
    case complete = "rangeSelection:complete"
    case cancel = "rangeSelection:cancel"
    case rectangleMark = "rectangleRangeSelection:mark"
    case rectangleComplete = "rectangleRangeSelection:complete"
    case rectangleCancel = "rectangleRangeSelection:cancel"

    public enum Phase: Equatable, Sendable {
        case mark
        case complete
        case cancel
    }

    /// 业务作用：按本次真实选择的模式及发生阶段建立明确的宏动作。
    /// 参数说明:
    /// - phase: 起点建立、选区完成或取消。
    /// - rectangular: 取实际矩形边缘时为真，普通选择使用原字节范围。
    /// 返回：双方都明确的可保存命令。
    public init(phase: Phase, rectangular: Bool) {
        switch (phase, rectangular) {
        case (.mark, false): self = .mark
        case (.complete, false): self = .complete
        case (.cancel, false): self = .cancel
        case (.mark, true): self = .rectangleMark
        case (.complete, true): self = .rectangleComplete
        case (.cancel, true): self = .rectangleCancel
        }
    }

    /// 业务作用：普通与矩形回放遵循同样的起点生命周期。
    /// 参数说明: 无。
    /// 返回：原操作对应的建立、完成或取消阶段。
    public var phase: Phase {
        switch self {
        case .mark, .rectangleMark: return .mark
        case .complete, .rectangleComplete: return .complete
        case .cancel, .rectangleCancel: return .cancel
        }
    }

    /// 业务作用：回放必须按归档指定的形态取得起点及实际布局。
    /// 参数说明: 无。
    /// 返回：使用原生矩形边缘的命令为真。
    public var rectangular: Bool {
        switch self {
        case .rectangleMark, .rectangleComplete, .rectangleCancel: return true
        case .mark, .complete, .cancel: return false
        }
    }

    /// 业务作用：宏预览明确显示选区起点的建立、完成或取消。
    /// 参数说明: 无。
    /// 返回：对应实际状态迁移的可读动作名称。
    public var title: String {
        switch self {
        case .mark: return "标记选区起点"
        case .complete: return "完成两点选区"
        case .cancel: return "取消选区起点"
        case .rectangleMark: return "标记矩形起点"
        case .rectangleComplete: return "完成两点矩形选区"
        case .rectangleCancel: return "取消矩形起点"
        }
    }
}
