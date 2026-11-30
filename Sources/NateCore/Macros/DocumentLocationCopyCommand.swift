public enum DocumentLocationCopyCommand: String, CaseIterable, Sendable {
    case name = "copyDocumentName"
    case path = "copyDocumentPath"
    case directory = "copyDocumentDirectory"
    case allNames = "copyWindowDocumentNames"
    case allPaths = "copyWindowDocumentPaths"

    /// 业务作用：菜单和宏预览标明本次将复制的文档位置字段。
    /// 参数说明: 无。
    /// 返回：单份文档的位置字段或当前窗口清单的名称。
    public var title: String {
        switch self {
        case .name: return "复制文件名"
        case .path: return "复制完整路径"
        case .directory: return "复制所在目录"
        case .allNames: return "复制当前窗口全部文件名"
        case .allPaths: return "复制当前窗口全部文件路径"
        }
    }

    /// 业务作用：批量复制按当前窗口标签范围求值，单项复制只读取给定文档。
    /// 参数说明: 无。
    /// 返回：复制整个窗口的文件名或路径时为真。
    public var isWindowList: Bool {
        self == .allNames || self == .allPaths
    }
}
