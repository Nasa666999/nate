import Darwin
import Foundation
import NateCore

public struct NatePluginImport: Sendable {
    public let package: NatePluginPackage
    public let digest: String
    public let source: URL
    fileprivate let bytes: Data
}

public struct NateInstalledPlugin: Sendable, Equatable {
    public let manifest: NatePluginManifest
    public let digest: String
    fileprivate let baseline: DiskBaseline
}

public struct NatePluginInventory: Sendable {
    public let plugins: [NateInstalledPlugin]
    public let warnings: [String]
    public let reclaimedHistory: Int
}

public struct NatePluginInventoryTimeout: LocalizedError, Sendable {
    public let seconds: Int
    public let reclaimedHistory: Int

    /// 业务作用：固定插件库存达到本轮读取时限时，反馈本轮确实完成的维护及可继续的入口。
    /// 参数说明: 无。
    /// 返回：包含实际回收数量和刷新动作的错误提示，普通超时不宣称已经回收。
    public var errorDescription: String? {
        let retry = "请在插件管理器点击“刷新”继续读取。"
        if reclaimedHistory > 0 {
            return "本次读取超过 \(seconds) 秒，已清理 \(reclaimedHistory) 条旧卸载记录。" + retry
        }
        return "插件库存读取超过 \(seconds) 秒。" + retry
    }
}

public struct NatePluginInstallation: Sendable, Equatable {
    public let installed: NateInstalledPlugin?
    fileprivate let directory: URL
    fileprivate let id: String
    fileprivate let baseline: DiskBaseline?
    fileprivate let absence: DirectoryStamp?
}

public struct NatePluginStore: Sendable {
    private static let maximumInstalled = 512
    private static let marker = NatePluginHistory.marker
    private static let archivePrefixBytes = marker.count + 64
    private let storage: RecoveryStore
    private let directory: URL

    /// 业务作用：使用应用支持目录中的固定私有位置，任何包名称或显示标题均无权决定路径。
    /// 参数说明:
    /// - applicationSupport: 应用已经建立的可信用户支持目录。
    /// 返回：仅指向本账户插件目录的新存储，初始化不写盘。
    public init(applicationSupport: URL) {
        directory = applicationSupport.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("Plugins", isDirectory: true)
        storage = RecoveryStore(directory: directory)
    }

    /// 业务作用：一次读取完整原包，确认界面与最终安装共用原字节，避免重新访问已变化的导入路径。
    /// 参数说明:
    /// - source: 用户明确选取的单一插件包。
    /// - permit: 当前导入读取资格。
    /// 返回：解包信息、SHA-256 摘要和原字节的固定组合，格式或读取失败整体拒绝。
    public static func inspect(_ source: URL, permit: @escaping @Sendable () -> Bool) throws
        -> NatePluginImport
    {
        let snapshot = try FileStorage.readData(
            source,
            maximumBytes: NatePluginPackage.maximumBytes,
            permit: permit
        )
        return NatePluginImport(
            package: try NatePluginPackage(bytes: snapshot.data),
            digest: snapshot.baseline.digest,
            source: source,
            bytes: snapshot.data
        )
    }

    /// 业务作用：以受保护的固定路径读取真实已安装命令，损坏的记录逐项停用。
    /// 参数说明:
    /// - permit: 本次库存刷新资格。
    /// 返回：完整安装列表、逐项警告与实际历史回收数量。超时报告已回收数量，不返回部分安装列表。
    public func inventory(permit: @escaping @Sendable () -> Bool) throws -> NatePluginInventory {
        let lease = try inventoryLease(permit: permit)
        defer {
            lease.release()
        }
        return try readInventory(compactingHistory: true, permit: permit)
    }

