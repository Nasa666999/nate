import Darwin
import Foundation
import NateCore

struct DirectoryComparisonFileStamp: Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let kind: DirectoryComparisonKind
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    /// 业务作用：文件证明绑定到扫描时的原对象及完整观测时间，可区别同路径替换和同尺寸修改。
    /// 参数说明:
    /// - value: 不跟随链接的实际文件元数据。
    /// 返回：后台比较及后续打开可以复验的不可变证据。
    init(_ value: stat) {
        device = value.st_dev
        inode = value.st_ino
        kind =
            switch value.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symbolicLink
            default: .special(value.st_mode & S_IFMT)
            }
        size = value.st_size
        modifiedSeconds = value.st_mtimespec.tv_sec
        modifiedNanos = value.st_mtimespec.tv_nsec
        changedSeconds = value.st_ctimespec.tv_sec
        changedNanos = value.st_ctimespec.tv_nsec
    }
}

struct DirectoryComparisonEntry: Sendable {
    let root: URL
    let rootStamp: DirectoryStamp
    let url: URL
    let name: String
    let relativePath: String
    let kind: DirectoryComparisonKind
    let stamp: DirectoryComparisonFileStamp?
    let failure: String?

    /// 业务作用：只有普通文件拥有可以交给文本比较的源证据。
    /// 参数说明: 无。
    /// 返回：路径、原根与普通文件身份均齐备时提供打开证明，其它项为空。
    var file: DirectoryComparisonFile? {
        guard kind == .file, let stamp else {
            return nil
        }
        return DirectoryComparisonFile(root: root, rootStamp: rootStamp, url: url, name: name, stamp: stamp)
    }

    /// 业务作用：仅比较已证实类型一致的两项，普通文件逐字节读取，链接比较自身路径文字。
    /// 参数说明:
    /// - other: 另一侧相同相对路径的条目。
    /// - budget: 双侧原字节读取与取消预算。
    /// 返回：所支持内容完全一致时为真，读取失败或特殊文件缺乏证据时抛错。
    func hasSameContent(as other: DirectoryComparisonEntry, budget: DirectoryComparisonBudget) throws -> Bool
    {
        switch kind {
        case .directory:
            return true
        case .file:
            guard let left = file, let right = other.file else {
                throw NateError.message("缺少普通文件的原始身份。")
            }
            return try left.hasSameBytes(as: right, budget: budget)
        case .symbolicLink:
            let left = try linkText(budget: budget)
            let right = try other.linkText(budget: budget)
            return left == right
        case .special, .unknown:
            throw NateError.message("该文件只支持类型对照，未读取设备或管道。")
        }
    }

    /// 业务作用：读取链接自己存储的字节，禁用对链接目标的路径访问。
    /// 参数说明:
    /// - budget: 当前链接比较的共享执行资格。
    /// 返回：完整链接文本，不访问链接指向的文件或目录；链接状态变化则抛错。
    private func linkText(budget: DirectoryComparisonBudget) throws -> Data {
        guard let stamp else {
            throw NateError.message("缺少符号链接的原始身份。")
        }
        let link = DirectoryComparisonFile(
            root: root,
            rootStamp: rootStamp,
            url: url,
            name: name,
            stamp: stamp
        )
        return try link.withVerifiedParent(permit: budget.permit) { parent in
            try budget.check()
            var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = try bytes.withUnsafeMutableBytes { storage in
                guard let address = storage.baseAddress else {
                    throw NateError.message("缺少链接读取缓冲区。")
                }
                return readlinkat(parent, name, address.assumingMemoryBound(to: CChar.self), storage.count)
            }
            guard length >= 0 else {
                throw directoryComparisonError("无法读取符号链接")
            }
            guard length < bytes.count else {
                throw NateError.message("符号链接文本超过完整读取容量。")
            }
            try budget.countBytes(length)
            return Data(bytes.prefix(length))
        }
    }
}

public struct DirectoryComparisonFile: Sendable {
    let root: URL
    let rootStamp: DirectoryStamp
    public let url: URL
    let name: String
    let stamp: DirectoryComparisonFileStamp

