import CryptoKit
import Darwin
import Foundation
import NateCore

public struct DiskBaseline: Sendable, Codable, Equatable {
    public var device: UInt64
    public var inode: UInt64
    public var digest: String
    public var resolvedPath: String
    public var volumeUUID: UUID? = nil

    /// 业务作用：从旧恢复记录重新确认原路径，已持久记录的磁盘卷必须延续到本次绑定。
    /// 参数说明:
    /// - archived: 恢复记录保存的磁盘证据，旧归档可能没有卷身份。
    /// 返回：原身份、路径和摘要均一致且已记录的卷身份未变化时为真；通过后应使用本次全新基线。
    public func matchesRecoveredBaseline(_ archived: DiskBaseline) -> Bool {
        // 缺少卷 UUID 的旧归档继续按原有设备与字节证据核验，重新绑定时立即取得本次卷证据。
        device == archived.device && inode == archived.inode
            && digest == archived.digest && resolvedPath == archived.resolvedPath
            && (archived.volumeUUID == nil || volumeUUID == archived.volumeUUID)
    }
}

public struct LoadedFile: Sendable {
    public let url: URL
    public let tree: PieceTree
    public let encoding: TextEncoding
    public let observation: FileObservation
    public let originalBytes: Data
    public let inferred: Bool
    public let lineEnding: LineEnding

    /// 业务作用：保留载入正文所对应的原磁盘基线，普通调用方与卷证据共享一次读取。
    /// 参数说明: 无。
    /// 返回：已验证的身份、原路径和完整原字节摘要。
    public var baseline: DiskBaseline {
        observation.baseline
    }

    /// 业务作用：需要完整字符串的调用方可读取原正文，正常文件打开直接使用分块正文树。
    /// 参数说明: 无。
    /// 返回：保留全部原 Unicode 标量的正文。
    public var text: String {
        tree.text()
    }
}

public struct FileDecodingFailure: Error, LocalizedError, Sendable {
    let reason: String
    public let baseline: DiskBaseline
    public let suggestedEncoding: TextEncoding?

    /// 业务作用：保留真实解码失败说明，编码候选作为独立的用户提示。
    /// 参数说明: 无。
    /// 返回：当前原字节无法严格解码的原因。
    public var errorDescription: String? {
        reason
    }
}

public enum FileStorage {
    /// 业务作用：记录真实身份与全部字节证据，同大小改写不能绕过冲突检测。
    /// 参数说明:
    /// - url: 用户目标路径。
    /// - permit: 完整证据读取的请求权限。
    /// 返回：真实目标、文件身份和内容摘要。
    public static func baseline(
        _ url: URL,
        permit: @Sendable () -> Bool = {
            true
        }
    ) throws -> DiskBaseline {
        try observeBaseline(url, permit: permit).baseline
    }

    /// 业务作用：从同次读取获得可用于原路径匹配的基线与实际原字节长度。
    /// 参数说明:
    /// - url: 当前监视的原路径。
    /// - permit: 完整证据读取仍有效的请求权限。
    /// 返回：原始长度与精确基线来自同次读取；原文件变化时拒绝部分证据。
    public static func observeBaseline(
        _ url: URL,
        permit: @Sendable () -> Bool = {
            true
        }
    ) throws -> (baseline: DiskBaseline, byteCount: Int64) {
        let observation = try observeFile(url, permit: permit)
        return (observation.baseline, observation.byteCount)
    }

    /// 业务作用：从同一已打开描述符取得卷身份与完整摘要，换卷后相同设备号不能继承原权限。
    /// 参数说明:
    /// - url: 待观察的真实文件。
    /// - permit: 观察期间仍有效的请求权限。
    /// 返回：字节长度、磁盘基线及已证实卷身份；读取中变化时拒绝。
    public static func observeFile(
        _ url: URL,
        permit: @Sendable () -> Bool = {
            true
        }
    ) throws -> FileObservation {
        try readEvidence(
            url,
            collectBytes: false,
            maximumBytes: Int.max,
            permit: permit
        ).observation
    }

