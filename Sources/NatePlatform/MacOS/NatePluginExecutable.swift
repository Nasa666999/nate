import Darwin
import Foundation
import Security

public enum NatePluginExecutable {
    /// 业务作用：安装或更新确认只接受当前架构可用且系统签名有效的完整程序。
    /// 参数说明:
    /// - bytes: 已解析插件包中的确切程序内容。
    /// 返回：验证成功继续；格式、架构、签名或暂存失败立即拒绝。
    public static func validate(_ bytes: Data) throws {
        try withVerifiedProgram(bytes) { _ in
            ()
        }
    }

    /// 业务作用：每次运行重新验证签名，只执行确切安装内容的私有副本。
    /// 参数说明:
    /// - bytes: 复验安装记录后取得的完整程序内容。
    /// - command: 清单授权的单个命令标识。
    /// - input: 本次授权范围的原始 UTF-8，无正文时为空。
    /// - isCancelled: 所属请求仍可运行的取消条件。
    /// 返回：进程组收束后的完整输出；程序或传输验证失败不会返回部分结果。
    public static func run(
        _ bytes: Data,
        command: String,
        input: Data,
        isCancelled: @Sendable () -> Bool
    ) throws -> ProcessOutput {
        guard !isCancelled() else {
            throw CancellationError()
        }
        return try withVerifiedProgram(bytes) { program in
            try ProcessExecution.runPlugin(
                executable: program,
                command: command,
                input: input,
                isCancelled: isCancelled
            )
        }
    }

    /// 业务作用：系统签名校验与启动使用同一个随机私有文件，不从用户选取的原路径再次打开程序。
    /// 参数说明:
    /// - bytes: 经确认的程序字节。
    /// - body: 只在独占暂存目录有效期间使用已验证程序的同步动作。
    /// 返回：动作结果；所有普通退出路径清理本次独立目录。
    private static func withVerifiedProgram<T>(_ bytes: Data, _ body: (URL) throws -> T) throws -> T {
        guard supportingArchitecture(bytes) else {
            throw ExternalProcessFailure(reason: "插件必须提供当前架构的 64 位 macOS Mach-O 可执行程序。")
        }
        let pattern = FileManager.default.temporaryDirectory.appendingPathComponent("nate-plugin.XXXXXXXX")
            .path
        var template = Array(pattern.utf8CString)
        let directory = try template.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, let path = Darwin.mkdtemp(base) else {
                throw ProcessExecution.failure("无法创建插件暂存目录", errno)
            }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let program = directory.appendingPathComponent("plugin", isDirectory: false)
        try bytes.write(to: program, options: .withoutOverwriting)
        guard Darwin.chmod(program.path, S_IRUSR | S_IXUSR) == 0 else {
            throw ProcessExecution.failure("无法保护插件程序权限", errno)
        }
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(program as CFURL, SecCSFlags(), &code)
        guard created == errSecSuccess, let code else {
            throw ExternalProcessFailure(reason: "无法识别插件的本机代码签名（\(created)）。")
        }
        // 结构合法不代表签名完整；字段审批与每次执行都要求系统校验所有架构的原字节。
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        let verified = SecStaticCodeCheckValidity(code, flags, nil)
        guard verified == errSecSuccess else {
            throw ExternalProcessFailure(reason: "插件代码签名校验失败（\(verified)）。")
        }
        return try body(program)
    }

    /// 业务作用：区分原生程序、动态库和解释脚本，并核对通用二进制中的当前架构范围。
    /// 参数说明:
    /// - bytes: 不可信包中的完整程序字节。
    /// 返回：包含有效当前架构 64 位 MH_EXECUTE 头时为真，系统签名仍由 Security 单独验证。
    private static func supportingArchitecture(_ bytes: Data) -> Bool {
        #if arch(arm64)
            let architecture = UInt32(CPU_TYPE_ARM64)
        #elseif arch(x86_64)
            let architecture = UInt32(CPU_TYPE_X86_64)
        #else
            let architecture: UInt32 = 0
        #endif
        guard bytes.count >= 32, bytes.count <= 16 * 1024 * 1024 else {
            return false
        }
        return bytes.withUnsafeBytes { content in
            let magic = content.loadUnaligned(as: UInt32.self).bigEndian
            if magic != UInt32(FAT_MAGIC) && magic != UInt32(FAT_MAGIC_64) {
                return matchesProgram(content, offset: 0, architecture: architecture)
            }
            let wide = magic == UInt32(FAT_MAGIC_64)
            let width = wide ? 32 : 20
            let count = Int(content.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian)
            guard (1...16).contains(count), 8 + count * width <= content.count else {
                return false
            }
            let headerEnd = UInt64(8 + count * width)
            let total = UInt64(content.count)
            for index in 0..<count {
                let entry = 8 + index * width
                guard content.loadUnaligned(fromByteOffset: entry, as: UInt32.self).bigEndian == architecture
                else {
                    continue
                }
                let offset: UInt64
                let length: UInt64
                if wide {
                    offset = content.loadUnaligned(fromByteOffset: entry + 8, as: UInt64.self).bigEndian
                    length = content.loadUnaligned(fromByteOffset: entry + 16, as: UInt64.self).bigEndian
                }
                else {
                    offset = UInt64(
                        content.loadUnaligned(fromByteOffset: entry + 8, as: UInt32.self).bigEndian
                    )
                    length = UInt64(
                        content.loadUnaligned(fromByteOffset: entry + 12, as: UInt32.self).bigEndian
                    )
                }
                if offset >= headerEnd, offset <= total, length >= 32, length <= total - offset,
                    matchesProgram(content, offset: Int(offset), architecture: architecture)
                {
                    return true
                }
            }
            return false
        }
    }

    /// 业务作用：用薄片原生头核对通用目录中声明的实际程序类型。
    /// 参数说明:
    /// - content: 只读程序完整内存。
    /// - offset: 已验证包含完整 32 字节头的偏移。
    /// - architecture: 当前宿主能直接运行的架构。
    /// 返回：起始魔数、CPU 类型和 MH_EXECUTE 完全一致时为真。
    private static func matchesProgram(_ content: UnsafeRawBufferPointer, offset: Int, architecture: UInt32)
        -> Bool
    {
        content.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian == UInt32(MH_MAGIC_64)
            && content.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).littleEndian == architecture
            && content.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self).littleEndian
                == UInt32(MH_EXECUTE)
    }
}