    /// 业务作用：从结果打开文本时，原根、父目录和文件身份必须仍对应扫描结果。
    /// 参数说明:
    /// - catalog: 当前受支持的传统编码表。
    /// - permit: 本次用户选中的结果仍持有读取资格。
    /// 返回：通过锚定目录读到的完整文本及精确保存基线，失效或非法编码抛错。
    public func load(catalog: LegacyCodecCatalog?, permit: @escaping @Sendable () -> Bool) throws
        -> LoadedFile
    {
        try verifyRoot(permit: permit)
        let loaded = try withVerifiedParent(permit: permit) { parent in
            try FileStorage.loadForDirectoryComparison(url, in: parent, catalog: catalog, permit: permit)
        }
        try verifyRoot(permit: permit)
        return loaded
    }

    /// 业务作用：无法可靠解码时，用同一份原目录证据读取完整文件原字节供比较。
    /// 参数说明:
    /// - maximumBytes: 本次原始字节对照允许读取的最大单侧容量。
    /// - permit: 原目录结果仍持有的读取资格。
    /// 返回：受父目录锚定的真实稳定内容。路径变化、取消或超限时抛错。
    public func readBytes(maximumBytes: Int, permit: @Sendable () -> Bool) throws -> Data {
        try verifyRoot(permit: permit)
        let data = try withVerifiedParent(permit: permit) { parent in
            try FileStorage.readEvidence(
                url,
                collectBytes: true,
                maximumBytes: maximumBytes,
                directory: parent,
                permit: permit
            ).data
        }
        try verifyRoot(permit: permit)
        return data
    }

    /// 业务作用：比较已配对的常规文件内容，块读取与实际文件描述符绑定并防止链接或管道代入。
    /// 参数说明:
    /// - other: 对面的普通文件。
    /// - budget: 两侧共同的工作量、读取时限及权限。
    /// 返回：经过完整逐字节对照后相等时为真；已证实不同的长度或块可以立即结束。
    func hasSameBytes(as other: DirectoryComparisonFile, budget: DirectoryComparisonBudget) throws -> Bool {
        try withVerifiedParent(permit: budget.permit) { leftParent in
            try other.withVerifiedParent(permit: budget.permit) { rightParent in
                guard stamp.size == other.stamp.size else {
                    return false
                }
                guard stamp.size >= 0 else {
                    throw NateError.message("文件返回了无效的内容长度。")
                }
                let left = try openFile(in: leftParent)
                defer {
                    close(left)
                }
                let right = try other.openFile(in: rightParent)
                defer {
                    close(right)
                }
                let block = min(FileStorage.ioBlockBytes, Int(stamp.size))
                var a = [UInt8](repeating: 0, count: block)
                var b = [UInt8](repeating: 0, count: block)
                var offset: Int64 = 0
                var equal = true
                while offset < stamp.size {
                    let count = Int(min(Int64(block), stamp.size - offset))
                    try budget.countBytes(count * 2)
                    try Self.read(left, into: &a, count: count, offset: offset, budget: budget)
                    try Self.read(right, into: &b, count: count, offset: offset, budget: budget)
                    if !a.prefix(count).elementsEqual(b.prefix(count)) {
                        equal = false
                        break
                    }
                    offset += Int64(count)
                }
                try verifyFile(left)
                try other.verifyFile(right)
                return equal
            }
        }
    }

    /// 业务作用：按原根逐级打开父目录，读前读后同时复验实际目录及目标项。
    /// 参数说明:
    /// - permit: 读取该条目的当前获准权限。
    /// - operation: 只在此父目录描述符下执行的读取操作。
    /// 返回：稳定来源的读取数据，原名称被调换或目录走向改变时丢弃结果。
    func withVerifiedParent<Value>(permit: @Sendable () -> Bool, _ operation: (Int32) throws -> Value) throws
        -> Value
    {
        let parent = url.deletingLastPathComponent()
        let descriptor = try DirectoryContents.openDirectory(root: root, directory: parent, permit: permit)
        defer {
            close(descriptor)
        }
        let parentStamp = try DirectoryContents.stamp(descriptor)
        try verifyPath(in: descriptor)
        let result = try operation(descriptor)
        try verifyPath(in: descriptor)
        // 保留描述符可以防止读入另一文件，但其父目录已离开原路径时仍不能交付结果。
        guard parentStamp == (try DirectoryContents.observe(root: root, directory: parent, permit: permit))
        else {
            throw NateError.message("比较期间父目录已改变，请重新比较。")
        }
        return result
    }