    /// 业务作用：固定描述符读取并复验路径，防止将多个外部修订拼为同一缓冲区。
    /// 参数说明:
    /// - url: 待打开文件。
    /// - encoding: 可选的用户指定解释方式。
    /// - catalog: 注入的严格代码页映射。
    /// - readsEncodingDeclarations: 允许按文件首部的 XML 或 HTML 声明自动解释时为真。
    /// - fallbackEncoding: 可选的传统文件回退编码，严格 UTF-8 失败时才使用。
    /// - suggestsLegacyEncoding: 缺少其它编码证据时是否为手动重新解释提供统计候选。
    /// - maximumBytes: 原字节读取上限，超过时在分配完整正文前拒绝。
    /// - permit: 等待与读取期间有效的请求权限。
    /// 返回：正文、原始字节与同描述符的身份及摘要；读取中变化时失败。
    public static func load(
        _ url: URL,
        encoding: TextEncoding? = nil,
        catalog: LegacyCodecCatalog? = nil,
        readsEncodingDeclarations: Bool = true,
        fallbackEncoding: TextEncoding? = nil,
        suggestsLegacyEncoding: Bool = false,
        maximumBytes: Int = Int.max,
        permit: @Sendable () -> Bool = {
            true
        }
    )
        throws -> LoadedFile
    {
        try loadText(
            url,
            directory: nil,
            encoding: encoding,
            catalog: catalog,
            readsEncodingDeclarations: readsEncodingDeclarations,
            fallbackEncoding: fallbackEncoding,
            suggestsLegacyEncoding: suggestsLegacyEncoding,
            maximumBytes: maximumBytes,
            permit: permit
        )
    }

    /// 业务作用：目录结果沿固定的父目录读取同一目标，禁止输入路径临时变成范围外链接。
    /// 参数说明:
    /// - url: 结果记录的确切普通文件名及位置。
    /// - directory: 已由目录比较复验并持有的父目录描述符。
    /// - catalog: 可用的传统编码资源。
    /// - permit: 仍可读取该条目的实际权限。
    /// 返回：与普通打开使用同一严格解码语义的有限内容以及保存证据。
    static func loadForDirectoryComparison(
        _ url: URL,
        in directory: Int32,
        catalog: LegacyCodecCatalog?,
        permit: @Sendable () -> Bool
    ) throws -> LoadedFile {
        try loadText(
            url,
            directory: directory,
            encoding: nil,
            catalog: catalog,
            readsEncodingDeclarations: true,
            fallbackEncoding: nil,
            suggestsLegacyEncoding: false,
            maximumBytes: 1_073_741_824,
            permit: permit
        )
    }

    /// 业务作用：从已确认的用户路径或固定目录描述符读取并完成同一次严格解码。
    /// 参数说明:
    /// - url: 原文件读取目标及编码声明路径。
    /// - directory: 已固定的父目录，省略时使用正常路径身份解析。
    /// - encoding: 明确指定的解释方式。
    /// - catalog: 严格传统代码页映射。
    /// - readsEncodingDeclarations: 是否读 XML 或 HTML 头部声明。
    /// - fallbackEncoding: 当缺少编码证据时采用的明确传统回退。
    /// - suggestsLegacyEncoding: 是否允许在失败后报告候选编码。
    /// - maximumBytes: 完整的输入字节上限。
    /// - permit: 原文件仍持有的读取资格。
    /// 返回：来自一份完整且未改变的文件的正文和凭证，取消或解码失败不交付部分内容。
    private static func loadText(
        _ url: URL,
        directory: Int32?,
        encoding: TextEncoding?,
        catalog: LegacyCodecCatalog?,
        readsEncodingDeclarations: Bool,
        fallbackEncoding: TextEncoding?,
        suggestsLegacyEncoding: Bool,
        maximumBytes: Int,
        permit: @Sendable () -> Bool
    ) throws -> LoadedFile {
        var stream = FileTextDecoding(
            pathExtension: url.pathExtension,
            explicit: encoding,
            catalog: catalog,
            readsEncodingDeclarations: readsEncodingDeclarations
        )
        let bytes = try readEvidence(
            url,
            collectBytes: true,
            maximumBytes: maximumBytes,
            directory: directory,
            consume: { stream.consume($0) },
            permit: permit
        )
        let data = bytes.data
        let decoded: (tree: PieceTree, encoding: TextEncoding, inferred: Bool)
        // 只有整次原字节读取经复验且请求仍有效时，才可完成解码并准备发布。
        guard permit() else {
            throw CancellationError()
        }
        do {
            decoded = try stream.finish(
                original: data,
                fallbackEncoding: fallbackEncoding,
                permit: permit
            )
        }
        catch is CancellationError {
            throw CancellationError()
        }
        catch {
            // 只有未知编码可以探测。BOM、声明或显式选择失败时，仍说明对应证据与障碍。
            guard permit() else {
                throw CancellationError()
            }
            let suggestion: TextEncoding? =
                if suggestsLegacyEncoding && error is UnidentifiedFileEncoding {
                    FileEncodingSuggestion.candidate(in: data, catalog: catalog)
                }
                else {
                    nil
                }
            // 候选也属于这次读取。撤销后既不能发布候选，也不能发布迟到的解码错误。
            guard permit() else {
                throw CancellationError()
            }
            throw FileDecodingFailure(
                reason: error.localizedDescription,
                baseline: bytes.baseline,
                suggestedEncoding: suggestion
            )
        }
        guard permit() else {
            throw CancellationError()
        }
        return LoadedFile(
            url: url.standardizedFileURL,
            tree: decoded.tree,
            encoding: decoded.encoding,
            observation: bytes.observation,
            originalBytes: data,
            inferred: decoded.inferred,
            lineEnding: LineEnding.detect(decoded.tree)
        )
    }

