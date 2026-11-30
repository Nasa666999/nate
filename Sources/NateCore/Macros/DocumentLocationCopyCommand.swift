public enum DocumentLocationCopyCommand: String, CaseIterable, Sendable {
    case name = "copyDocumentName"
    case path = "copyDocumentPath"
    case directory = "copyDocumentDirectory"

    /// 业务作用：菜单和宏预览标明本次将复制的文档位置字段。
    /// 参数说明: 无。
    /// 返回：文件名、完整路径或所在目录的名称。
    public var title: String {
        switch self {
        case .name: return "复制文件名"
        case .path: return "复制完整路径"
        case .directory: return "复制所在目录"
        }
    }
}
