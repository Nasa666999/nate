public enum DocumentMarkClearCommand: RawRepresentable, Sendable {
    case group(DocumentMarkStyle)
    case styles
    case all

    /// 业务作用：录制、归档和菜单共同约定准确的颜色清除范围。
    /// 参数说明:
    /// - rawValue: 已有颜色菜单的稳定清除命令标识。
    /// 返回：唯一的已确认颜色范围，未知标识为空。
    public init?(rawValue: String) {
        switch rawValue {
        case "clearSearchMarks":
            self = .group(.search)
        case "clearStyleMarks":
            self = .styles
        case "clearAllMarks":
            self = .all
        default:
            guard let style = DocumentMarkStyle.numberedMenuStyle(command: rawValue, operation: "clear")
            else {
                return nil
            }
            self = .group(style)
        }
    }

    /// 业务作用：把明确的颜色范围记入宏，使其在播放时重新作用于当前文档。
    /// 参数说明: 无。
    /// 返回：对应实际原生菜单的稳定标识。
    public var rawValue: String {
        switch self {
        case .group(.search): "clearSearchMarks"
        case .group(let style): "markStyle:\(style.rawValue):clear"
        case .styles: "clearStyleMarks"
        case .all: "clearAllMarks"
        }
    }

    /// 业务作用：同一次清除只有明确选择的颜色范围取得元数据更新权限。
    /// 参数说明: 无。
    /// 返回：指定的唯一颜色组、五组样式或全部颜色。
    public var includedStyles: [DocumentMarkStyle] {
        switch self {
        case .group(let style):
            return [style]
        case .styles:
            return DocumentMarkStyle.allCases.filter {
                $0 != .search
            }
        case .all:
            return DocumentMarkStyle.allCases
        }
    }

    /// 业务作用：宏预览清楚显示将会清除的颜色，避免用不明确的通用清除命令。
    /// 参数说明: 无。
    /// 返回：与当前清除范围对应的中文动作标题。
    public var title: String {
        switch self {
        case .group(.search): "清除查找标记"
        case .group(let style): "清除样式 \(style.rawValue) 标记"
        case .styles: "清除五组样式"
        case .all: "清除全部颜色标记"
        }
    }
}
