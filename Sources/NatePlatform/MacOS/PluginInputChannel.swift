import Darwin
import Foundation

struct PluginInputChannel {
    let writer: Int32
    let reader: Int32

    /// 业务作用：在父子进程间传入正文原字节，正文不进入参数、环境或文件。
    /// 参数说明: 无。
    /// 返回：可非阻塞写入的父端与子端；中途失败关闭全部描述符。
    init() throws {
        var endpoints: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &endpoints) == 0 else {
            throw ProcessExecution.failure("无法创建插件输入通道", errno)
        }
        var ready = false
        defer {
            if !ready {
                Darwin.close(endpoints[0])
                Darwin.close(endpoints[1])
            }
        }
        for index in endpoints.indices {
            let duplicate = fcntl(endpoints[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard duplicate >= 0 else {
                throw ProcessExecution.failure("无法隔离插件输入描述符", errno)
            }
            Darwin.close(endpoints[index])
            endpoints[index] = duplicate
        }
        var enabled: Int32 = 1
        // 子进程提前关闭输入时只拒绝本次结果，不能向编辑器进程发送 SIGPIPE。
        guard
            setsockopt(endpoints[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                == 0, fcntl(endpoints[0], F_SETFL, O_NONBLOCK) == 0
        else {
            throw ProcessExecution.failure("无法配置插件输入通道", errno)
        }
        writer = endpoints[0]
        reader = endpoints[1]
        ready = true
    }

    /// 业务作用：在同时读取输出的轮询中提交一段输入，避免双向流量填满缓冲而相互等待。
    /// 参数说明:
    /// - input: 本次固定的完整正文原字节。
    /// - offset: 已成功交给内核的原字节数。
    /// 返回：实际写入字节数；暂时不可写为零，彻底失去接收方时拒绝本次命令。
    func write(_ input: Data, from offset: Int) throws -> Int {
        let count = input.withUnsafeBytes { bytes in
            Darwin.send(writer, bytes.baseAddress?.advanced(by: offset), min(65_536, bytes.count - offset), 0)
        }
        if count < 0 {
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                return 0
            }
            throw ProcessExecution.failure("插件未接收完整输入", errno)
        }
        return count
    }
}
