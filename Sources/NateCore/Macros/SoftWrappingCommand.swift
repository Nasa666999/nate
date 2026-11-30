public enum SoftWrappingCommand: String, CaseIterable, Sendable {
    case enable = "softWrap:on"
    case disable = "softWrap:off"

    /// 业务作用：宏详情指明播放时所要求的明确换行状态。
    /// 参数说明: 无。
    /// 返回：与视图自动换行操作一致的动作名称。
    public var title: String {
        switch self {
        case .enable: return "开启自动换行"
        case .disable: return "关闭自动换行"
        }
    }
}
