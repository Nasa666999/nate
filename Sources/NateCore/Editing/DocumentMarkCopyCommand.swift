public enum DocumentMarkCopyCommand: RawRepresentable, Sendable {
    case group(DocumentMarkStyle)
    case styles
    case all

    /// 业务作用：宏归档和实际菜单使用相同的固定颜色范围，未知标识不能访问其它记录。
    /// 参数说明:
    /// - rawValue: 已有颜色菜单的稳定命令标识。
    /// 返回：确定的颜色复制范围，未知标识为空。
    public init?(rawValue: String) {
        switch rawValue {
        case "copySearchMarks":
            self = .group(.search)
        case "copyStyleMarks":
            self = .styles
        case "copyAllMarks":
            self = .all
        default:
            guard rawValue.utf8.count == 16 else {
                return nil
            }
            let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "markStyle", parts[2] == "copy",
                let index = Int(parts[1]), (1...5).contains(index),
                let style = DocumentMarkStyle(rawValue: index)
            else {
                return nil
            }
            self = .group(style)
        }
    }

    /// 业务作用：记录颜色范围本身，让回放在当前正文重新读取标记内容。
    /// 参数说明: 无。
    /// 返回：与对应原生菜单相同的归档标识。
    public var rawValue: String {
        switch self {
        case .group(.search): "copySearchMarks"
        case .group(let style): "markStyle:\(style.rawValue):copy"
        case .styles: "copyStyleMarks"
        case .all: "copyAllMarks"
        }
    }

    /// 业务作用：将已确认的颜色范围交给真实标记文本提取，保留不同颜色组的独立输出。
    /// 参数说明: 无。
    /// 返回：按查找颜色和五组样式编号排序的颜色集合。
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

    /// 业务作用：使宏预览明确将从当前正文复制哪一组标记。
    /// 参数说明: 无。
    /// 返回：与实际颜色范围对应的中文动作标题。
    public var title: String {
        switch self {
        case .group(.search): "复制查找标记文本"
        case .group(let style): "复制样式 \(style.rawValue) 标记文本"
        case .styles: "复制五组标记文本"
        case .all: "复制全部标记文本"
        }
    }
}
