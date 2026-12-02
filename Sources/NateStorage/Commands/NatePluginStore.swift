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
}

public struct NatePluginStore: Sendable {
    private static let marker = Data("NATEINST1".utf8)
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
    /// 返回：可识别的安装列表和逐项警告，目录级错误或取消整体拒绝。
    public func inventory(permit: @escaping @Sendable () -> Bool) throws -> NatePluginInventory {
        guard try openRoot(create: false, permit: permit) else {
            return NatePluginInventory(plugins: [], warnings: [])
        }
        let contents = try DirectoryContents.read(
            root: directory,
            directory: directory,
            limit: 512,
            permit: permit
        )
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
        return NatePluginInventory(plugins: plugins, warnings: warnings)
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

    /// 业务作用：以同一文件原子发布新安装或更新，完整替换前始终保有上一份安装。
    /// 参数说明:
    /// - selected: 用户确认且已校验签名的原包。
    /// - replacing: 用户确认覆盖的原安装，首次安装为空。
    /// - permit: 原操作在落盘前仍有效的权限。
    /// 返回：同步后的新安装证据；原记录已变、同包重复或写入未获确认时失败。
    public func install(
        _ selected: NatePluginImport,
        replacing: NateInstalledPlugin?,
        permit: @escaping @Sendable () -> Bool
    ) throws -> NateInstalledPlugin {
        let id = selected.package.manifest.id
        _ = try openRoot(create: true, permit: permit)
        let current = try readSlot(id, permit: permit)
        // 对已经更新、重新安装或被外部替换的文件，旧确认不能覆盖新的安装。
        guard current?.plugin == replacing, current?.plugin?.digest != selected.digest else {
            throw NateError.message("插件安装已改变或已安装同一原包，请刷新后重试。")
        }
        var archive = Self.marker
        archive.append(contentsOf: selected.digest.utf8)
        archive.append(selected.bytes)
        let baseline = try publish(archive, id: id, expected: current?.baseline, permit: permit)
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
        guard try installed(id, permit: permit) == plugin else {
            throw NateError.message("插件安装已改变，请刷新后再卸载。")
        }
        // 保留只有格式标记的卸载状态可复用原子写盘流程，任何中间失败都不会开启另一份程序。
        _ = try publish(Self.marker, id: id, expected: plugin.baseline, permit: permit)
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
            return false
        }
        guard descriptor >= 0 else {
            throw NateError.message("插件目录不是可信的本机目录。")
        }
        defer {
            Darwin.close(descriptor)
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0
        else {
            throw NateError.message("插件目录必须只供当前账户访问。")
        }
        return true
    }
}
