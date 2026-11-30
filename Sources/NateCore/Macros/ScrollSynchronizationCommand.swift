public enum ScrollSynchronizationCommand: String, Sendable, CaseIterable {
    case enableVertical = "scrollSynchronization:vertical:on"
    case disableVertical = "scrollSynchronization:vertical:off"
    case enableHorizontal = "scrollSynchronization:horizontal:on"
    case disableHorizontal = "scrollSynchronization:horizontal:off"

    /// 业务作用：原生开关按实际结果生成明确方向和状态的宏意图。
    /// 参数说明:
    /// - vertical: 垂直为真，水平为假。
    /// - enabled: 该方向切换后的真实状态。
    /// 返回：对当前窗口双视图的一项确定操作。
    public init(vertical: Bool, enabled: Bool) {
        switch (vertical, enabled) {
        case (true, true): self = .enableVertical
        case (true, false): self = .disableVertical
        case (false, true): self = .enableHorizontal
        case (false, false): self = .disableHorizontal
        }
    }

    /// 业务作用：宏按归档的单个滚动轴执行，另一个轴独立保持。
    /// 参数说明: 无。
    /// 返回：该命令使用垂直轴时为真。
    public var vertical: Bool {
        self == .enableVertical || self == .disableVertical
    }

    /// 业务作用：重复播放时已经处于目标状态可以直接继续。
    /// 参数说明: 无。
    /// 返回：本次明确要求开启同步时为真。
    public var enabled: Bool {
        self == .enableVertical || self == .enableHorizontal
    }

    /// 业务作用：宏详情显示会受影响的滚动轴及真实目标状态。
    /// 参数说明: 无。
    /// 返回：该命令的完整可读名称。
    public var title: String {
        (enabled ? "开启" : "关闭") + (vertical ? "垂直同步滚动" : "水平同步滚动")
    }
}
