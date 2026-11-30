import Foundation

public enum TabNavigationCommand: RawRepresentable, Equatable, Sendable {
    public enum Position: Int, CaseIterable, Sendable {
        case first = 1
        case second
        case third
        case fourth
        case fifth
        case sixth
        case seventh
        case eighth
        case ninth
    }

    case next
    case previous
    case position(Position)

    private static let positionPrefix = "tabAtPosition:"

    /// 业务作用：旧相邻动作保留原身份，按位置动作只接受可辨认的标准数字。
    /// 参数说明:
    /// - rawValue: 主菜单或宏中的完整动作名。
    /// 返回：有效方向或第一至第九位；其他名称和非标准数字为空。
    public init?(rawValue: String) {
        switch rawValue {
        case "nextTab":
            self = .next
        case "previousTab":
            self = .previous
        default:
            guard rawValue.hasPrefix(Self.positionPrefix),
                let number = Int(rawValue.dropFirst(Self.positionPrefix.count)),
                let position = Position(rawValue: number),
                Self.position(position).rawValue == rawValue
            else {
                return nil
            }
            self = .position(position)
        }
    }

    /// 业务作用：宏归档保存明确的相对动作，不持有当前窗口或文档 UUID。
    /// 参数说明: 无。
    /// 返回：可供命令路由和归档读取的稳定动作名。
    public var rawValue: String {
        switch self {
        case .next: return "nextTab"
        case .previous: return "previousTab"
        case .position(let value): return Self.positionPrefix + String(value.rawValue)
        }
    }

    /// 业务作用：宏预览说明最后一步在当前窗口浏览的方向或位置。
    /// 参数说明: 无。
    /// 返回：与窗口菜单一致的动作名称。
    public var title: String {
        switch self {
        case .next: return "下一个标签"
        case .previous: return "上一个标签"
        case .position(let value): return "第 \(value.rawValue) 个标签"
        }
    }
}

public enum ActiveTabMoveCommand: String, CaseIterable, Sendable {
    case left = "moveTabLeft"
    case right = "moveTabRight"

    /// 业务作用：主菜单和宏使用同一方向说明，归档不携带录制时的标签身份。
    /// 参数说明: 无。
    /// 返回：移动当前标签一个相邻位置的本地化名称。
    public var title: String {
        switch self {
        case .left: return "左移当前标签"
        case .right: return "右移当前标签"
        }
    }
}

public struct DocumentOrderMove: Sendable, Equatable {
    public let original: [UUID]
    public let result: [UUID]
    public let documentID: UUID
    public let sourceGeneration: UUID?

    /// 业务作用：文档重排只移动一个稳定身份，保留其余顺序，不能加入、丢弃或复制标签。
    /// 参数说明:
    /// - original: 原工作区的一至一千零二十四个唯一文档身份。
    /// - documentID: 用户明确移动的原标签。
    /// - before: 移到该原身份之前，省略时移到末尾；自身作为目标保持原顺序。
    /// - sourceGeneration: 来源标签栏的顺序控制代次，省略时仅建立不持有界面发布资格的排列意图。
    /// 返回：绑定完整原顺序和可选代次的不可变计划，发布方仍须复验来源资格；非法身份或容量拒绝。
    public init(original: [UUID], documentID: UUID, before: UUID?, sourceGeneration: UUID? = nil) throws {
        guard !original.isEmpty, original.count <= 1024, Set(original).count == original.count,
            original.contains(documentID),
            before.map({
                original.contains($0)
            }) ?? true
        else {
            throw NateError.message("标签移动需要原工作区内一至 1024 个唯一身份及明确的原目标。")
        }
        self.original = original
        self.documentID = documentID
        self.sourceGeneration = sourceGeneration
        if before == documentID {
            result = original
            return
        }
        var moved = original.filter {
            $0 != documentID
        }
        let position =
            before.flatMap {
                moved.firstIndex(of: $0)
            } ?? moved.count
        moved.insert(documentID, at: position)
        result = moved
    }
}