    /// 业务作用：结果跳转前核对原选定的目录根仍是扫描时的层级。
    /// 参数说明:
    /// - permit: 请求仍有效的读取权限。
    /// 返回：证明原根时继续，重命名或换为链接后要求重新扫描。
    private func verifyRoot(permit: @Sendable () -> Bool) throws {
        guard rootStamp == (try DirectoryContents.observe(root: root, directory: root, permit: permit))
        else {
            throw NateError.message("比较根目录已改变，请重新比较。")
        }
    }

    /// 业务作用：比较只能继续读取扫描时看到的确切目录项，文件类型或内容时间改变必须重新确认。
    /// 参数说明:
    /// - parent: 已定位在原根下的父目录描述符。
    /// 返回：对应名称仍指向原对象时继续，失效时以可见原因拒绝。
    private func verifyPath(in parent: Int32) throws {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0,
            DirectoryComparisonFileStamp(value) == stamp
        else {
            throw NateError.message("原文件已改变或已移除，请重新比较：\(url.path)")
        }
    }

    /// 业务作用：只在锚定的父目录内打开普通文件，链接及管道不能被当成内容读取源。
    /// 参数说明:
    /// - parent: 已定位在原根下的父目录描述符。
    /// 返回：已验证的只读描述符，调用者负责关闭。
    private func openFile(in parent: Int32) throws -> Int32 {
        let descriptor = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw directoryComparisonError("无法读取比较文件")
        }
        do {
            try verifyFile(descriptor)
            return descriptor
        }
        catch {
            close(descriptor)
            throw error
        }
    }

    /// 业务作用：读前及读后验证当前描述符的文件身份、模式和内容观测。
    /// 参数说明:
    /// - descriptor: 由原目录项打开的只读文件描述符。
    /// 返回：文件完整、稳定且为普通文件时继续，否则不能输出比较结论。
    private func verifyFile(_ descriptor: Int32) throws {
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
            DirectoryComparisonFileStamp(value) == stamp
        else {
            throw NateError.message("文件在比较读取期间发生变化，请重新比较。")
        }
    }

    /// 业务作用：完整读取确定的一块原字节，正常短读和中断不能被误判为差异。
    /// 参数说明:
    /// - descriptor: 已绑定实际文件的只读描述符。
    /// - buffer: 调用方复用的有界数据块。
    /// - count: 此块所需的完整原字节数。
    /// - offset: 原文件的绝对字节位置。
    /// - budget: 允许继续本次已计费读取的全局资格。
    /// 返回：完整原块写入缓冲区；文件提前结束或系统读取出错时抛错。
    private static func read(
        _ descriptor: Int32,
        into buffer: inout [UInt8],
        count: Int,
        offset: Int64,
        budget: DirectoryComparisonBudget
    ) throws {
        var filled = 0
        while filled < count {
            try budget.check()
            let amount = try buffer.withUnsafeMutableBytes { storage in
                guard let address = storage.baseAddress else {
                    throw NateError.message("缺少比较文件读取缓冲区。")
                }
                return pread(
                    descriptor,
                    address.advanced(by: filled),
                    count - filled,
                    off_t(offset) + off_t(filled)
                )
            }
            if amount < 0 && errno == EINTR {
                continue
            }
            guard amount > 0 else {
                if amount == 0 {
                    throw NateError.message("比较期间文件提前结束。")
                }
                throw directoryComparisonError("比较文件读取中断")
            }
            filled += amount
        }
    }
}
