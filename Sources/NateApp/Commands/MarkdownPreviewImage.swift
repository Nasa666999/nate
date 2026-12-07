import Foundation
import ImageIO
import NateStorage
import UniformTypeIdentifiers

struct MarkdownPreviewImage {
    static let maximumBytes = 2_097_152
    let source: String
    let width: Int
    let height: Int

    /// 业务作用：只将有界的被动位图交给 WebKit，图片地址和可执行文档格式不能进入阅读页。
    /// 参数说明:
    /// - data: 来自已核对本地文件或用户主动请求的完整原字节。
    /// 返回：经格式、像素和帧数核对后可嵌入的图片，无法识别或超量时为空。
    init?(_ data: Data) {
        guard data.count <= Self.maximumBytes, let image = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(image) as String?, let mime = UTType(type)?.preferredMIMEType,
            ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime)
        else {
            return nil
        }
        let frames = CGImageSourceGetCount(image)
        guard (1...100).contains(frames) else {
            return nil
        }
        var pixels = 0
        var firstSize: (Int, Int)?
        for index in 0..<frames {
            guard
                let properties = CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int,
                (1...8192).contains(width), (1...8192).contains(height)
            else {
                return nil
            }
            pixels += width * height
            guard pixels <= 16_777_216 else {
                return nil
            }
            if firstSize == nil {
                firstSize = (width, height)
            }
        }
        guard let (width, height) = firstSize else {
            return nil
        }
        self.width = width
        self.height = height
        source = "data:\(mime);base64," + data.base64EncodedString()
    }

    /// 业务作用：按源文件目录授权相对图片，限制单份文件和每页嵌入的总体积。
    /// 参数说明:
    /// - target: Markdown 行内解析出的图片地址。
    /// - root: 已打开源文件的父目录，未命名正文为空。
    /// - deadline: 页面后台工作的共同截止。
    /// - budget: 本页剩余的图片嵌入字节。
    /// 返回：目录内的被动图片，未授权、越界、链接、文件变化或超额时留下占位。
    static func local(
        _ target: URL,
        root: URL?,
        deadline: ContinuousClock.Instant,
        budget: inout Int
    ) -> Self? {
        guard budget > 0, let root,
            let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
            parts.scheme == nil, parts.host == nil, parts.query == nil, parts.fragment == nil
        else {
            return nil
        }
        let components = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count <= 64 else {
            return nil
        }
        var file = root
        for component in components {
            guard let name = component.removingPercentEncoding, !name.isEmpty, name != "..",
                !name.contains("/"), !name.contains("\0")
            else {
                return nil
            }
            if name != "." {
                file.appendPathComponent(name)
            }
        }
        // 读取由锚定的父目录完成，已授权范围内的符号链接也不授予读取资格。
        guard file != root, .now < deadline,
            let bytes = try? FileStorage.readData(
                file,
                within: root,
                maximumBytes: maximumBytes,
                permit: {
                    !Task.isCancelled && .now < deadline
                }
            ),
            let image = Self(bytes), image.source.utf8.count <= budget
        else {
            return nil
        }
        budget -= image.source.utf8.count
        return image
    }

    /// 业务作用：约束可由用户逐张授权的远程图片地址，拒绝本机文件、凭据和其它协议。
    /// 参数说明:
    /// - url: 原 Markdown 链接地址。
    /// 返回：可通过独立图片请求打开时为真。
    static func isRemote(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
            && url.user == nil && url.password == nil
    }

    /// 业务作用：只为用户刚选择的地址发起有限时、无持久会话的图片读取。
    /// 参数说明:
    /// - url: 用户在当前阅读区明确选择加载的远程图片地址。
    /// 返回：完整受限位图，响应异常、取消、超量和不支持的格式均失败。
    static func download(_ url: URL) async throws -> Self? {
        guard isRemote(url) else {
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(
            configuration: configuration,
            delegate: MarkdownImageSessionDelegate(),
            delegateQueue: nil
        )
        defer {
            session.invalidateAndCancel()
        }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            http.expectedContentLength <= Int64(maximumBytes)
        else {
            return nil
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else {
                return nil
            }
            data.append(byte)
        }
        return Self(data)
    }
}

private final class MarkdownImageSessionDelegate: NSObject, URLSessionTaskDelegate {
    /// 业务作用：远程图片的单次授权只对应用户当前看到的地址，跳转地址需要单独授权。
    /// 参数说明:
    /// - session: 正在读取已选图片的临时会话。
    /// - task: 本次图片请求。
    /// - response: 原地址返回的重定向响应。
    /// - request: 服务端试图重新指向的地址。
    /// - completionHandler: 将是否允许跳转交回系统的完成回调。
    /// 返回：终止重定向，随后由原请求处理非成功状态。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
