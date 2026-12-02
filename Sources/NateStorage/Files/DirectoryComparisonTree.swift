import Darwin
import Foundation
import NateCore

struct DirectoryComparisonTree {
    let root: URL
    let rootStamp: DirectoryStamp
    let entries: [Data: DirectoryComparisonEntry]
    private let problems: [Data: String]
    private let directories: [(URL, DirectoryStamp)]

    /// 业务作用：沿用户指定的根逐层枚举完整清单，发现不稳定的子树时保留它的未知前缀。
    /// 参数说明:
    /// - root: 原用户确认的本地目录。
    /// - budget: 两侧共同的工作量和读取许可。
    /// 返回：可确认的相对路径、文件证据与不可确认的子树范围。根目录不可读取则整次失败。
    init(root: URL, budget: DirectoryComparisonBudget) throws {
        self.root = root
        try budget.check()
        let rootStamp = try DirectoryContents.observe(root: root, directory: root, permit: budget.permit)
        self.rootStamp = rootStamp
        var entries: [Data: DirectoryComparisonEntry] = [:]
        var problems: [Data: String] = [:]
        var directories: [(URL, DirectoryStamp)] = []
        var pending: [(url: URL, path: String, depth: Int)] = [(root, "", 0)]
        while let work = pending.popLast() {
            try budget.check()
            let key = Data(work.path.utf8)
            guard work.depth <= 128 else {
                problems[key] = "目录层级超过 128，剩余内容未确认。"
                continue
            }
            do {
                let listing = try Self.read(
                    root: root,
                    rootStamp: rootStamp,
                    directory: work.url,
                    relative: work.path,
                    budget: budget
                )
                directories.append((work.url, listing.stamp))
                for entry in listing.entries {
                    let entryKey = Data(entry.relativePath.utf8)
                    entries[entryKey] = entry
                    if let reason = entry.failure {
                        problems[entryKey] = reason
                    }
                    else if entry.kind == .directory {
                        pending.append((entry.url, entry.relativePath, work.depth + 1))
                    }
                }
            }
            catch {
                try budget.check()
                guard !work.path.isEmpty else {
                    throw error
                }
                problems[key] = error.localizedDescription
            }
        }
        self.entries = entries
        self.problems = problems
        self.directories = directories
    }

    /// 业务作用：查明原路径及其任一祖先是否缺少可验证范围，无法枚举的另一侧不能证明不存在。
    /// 参数说明:
    /// - relative: 列表候选的精确相对路径。
    /// 返回：最近无法完整确认的来源及原因，无此限制时为空。
    func problem(at relative: String) -> String? {
        guard !problems.isEmpty else {
            return nil
        }
        var path = relative[...]
        while !path.isEmpty {
            if let reason = problems[Data(path.utf8)] {
                return reason
            }
            guard let slash = path.lastIndex(of: "/") else {
                break
            }
            path = path[..<slash]
        }
        return nil
    }

    /// 业务作用：结果发布前重新核对确切可读目录的身份及目录清单日期，阻止失效树产生完整结论。
    /// 参数说明:
    /// - budget: 比较请求共享的截止与许可。
    /// 返回：全部已读目录原身份仍有效时继续，变化或取消时要求重新比较。
    func verifyDirectories(budget: DirectoryComparisonBudget) throws {
        try verifyRoot(budget: budget)
        for (directory, stamp) in directories {
            try budget.check()
            // 原根仍有效也不能证明下级目录列表没有改动，必须单独核对已读范围。
            guard
                stamp
                    == (try DirectoryContents.observe(root: root, directory: directory, permit: budget.permit))
            else {
                throw NateError.message("已比较的目录在扫描期间发生变化：\(directory.path)")
            }
        }
        try verifyRoot(budget: budget)
    }

    /// 业务作用：原路径被替换后，旧成功读取不得借后来出现的同名根目录发布。
    /// 参数说明:
    /// - budget: 整次请求仍持有的读权限。
    /// 返回：原根身份及状态时间相同才允许使用。
    private func verifyRoot(budget: DirectoryComparisonBudget) throws {
        try budget.check()
        guard rootStamp == (try DirectoryContents.observe(root: root, directory: root, permit: budget.permit))
        else {
            throw NateError.message("比较的根目录已改变：\(root.path)")
        }
    }

    /// 业务作用：完整枚举单层并以无链接的导航建立子项证据，隐藏项和文件包内容同样进入比较。
    /// 参数说明:
    /// - root: 原选定目录的访问边界。
    /// - rootStamp: 当前比较原根的完整状态。
    /// - directory: 此次实际枚举的目录。
    /// - relative: 当前目录的精确相对路径。
    /// - budget: 两侧共同预算。
    /// 返回：完整单层条目与准确目录状态，枚举中断或状态改变时不返回部分列表。
    private static func read(
        root: URL,
        rootStamp: DirectoryStamp,
        directory: URL,
        relative: String,
        budget: DirectoryComparisonBudget
    ) throws -> (entries: [DirectoryComparisonEntry], stamp: DirectoryStamp) {
        let descriptor = try DirectoryContents.openDirectory(
            root: root,
            directory: directory,
            permit: budget.permit
        )
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw directoryComparisonError("无法枚举比较目录")
        }
        defer {
            closedir(stream)
        }
        let stamp = try DirectoryContents.stamp(descriptor)
        var records: [DirectoryComparisonEntry] = []
        while true {
            try budget.check()
            errno = 0
            guard let current = readdir(stream) else {
                guard errno == 0 else {
                    throw directoryComparisonError("比较目录枚举中断")
                }
                break
            }
            var rawName = current.pointee.d_name
            let name = withUnsafePointer(to: &rawName) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let name, !name.isEmpty else {
                throw NateError.message("目录包含无法以 UTF-8 无损显示的文件名，此目录未确认。")
            }
            if name == "." || name == ".." {
                continue
            }
            try budget.countEntry()
            var metadata = stat()
            let exists = fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0
            let observation = exists ? DirectoryComparisonFileStamp(metadata) : nil
            let failure = exists ? nil : directoryComparisonError("无法确认目录项").localizedDescription
            let kind = observation?.kind ?? .unknown
            let path = relative.isEmpty ? name : relative + "/" + name
            let url = directory.appendingPathComponent(name, isDirectory: kind == .directory)
            records.append(
                DirectoryComparisonEntry(
                    root: root,
                    rootStamp: rootStamp,
                    url: url,
                    name: name,
                    relativePath: path,
                    kind: kind,
                    stamp: observation,
                    failure: failure
                )
            )
        }
        // 读取结束时必须仍拥有初始清单状态，不能把并发增删之后的部分结果作为完整目录。
        guard stamp == (try DirectoryContents.stamp(descriptor)) else {
            throw NateError.message("比较期间目录内容改变：\(directory.path)")
        }
        return (records, stamp)
    }
}

/// 业务作用：在相关系统调用后立即捕获实际文件访问错误，未读情况不会变成空文件或空目录。
/// 参数说明:
/// - operation: 正在执行的实际目录比较步骤。
/// 返回：保留当前系统失败原因的用户可读错误。
func directoryComparisonError(_ operation: String) -> NateError {
    NateError.message(operation + "：" + String(cString: strerror(errno)))
}
