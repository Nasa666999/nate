import Foundation

public enum DocumentFoldCommand: Equatable, Sendable, RawRepresentable {
    case collapse
    case expand
    case collapseAll
    case expandAll
    case level(FoldLevel)
    case expandLevel(FoldLevel)

    public enum FoldLevel: Int, CaseIterable, Sendable {
        case first = 1
        case second
        case third
        case fourth
        case fifth
        case sixth
        case seventh
        case eighth
    }

    /// 业务作用：从菜单及宏归档读取当前块、全部或明确层级的折叠语义。
    /// 参数说明:
    /// - rawValue: 稳定命令标识，层级只接受菜单上实际存在的八项。
    /// 返回：完整规范的标识对应折叠命令，其余标识为空。
    public init?(rawValue: String) {
        switch rawValue {
        case "foldCurrent": self = .collapse
        case "unfoldCurrent": self = .expand
        case "foldAll": self = .collapseAll
        case "unfoldAll": self = .expandAll
        default:
            let bytes = rawValue.utf8
            let expands = bytes.starts(with: "unfoldLevel:".utf8)
            let prefix = expands ? "unfoldLevel:".utf8 : "foldLevel:".utf8
            guard bytes.count == prefix.count + 1, bytes.starts(with: prefix),
                let digit = bytes.last, (49...56).contains(digit),
                let level = FoldLevel(rawValue: Int(digit) - 48)
            else {
                return nil
            }
            self = expands ? .expandLevel(level) : .level(level)
        }
    }

    /// 业务作用：归档只保存折叠意图，回放按当前视图计算真实范围。
    /// 参数说明: 无。
    /// 返回：可供原菜单和宏归档共同识别的稳定标识。
    public var rawValue: String {
        switch self {
        case .collapse: return "foldCurrent"
        case .expand: return "unfoldCurrent"
        case .collapseAll: return "foldAll"
        case .expandAll: return "unfoldAll"
        case .level(let level): return "foldLevel:\(level.rawValue)"
        case .expandLevel(let level): return "unfoldLevel:\(level.rawValue)"
        }
    }

    /// 业务作用：归档预览使用与真实折叠作用范围一致的名称。
    /// 参数说明: 无。
    /// 返回：当前块、全部或具体结构层级的可读标题。
    public var title: String {
        switch self {
        case .collapse: return "收起当前块"
        case .expand: return "展开当前块"
        case .collapseAll: return "全部收起"
        case .expandAll: return "全部展开"
        case .level(let level): return "收起第 \(level.rawValue) 层"
        case .expandLevel(let level): return "展开第 \(level.rawValue) 层"
        }
    }
}