    /// 业务作用：安全发布一个固定保存快照，不允许旧基线覆盖外部变更。
    /// 参数说明:
    /// - data: 已完成严格编码的文件字节。
    /// - url: 用户确认的目标。
    /// - expected: 已有文件必须匹配的基线；新建目标必须不存在。
    /// - resolvingDirectoryLinks: 用户文件可沿已确认的目录别名，专属配置关闭此项以逐层拒绝目录链接。
    /// - permit: 发布前仍必须有效的请求权限。
    /// - authority: 单次发布权，防止取消与原子替换之间出现不确定的授权顺序。
    /// - observe: 实际执行阶段的只读观察入口。
    /// 返回：写入、同步与替换完成后的真实基线。
    public static func save(
        _ data: Data,
        to url: URL,
        expected: DiskBaseline?,
        resolvingDirectoryLinks: Bool = true,
        permit: @Sendable () -> Bool = {
            true
        },
        authority: (any FilePublicationAuthority)? = nil,
        observe: FileSaveObservation = {
            _ in
        }
    ) throws -> DiskBaseline {
        try save(
            FileWriteContent(bytes: data),
            to: url,
            expected: expected,
            resolvingDirectoryLinks: resolvingDirectoryLinks,
            permit: permit,
            authority: authority,
            observe: observe
        )
    }

