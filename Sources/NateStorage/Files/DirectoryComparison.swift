import Darwin
import Foundation
import NateCore

public enum DirectoryComparisonKind: Sendable, Equatable {
    case file
    case directory
    case symbolicLink
    case special(UInt16)
    case unknown
}

public enum DirectoryComparisonStatus: Sendable, Equatable {
    case identical
    case contentChanged
    case onlyOriginal
    case onlyRevised
    case typeChanged
    case unconfirmed
}

public struct DirectoryComparisonRow: Sendable {
    public let relativePath: String
    public let originalKind: DirectoryComparisonKind?
    public let revisedKind: DirectoryComparisonKind?
    public let status: DirectoryComparisonStatus
    public let detail: String?
    public let originalFile: DirectoryComparisonFile?
    public let revisedFile: DirectoryComparisonFile?
}

public struct DirectoryComparison: Sendable {
    public let originalRoot: URL
    public let revisedRoot: URL
    public let rows: [DirectoryComparisonRow]

    /// 业务作用：读取用户确认的两棵目录，以精确相对路径配对并对普通文件原字节求证。
    /// 参数说明:
    /// - original: 用户明确指定的左根。
    /// - revised: 用户明确指定的右根。
    /// - entryLimit: 两侧累计允许枚举的项目上限。
    /// - byteLimit: 涉及内容对照的两个描述符共同读取预算。
    /// - deadline: 两侧枚举、比较与复验共用的截止时间。
    /// - permit: 实际比较请求仍持有的读取权限。
    /// 返回：完整可验证的目录条目状态；不可访问的后代保留未确认状态，整次超限或根失效不发布摘要。
    public init(
        original: URL,
        revised: URL,
        entryLimit: Int = 100_000,
        byteLimit: Int64 = 16 * 1024 * 1024 * 1024,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(25)),
        permit: @escaping @Sendable () -> Bool = { true }
    ) throws {
        guard (1...100_000).contains(entryLimit), (0...(16 * 1024 * 1024 * 1024)).contains(byteLimit) else {
            throw NateError.message("目录比较预算无效。")
        }
        let budget = DirectoryComparisonBudget(
            entryLimit: entryLimit,
            byteLimit: byteLimit,
            deadline: min(deadline, .now.advanced(by: .seconds(25))),
            permit: permit
        )
        try FileStorage.validateFileURL(original)
        try FileStorage.validateFileURL(revised)
        originalRoot = original.standardizedFileURL
        revisedRoot = revised.standardizedFileURL
        let left = try DirectoryComparisonTree(root: originalRoot, budget: budget)
        let right = try DirectoryComparisonTree(root: revisedRoot, budget: budget)
        let keys = try Set(left.entries.keys).union(right.entries.keys).sorted {
            try budget.check()
            return $0.lexicographicallyPrecedes($1)
        }
        var result: [DirectoryComparisonRow] = []
        result.reserveCapacity(keys.count)
        for key in keys {
            try budget.check()
            result.append(try Self.compareRow(key, left: left, right: right, budget: budget))
        }
        // 配对及内容读取之后再次核对层级，扫描过程中被替换的根不能被展示为完整可用结果。
        try left.verifyDirectories(budget: budget)
        try right.verifyDirectories(budget: budget)
        try budget.check()
        rows = result
    }

    /// 业务作用：缺少目录清单或稳定文件证据时保留未知状态，仅比较能够确认的双方普通文件或链接文本。
    /// 参数说明:
    /// - key: 精确 UTF-8 相对路径身份。
    /// - left: 左侧完整树及未确认前缀。
    /// - right: 右侧完整树及未确认前缀。
    /// - budget: 整次比较共用的执行资格和读取余额。
    /// 返回：一个来源位置的真实状态，跨侧跳转只携带可复验的普通文件。
    private static func compareRow(
        _ key: Data,
        left: DirectoryComparisonTree,
        right: DirectoryComparisonTree,
        budget: DirectoryComparisonBudget
    ) throws -> DirectoryComparisonRow {
        let a = left.entries[key]
        let b = right.entries[key]
        let path = String(decoding: key, as: UTF8.self)
        let uncertain = left.problem(at: path) ?? right.problem(at: path)
        let status: DirectoryComparisonStatus
        if uncertain != nil {
            status = .unconfirmed
        }
        else if let a, let b {
            if a.kind != b.kind {
                status = .typeChanged
            }
            else {
                do {
                    status = try a.hasSameContent(as: b, budget: budget) ? .identical : .contentChanged
                }
                catch {
                    // 全局取消与预算耗尽必须结束整次比较；零散的访问失败归到确切路径。
                    try budget.check()
                    return DirectoryComparisonRow(
                        relativePath: path,
                        originalKind: a.kind,
                        revisedKind: b.kind,
                        status: .unconfirmed,
                        detail: error.localizedDescription,
                        originalFile: nil,
                        revisedFile: nil
                    )
                }
            }
        }
        else {
            status = a == nil ? .onlyRevised : .onlyOriginal
        }
        return DirectoryComparisonRow(
            relativePath: path,
            originalKind: a?.kind,
            revisedKind: b?.kind,
            status: status,
            detail: uncertain,
            originalFile: status == .unconfirmed ? nil : a?.file,
            revisedFile: status == .unconfirmed ? nil : b?.file
        )
    }
}

final class DirectoryComparisonBudget {
    let entryLimit: Int
    let byteLimit: Int64
    let deadline: ContinuousClock.Instant
    let permit: @Sendable () -> Bool
    private(set) var entries = 0
    private(set) var bytes: Int64 = 0

    /// 业务作用：目录枚举、原字节对照和前后复验共享不可延展的请求权限。
    /// 参数说明:
    /// - entryLimit: 两棵树的累计条目上限。
    /// - byteLimit: 双侧确切文件读取累计字节上限。
    /// - deadline: 整次工作的共同截止。
    /// - permit: 外部请求仍持有的执行许可。
    /// 返回：尚未消耗任何枚举和读取工作量的预算。
    init(
        entryLimit: Int,
        byteLimit: Int64,
        deadline: ContinuousClock.Instant,
        permit: @escaping @Sendable () -> Bool
    ) {
        self.entryLimit = entryLimit
        self.byteLimit = byteLimit
        self.deadline = deadline
        self.permit = permit
    }

    /// 业务作用：阻止全局失权、超量或迟到工作被当成个别文件访问失败。
    /// 参数说明: 无。
    /// 返回：明确未取消且预算尚可时继续，否则抛出全局停止原因。
    func check() throws {
        guard permit() else {
            throw CancellationError()
        }
        guard .now < deadline else {
            throw NateError.message("目录比较超过共同读取期限。")
        }
        guard entries <= entryLimit else {
            throw NateError.message("两侧目录合计超过 \(entryLimit) 个条目。")
        }
        guard bytes <= byteLimit else {
            throw NateError.message("两侧原文件内容对照超过 \(byteLimit) 字节。")
        }
    }

    /// 业务作用：目录项尚未分配时先向整个请求登记一项，深层树不能绕过全局上限。
    /// 参数说明: 无。
    /// 返回：成功保留一个条目额度；超限终止整份清单。
    func countEntry() throws {
        entries += 1
        try check()
    }

    /// 业务作用：读取块之前向双侧共同字节预算扣除同一范围的实际工作量。
    /// 参数说明:
    /// - count: 两个描述符下一步共同需要读取的总字节数。
    /// 返回：只有完整块在额度内才允许发起读取。
    func countBytes(_ count: Int) throws {
        bytes += Int64(count)
        try check()
    }
}