    /// 业务作用：在同一个库存资格内列出活动安装，旧卸载记录和目录杂项不占用管理额度。
    /// 参数说明:
    /// - compactingHistory: 刷新库存时允许回收已验证的历史标记，安装的容量检查保持原审批证据。
    /// - permit: 查询、安装或刷新本轮仍有效的资格。
    /// 返回：完整安装结果及已回收的历史数量。超时携带当轮进展，目录变化或取消拒绝发布。
    private func readInventory(
        compactingHistory: Bool = false,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NatePluginInventory {
        guard try openRoot(create: false, permit: permit) else {
            return NatePluginInventory(plugins: [], warnings: [], reclaimedHistory: 0)
        }
        let original =
            compactingHistory
            ? try DirectoryContents.observe(root: directory, directory: directory, permit: permit) : nil
        var history: [NatePluginHistoryEntry] = []
        let result = Result {
            try scanInventory(permit: permit) { entry in
                if original != nil, history.count < NatePluginHistory.maximumCompactionEntries {
                    history.append(entry)
                }
            }
        }
        // 完整性复验先于回收，避免清理自身使扫描失效。未读完时只回收已核对的历史，不发布部分清单。
        let reclaimedHistory: Int
        if let original, !history.isEmpty {
            reclaimedHistory = compactHistory(history, original: original, permit: permit)
        }
        else {
            reclaimedHistory = 0
        }
        guard permit() else {
            throw CancellationError()
        }
        do {
            let (plugins, warnings) = try result.get()
            return NatePluginInventory(
                plugins: plugins,
                warnings: warnings,
                reclaimedHistory: reclaimedHistory
            )
        }
        catch let timeout as DirectoryContents.EnumerationTimeout {
            throw NatePluginInventoryTimeout(seconds: timeout.seconds, reclaimedHistory: reclaimedHistory)
        }
    }

    /// 业务作用：在清理前完整验证活动安装，区分可回收的旧标记和须反馈的损坏登记。
    /// 参数说明:
    /// - permit: 本轮读取仍有效的资格。
    /// - rememberHistory: 记录已完整核对的历史标记，由调用方决定是否收集。
    /// 返回：稳定目录中的活动安装与逐项告警，扫描或复验失败时整体拒绝。
    private func scanInventory(
        permit: @escaping @Sendable () -> Bool,
        rememberHistory: (NatePluginHistoryEntry) -> Void
    ) throws -> ([NateInstalledPlugin], [String]) {
        let contents = try DirectoryContents.readFiltered(
            root: directory,
            directory: directory,
            limit: 20_000,
            maximumSeconds: 15,
            permit: permit
        ) { descriptor, name, metadata in
            let suffix = ".installed"
            guard metadata.st_mode & S_IFMT == S_IFREG, name.hasSuffix(suffix) else {
                return false
            }
            guard metadata.st_size == Self.marker.count,
                NatePluginPackage.isManifestIdentifier(String(name.dropLast(suffix.count))),
                NatePluginHistory.isMarker(name, in: descriptor, observed: metadata)
            else {
                // 同长度的损坏登记仍交给常规校验，用户能看到具体告警。
                return true
            }
            rememberHistory(NatePluginHistoryEntry(name: name, metadata: metadata))
            return false
        }
        var plugins: [NateInstalledPlugin] = []
        var warnings: [String] = []
        for entry in contents.entries where entry.url.pathExtension == "installed" {
            let id = entry.url.deletingPathExtension().lastPathComponent
            do {
                if let slot = try readSlot(id, permit: permit), let plugin = slot.plugin {
                    plugins.append(plugin)
                }
            }
            catch is CancellationError {
                throw CancellationError()
            }
            catch {
                warnings.append("\(entry.url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        guard
            contents.stamp
                == (try DirectoryContents.observe(root: directory, directory: directory, permit: permit))
        else {
            throw NateError.message("插件目录在读取期间改变，请刷新。")
        }
        return (plugins, warnings)
    }

    /// 业务作用：获取确认时实际安装的原记录，避免同标识更新借用过期界面授权。
    /// 参数说明:
    /// - id: 插件全局标识。
    /// - permit: 读取原发布证据的继续权限。
    /// 返回：当前安装或空值；未知记录、链接、改向和读失败必须明确报告。
    public func installed(_ id: String, permit: @escaping @Sendable () -> Bool) throws -> NateInstalledPlugin?
    {
        guard try openRoot(create: false, permit: permit) else {
            return nil
        }
        return try readSlot(id, permit: permit)?.plugin
    }

    /// 业务作用：固定用户确认看到的目标，即使尚未安装也要记录卸载标记或目录状态。
    /// 参数说明:
    /// - id: 待确认的插件全局标识。
    /// - permit: 当前核对安装目标的权限。
    /// 返回：当前安装及原状态凭据，卸载或清理后的空位置不会继承此前的确认。
    public func installation(
        _ id: String,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NatePluginInstallation {
        let lease = try inventoryLease(permit: permit)
        defer {
            lease.release()
        }
        return try readInstallation(id, permit: permit)
    }

    /// 业务作用：在安装资格内核对当前目标文件或确认缺失时的目录身份。
    /// 参数说明:
    /// - id: 待读取的插件全局标识。
    /// - permit: 本次读取仍有效的权限。
    /// 返回：完整目标凭据，目录在检查期间发生变化时拒绝。
    private func readInstallation(
        _ id: String,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NatePluginInstallation {
        guard NatePluginPackage.isManifestIdentifier(id) else {
            throw NateError.message("插件全局标识无效。")
        }
        let parent = directory.deletingLastPathComponent()
        let parentStamp = try DirectoryContents.observe(root: parent, directory: parent, permit: permit)
        let exists = try openRoot(create: false, permit: permit)
        let scope = exists ? directory : parent
        let before =
            exists
            ? try DirectoryContents.observe(root: scope, directory: scope, permit: permit) : parentStamp
        let slot = exists ? try readSlot(id, permit: permit) : nil
        guard before == (try DirectoryContents.observe(root: scope, directory: scope, permit: permit)) else {
            throw NateError.message("插件目录在读取期间改变，请刷新。")
        }
        return NatePluginInstallation(
            installed: slot?.plugin,
            directory: directory,
            id: id,
            baseline: slot?.baseline,
            absence: slot == nil ? before : nil
        )
    }

    /// 业务作用：立即安装的调用者先固定当前目标，既有已安装凭据仍需相符。
    /// 参数说明:
    /// - selected: 用户确认且已校验签名的原包。
    /// - replacing: 当前操作要求覆盖的原安装，首次安装为空。
    /// - permit: 原操作在落盘前仍有效的权限。
    /// 返回：同步后的安装记录；原目标变化或容量不足时拒绝。
    public func install(
        _ selected: NatePluginImport,
        replacing: NateInstalledPlugin?,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NateInstalledPlugin {
        let target = try installation(selected.package.manifest.id, permit: permit)
        guard target.installed == replacing else {
            throw NateError.message("插件安装已改变，请刷新后重试。")
        }
        return try install(selected, approved: target, permit: permit)
    }

    /// 业务作用：保留审批时的原目标，以同一次库存资格核对容量并原子发布。
    /// 参数说明:
    /// - selected: 用户确认且已校验签名的原包。
    /// - approved: 用户确认时固定的安装目标凭据。
    /// - permit: 原操作在落盘前仍有效的权限。
    /// 返回：同步后的新安装证据；原记录已变、同包重复或写入未获确认时失败。
    public func install(
        _ selected: NatePluginImport,
        approved: NatePluginInstallation,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NateInstalledPlugin {
        let id = selected.package.manifest.id
        let lease = try inventoryLease(permit: permit)
        defer {
            lease.release()
        }
        // 先取得库存资格再复验，其他安装和卸载不能在确认容量后抢先消费同一名额。
        guard try readInstallation(id, permit: permit) == approved,
            approved.installed?.digest != selected.digest
        else {
            throw NateError.message("插件安装已改变或已安装同一原包，请刷新后重试。")
        }
        if approved.installed == nil, try readInventory(permit: permit).plugins.count >= Self.maximumInstalled
        {
            throw NateError.message("最多可安装 \(Self.maximumInstalled) 个活动插件，请先卸载不再使用的插件。")
        }
        // 统计期间外部清理可能回收卸载记录，空位置也不能让旧审批重新生效。
        guard try readInstallation(id, permit: permit) == approved else {
            throw NateError.message("插件安装已改变，请刷新后重试。")
        }
        _ = try openRoot(create: true, permit: permit)
        var archive = Self.marker
        archive.append(contentsOf: selected.digest.utf8)
        archive.append(selected.bytes)
        let baseline = try publish(archive, id: id, expected: approved.baseline, permit: permit)
        return NateInstalledPlugin(
            manifest: selected.package.manifest,
            digest: selected.digest,
            baseline: baseline
        )
    }

    /// 业务作用：卸载以无程序的状态原子替换原记录，失败时不会先删除被确认的安装。
    /// 参数说明:
    /// - plugin: 用户明确选中并确认卸载的原安装证据。
    /// - permit: 用户本次卸载在发布前仍有效的权限。
    /// 返回：同步完成后该位置不再有可执行内容，原证据改变时拒绝。
    public func uninstall(_ plugin: NateInstalledPlugin, permit: @escaping @Sendable () -> Bool) throws {
        let id = plugin.manifest.id
        let lease = try inventoryLease(permit: permit)
        defer {
            lease.release()
        }
        guard try installed(id, permit: permit) == plugin else {
            throw NateError.message("插件安装已改变，请刷新后再卸载。")
        }
        // 先原子发布并同步卸载标记，再尝试移除；崩溃留下的标记没有运行权，后续刷新可继续回收。
        let marker = try publish(Self.marker, id: id, expected: plugin.baseline, permit: permit)
        guard let descriptor = try? openRootDescriptor(create: false, permit: permit) else {
            return
        }
        defer {
            Darwin.close(descriptor)
        }
        let name = id + ".installed"
        var metadata = stat()
        guard fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
            marker.device == UInt64(bitPattern: Int64(metadata.st_dev)), marker.inode == metadata.st_ino,
            NatePluginHistory.isMarker(name, in: descriptor, observed: metadata)
        else {
            return
        }
        _ = NatePluginHistory.compact(
            [NatePluginHistoryEntry(name: name, metadata: metadata)],
            in: descriptor,
            permit: permit
        )
    }

    /// 业务作用：在同一库存资格内回收已经读完的旧标记，目录改向时撤销清理资格。
    /// 参数说明:
    /// - entries: 本轮已核对的卸载标记与文件状态。
    /// - original: 本轮读取前的原目录身份。
    /// - permit: 本轮操作仍有清理资格的条件。
    /// 返回：回收了多少原标记。目录改向或失去资格时不继续回收，活动登记仍按其独立基线管理。
    private func compactHistory(
        _ entries: [NatePluginHistoryEntry],
        original: DirectoryStamp,
        permit: @Sendable () -> Bool
    ) -> Int {
        guard let descriptor = try? openRootDescriptor(create: false, permit: permit) else {
            return 0
        }
        defer {
            Darwin.close(descriptor)
        }
        guard let current = try? DirectoryContents.stamp(descriptor),
            current.identifiesSameDirectory(as: original)
        else {
            return 0
        }
        return NatePluginHistory.compact(entries, in: descriptor, permit: permit)
    }

    /// 业务作用：同一应用实例内串行化插件库存和写盘，刷新只读取前一笔或后一笔的完整状态。
    /// 参数说明:
    /// - permit: 等待资格期间的取消条件。
    /// 返回：具有三十秒等待预算的独占目录资格；取消或超时时失败。
    private func inventoryLease(permit: @Sendable () -> Bool) throws -> RecoveryStorageLease {
        try RecoveryStorageLease(
            directory: directory,
            deadline: .now.advanced(by: .seconds(30)),
            permit: permit
        )
    }

    /// 业务作用：运行权限仅来自原批准的当前磁盘记录，外部改写、更新和卸载不继承旧选择。
    /// 参数说明:
    /// - plugin: 用户选中命令所属的安装证据。
    /// - permit: 本次读取仍有效的资格。
    /// 返回：原包的完整程序字节，证据改变或缺失则拒绝启动。
    public func executable(for plugin: NateInstalledPlugin, permit: @escaping @Sendable () -> Bool) throws
        -> Data
    {
        guard try openRoot(create: false, permit: permit),
            let slot = try readSlot(plugin.manifest.id, permit: permit), slot.plugin == plugin,
            let executable = slot.executable
        else {
            throw NateError.message("插件安装已改变，已撤回原命令的运行权限。")
        }
        return executable
    }

    /// 业务作用：读取一个固定标识的完整登记，摘要、标识和数据全部通过才可解释为活动安装。
    /// 参数说明:
    /// - id: 当前受约束的全局标识。
    /// - permit: 当前读取资格。
    /// 返回：活动记录及程序，或只有基线的已卸载记录；文件真正缺失返回空。
    private func readSlot(
        _ id: String,
        permit: @escaping @Sendable () -> Bool
    ) throws -> (baseline: DiskBaseline, plugin: NateInstalledPlugin?, executable: Data?)? {
        guard NatePluginPackage.isManifestIdentifier(id) else {
            throw NateError.message("插件全局标识无效。")
        }
        let url = directory.appendingPathComponent(id + ".installed")
        guard try storage.recoveryFileExists(url) else {
            return nil
        }
        let raw = try storage.readRecoveryFile(
            url,
            maximumBytes: Self.archivePrefixBytes + NatePluginPackage.maximumBytes,
            permit: permit
        )
        if raw.data == Self.marker {
            return (raw.baseline, nil, nil)
        }
        guard raw.data.count > Self.archivePrefixBytes, raw.data.starts(with: Self.marker) else {
            throw NateError.message("插件登记内容损坏或格式未知，未授予运行权限。")
        }
        let bytes = Data(raw.data.dropFirst(Self.archivePrefixBytes))
        let digest = FileStorage.digest(bytes)
        guard raw.data.dropFirst(Self.marker.count).prefix(64).elementsEqual(digest.utf8) else {
            throw NateError.message("插件登记摘要与程序内容不一致，未授予运行权限。")
        }
        let package = try NatePluginPackage(bytes: bytes)
        guard package.manifest.id == id else {
            throw NateError.message("插件登记位置与实际标识不一致，未授予运行权限。")
        }
        return (
            raw.baseline,
            NateInstalledPlugin(manifest: package.manifest, digest: digest, baseline: raw.baseline),
            package.executable
        )
    }

    /// 业务作用：所有仓库副作用都沿已验证的目录和当前内容证据原子发布。
    /// 参数说明:
    /// - bytes: 本次完整登记或卸载标记。
    /// - id: 已验证的固定全局标识。
    /// - expected: 原登记基线，空时要求该路径没有登记。
    /// - permit: 发布前仍有效的权限。
    /// 返回：校验并同步成功的新文件证据；取消与外部竞争拒绝覆盖。
    private func publish(
        _ bytes: Data,
        id: String,
        expected: DiskBaseline?,
        permit: @escaping @Sendable () -> Bool
    ) throws -> DiskBaseline {
        try FileStorage.save(
            bytes,
            to: directory.appendingPathComponent(id + ".installed"),
            expected: expected,
            resolvingDirectoryLinks: false,
            permit: permit
        )
    }

    /// 业务作用：存储仅使用当前账户私有的真实目录，末级链接和共享目录没有安装权。
    /// 参数说明:
    /// - create: 用户批准安装时才可建立缺席的目录。
    /// - permit: 本次目录操作继续权限。
    /// 返回：具有可信目录时为真，真实不存在时为假，其它情况失败。
    private func openRoot(create: Bool, permit: @Sendable () -> Bool) throws -> Bool {
        guard let descriptor = try openRootDescriptor(create: create, permit: permit) else {
            return false
        }
        Darwin.close(descriptor)
        return true
    }

    /// 业务作用：在真实父目录内打开当前账户的插件目录，为回收操作保留已验证的目录描述符。
    /// 参数说明:
    /// - create: 用户批准的安装可建立尚不存在的目录。
    /// - permit: 本次访问的继续资格。
    /// 返回：调用者负责关闭的可信目录描述符；仅在确实缺失时返回空。
    private func openRootDescriptor(create: Bool, permit: @Sendable () -> Bool) throws -> Int32? {
        let parent = try DirectoryContents.openDirectory(
            root: URL(fileURLWithPath: "/", isDirectory: true),
            directory: directory.deletingLastPathComponent(),
            permit: permit
        )
        defer {
            Darwin.close(parent)
        }
        guard permit() else {
            throw CancellationError()
        }
        let name = directory.lastPathComponent
        // 只有确定的父目录描述符才能建立私有位置，外部链接不会得到目录写入权。
        if create, mkdirat(parent, name, S_IRWXU) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, !create, errno == ENOENT {
            return nil
        }
        guard descriptor >= 0 else {
            throw NateError.message("插件目录不是可信的本机目录。")
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0
        else {
            Darwin.close(descriptor)
            throw NateError.message("插件目录必须只供当前账户访问。")
        }
        return descriptor
    }
}