    /// 业务作用：将固定内容逐块写入同目录临时文件，完成证据核验才可一次发布。
    /// 参数说明:
    /// - content: 原始固定字节或已经完整编码预检的文档。
    /// - url: 用户确认的目标。
    /// - expected: 已有文件的完整基线，为空时仅允许新建。
    /// - resolvingDirectoryLinks: 是否允许沿已确认的目录别名。
    /// - permit: 发布前等待、编码及写入的继续权限。
    /// - authority: 防止取消与替换无法判定先后的单次发布权。
    /// - observe: 记录实际持久化阶段的入口。
    /// 返回：同步并复验同一文件的保存点，发布前失败保留原目标。
    public static func save(
        _ content: FileWriteContent,
        to url: URL,
        expected: DiskBaseline?,
        resolvingDirectoryLinks: Bool = true,
        permit: @Sendable () -> Bool = { true },
        authority: (any FilePublicationAuthority)? = nil,
        observe: FileSaveObservation = { _ in }
    ) throws -> DiskBaseline {
        guard permit() else {
            throw CancellationError()
        }
        try validateFileURL(url)
        observe(.checkingBaseline)
        let target: URL
        if let expected {
            target = URL(fileURLWithPath: expected.resolvedPath)
        }
        else {
            let parent = url.deletingLastPathComponent()
            let fixed =
                resolvingDirectoryLinks
                ? parent.resolvingSymlinksInPath().standardizedFileURL : parent.standardizedFileURL
            target = fixed.appendingPathComponent(url.lastPathComponent)
        }
        // 新目标尚不存在时不能依赖整条路径解析；先固定已有父目录，避免别名在发布前后产生不同路径证据。
        let publishedPath = target.path
        // 符号链接仅写确认过的目标；删除或换目标都必须先重新授权。
        if let expected {
            try verifyOriginalForSave(content, at: url, expected: expected, permit: permit)
            var metadata = stat()
            guard stat(target.path, &metadata) == 0 else {
                throw posix("无法复验原文件身份")
            }
            guard metadata.st_nlink <= 1 else {
                throw NateError.message("文件具有硬链接，安全替换会改变共享语义，请另存为。")
            }
            guard FileManager.default.isWritableFile(atPath: target.path) else {
                throw NateError.message("原文件不可写，恢复副本仍独立保存。")
            }
        }
        else if FileManager.default.fileExists(atPath: target.path) {
            throw NateError.message("保存目标已存在，必须先确认其当前内容。")
        }
        // 目录读取可能等待系统隐私授权，必须在替换原文件之前取得同步描述符，不能先产生未确认覆盖。
        observe(.preparingDirectory)
        let parent = target.deletingLastPathComponent()
        let directory: Int32
        if resolvingDirectoryLinks {
            // 用户目录允许已确认的链接别名，实际描述符身份与发布前路径复验共同约束目标。
            directory = Darwin.open(
                parent.resolvingSymlinksInPath().standardizedFileURL.path,
                O_RDONLY | O_CLOEXEC | O_DIRECTORY
            )
        }
        else {
            // 私有配置逐段以 O_NOFOLLOW 取得原目录描述符，路径复验之间的新链接也不能取得写入权。
            directory = try DirectoryContents.openDirectory(
                root: URL(fileURLWithPath: "/", isDirectory: true),
                directory: parent,
                permit: permit
            )
        }
        guard directory >= 0 else {
            throw posix("无法取得目标目录同步权限，原文件未覆盖")
        }
        defer {
            Darwin.close(directory)
        }
        var directoryIdentity = stat()
        guard fstat(directory, &directoryIdentity) == 0 else {
            throw posix("无法确认目标目录身份，原文件未覆盖")
        }
        // 目录打开期间也可能换卷。新卷不能接收借原文件授权创建的临时正文。
        if let originalVolume = expected?.volumeUUID, volumeUUID(of: directory) != originalVolume {
            throw NateError.message("外部冲突：目标目录已换卷或原卷身份不可用，原文件未覆盖。")
        }
        guard permit() else {
            throw CancellationError()
        }
        let temporary = ".nate-\(UUID().uuidString)"
        let fd = Darwin.openat(
            directory,
            temporary,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            0o600
        )
        guard fd >= 0 else {
            throw posix("无法创建同目录临时文件")
        }
        observe(.writingTemporary)
        var published = false
        defer {
            if !published {
                var held = stat()
                var path = stat()
                // 目录移动后仍只清理本次描述符对应的临时项，不能按旧绝对路径删除未知的新文件。
                if fstat(fd, &held) == 0,
                    fstatat(directory, temporary, &path, AT_SYMLINK_NOFOLLOW) == 0,
                    held.st_dev == path.st_dev, held.st_ino == path.st_ino
                {
                    Darwin.unlinkat(directory, temporary, 0)
                }
            }
            Darwin.close(fd)
        }
        // 只有源快照在临时输出中重现预检摘要，才能继续复制元数据和取得发布权。
        let expectedDigest = try writeContents(content, to: fd, permit: permit)
        if let expected {
            observe(.preservingMetadata)
            let source = Darwin.openat(
                directory,
                target.lastPathComponent,
                O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
            )
            guard source >= 0 else {
                throw posix("无法读取原文件元数据")
            }
            defer {
                Darwin.close(source)
            }
            var metadata = stat()
            // 元数据来源必须仍是授权原文件，不跟随发布前临时改向的链接。
            guard fstat(source, &metadata) == 0,
                UInt64(UInt32(bitPattern: metadata.st_dev)) == expected.device,
                metadata.st_ino == expected.inode, metadata.st_nlink <= 1,
                volumeUUID(of: source) == expected.volumeUUID
            else {
                throw NateError.message("原文件元数据身份发生外部变化，覆盖已停止。")
            }
            guard fchmod(fd, metadata.st_mode & 0o7777) == 0 else {
                throw posix("无法保留文件权限")
            }
            // 元数据与 ACL 在发布前复制，原文件尚未被替换。
            guard fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw posix("无法保留文件元数据")
            }
        }
        guard permit() else {
            throw CancellationError()
        }
        observe(.synchronizingFile)
        try synchronize(fd)
        // 最后一次复验尽量缩小外部非协作写入的竞争窗口。
        observe(.revalidatingBaseline)
        if let expected {
            guard try baseline(url, permit: permit) == expected else {
                throw NateError.message("发布前检测到外部变化，保留本地正文并停止覆盖。")
            }
        }
        else {
            guard !FileManager.default.fileExists(atPath: target.path) else {
                throw NateError.message("新建目标已被其他进程占用。")
            }
        }
        let flags: UInt32 = expected == nil ? UInt32(RENAME_EXCL) : 0
        var currentDirectory = stat()
        // 同步描述符与即将发布的路径必须仍属于同一目录，目录被替换后不能继续沿用旧同步权威。
        let directoryCheck: Int32
        if resolvingDirectoryLinks {
            directoryCheck = stat(parent.path, &currentDirectory)
        }
        else {
            // 发布仍沿已取得的目录描述符执行，当前路径必须再次通过逐层无链接验证并指向同一目录。
            let verified = try DirectoryContents.openDirectory(
                root: URL(fileURLWithPath: "/", isDirectory: true),
                directory: parent,
                permit: permit
            )
            directoryCheck = fstat(verified, &currentDirectory)
            Darwin.close(verified)
        }
        guard directoryCheck == 0,
            currentDirectory.st_dev == directoryIdentity.st_dev,
            currentDirectory.st_ino == directoryIdentity.st_ino
        else {
            throw NateError.message("发布前目标目录发生外部变化，原文件未覆盖。")
        }
        var prepared = stat()
        var temporaryPath = stat()
        // 发布名称必须仍指向本次输出描述符，未知替换或链接不能借用当前保存的发布权限。
        guard fstat(fd, &prepared) == 0,
            fstatat(directory, temporary, &temporaryPath, AT_SYMLINK_NOFOLLOW) == 0,
            temporaryPath.st_mode & S_IFMT == S_IFREG, temporaryPath.st_nlink == 1,
            sameObservation(prepared, temporaryPath)
        else {
            throw NateError.message("发布前临时内容身份发生外部变化，原文件未覆盖。")
        }
        // 取消只在发布前停止；替换已经发生后必须继续确认实际持久化阶段。
        guard permit() else {
            throw CancellationError()
        }
        // 发布权只使用一次；取得权威后即使收到取消，也必须继续确认实际替换和同步结果。
        if let authority {
            try authority.publish {
                try publishReplacement(
                    temporary,
                    to: target.lastPathComponent,
                    directory: directory,
                    flags: flags,
                    observe: observe
                )
            }
        }
        else {
            try publishReplacement(
                temporary,
                to: target.lastPathComponent,
                directory: directory,
                flags: flags,
                observe: observe
            )
        }
        published = true
        observe(.published)
        observe(.synchronizingDirectory)
        guard fsync(directory) == 0 else {
            throw NateError.message("内容已替换，但目录同步失败，请检查磁盘实际状态。")
        }
        observe(.confirmingSavedFile)
        let result = try baseline(url)
        var publishedMetadata = stat()
        // 写后证据必须属于本次替换的描述符与固定字节，否则不能把外部正文冒认为本次保存点。
        guard fstat(fd, &publishedMetadata) == 0,
            result.device == UInt64(UInt32(bitPattern: publishedMetadata.st_dev)),
            result.inode == publishedMetadata.st_ino,
            result.resolvedPath == publishedPath,
            result.volumeUUID == volumeUUID(of: fd),
            result.digest == expectedDigest
        else {
            throw NateError.message("内容已发布，但确认时检测到外部变化；本地正文保留，原文件保存尚未确认。")
        }
        return result
    }

    /// 业务作用：取得发布权后只执行一次原子替换，阶段观察不会把待执行动作保存到同步范围外。
    /// 参数说明:
    /// - temporary: 已完成编码与强同步的同目录临时名称。
    /// - target: 已复验的原目标名称。
    /// - directory: 发布前取得并确认身份的共同父目录描述符。
    /// - flags: 新建目标的排他发布规则。
    /// - observe: 实际阶段观察入口。
    /// 返回：原子替换成功；失败保留实际错误，由调用方处理临时文件和未确认状态。
    static func publishReplacement(
        _ temporary: String,
        to target: String,
        directory: Int32,
        flags: UInt32,
        observe: FileSaveObservation
    ) throws {
        // 完整且已同步的内容在此一次切换为目标，后续只确认持久化而不再更改正文。
        observe(.publishing)
        guard renameatx_np(directory, temporary, directory, target, flags) == 0 else {
            throw posix("无法发布文件替换")
        }
    }

    /// 业务作用：在发布前请求文件系统与驱动器完成同步，不能静默降低保证。
    /// 参数说明:
    /// - fd: 已完成输出的文件描述符。
    /// 返回：文件同步和 F_FULLFSYNC 都成功；不支持时明确失败。
    static func synchronize(_ fd: Int32) throws {
        guard fsync(fd) == 0 else {
            throw posix("文件同步失败")
        }
        guard fcntl(fd, F_FULLFSYNC) == 0 else {
            throw posix("目标不支持或未完成驱动器强同步")
        }
    }

    /// 业务作用：为恢复索引和文件证据生成稳定完整性校验。
    /// 参数说明:
    /// - data: 原始字节。
    /// 返回：SHA-256 十六进制字符串。
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }

    /// 业务作用：将系统失败保留为可理解的实际阶段说明。
    /// 参数说明:
    /// - stage: 失败发生阶段。
    /// 返回：带系统原因的错误。
    static func posix(_ stage: String) -> NateError {
        .message(stage + "：" + String(cString: strerror(errno)))
    }
}
