import AppKit
import NateCore
import NateStorage
import NateUI

private enum RawComparisonInput: Sendable {
    case disk(URL)
    case verified(DirectoryComparisonFile)
    case document(PieceTree, TextEncoding, String)

    /// 业务作用：用户看到的来源名称与实际读取或快照完全一致。
    /// 参数说明: 无。
    /// 返回：两侧独立文件路径或当前正文说明。
    var title: String {
        switch self {
        case .disk(let url): url.path
        case .verified(let file): file.url.path
        case .document(_, _, let title): title
        }
    }

    /// 业务作用：读取稳定原字节，无法可靠解码时不把替代字符或窗口摘要当作原内容。
    /// 参数说明:
    /// - access: 普通路径的受协调读取入口。
    /// - catalog: 明确代码页映射。
    /// - permit: 当前读取仍具有取消前的有效权限。
    /// 返回：稳定磁盘内容或当前正文按原编码输出的完整字节，超出原字节预算时拒绝。
    func bytes(
        access: CoordinatedFileAccess,
        catalog: LegacyCodecCatalog?,
        permit: @escaping @Sendable () -> Bool
    ) throws -> Data {
        let maximum = RawFileComparisonPreview.maximumBytes
        switch self {
        case .disk(let url):
            return try access.readData(url, maximumBytes: maximum, permit: permit).data
        case .verified(let file):
            return try file.readBytes(maximumBytes: maximum, permit: permit)
        case .document(let tree, let encoding, _):
            guard tree.byteCount <= maximum else {
                throw NateError.message("原始字节比较每侧最多 8 MiB。")
            }
            guard permit() else {
                throw CancellationError()
            }
            let bytes = try encoding.encode(tree.text(), catalog: catalog)
            guard bytes.count <= maximum else {
                throw NateError.message("原始字节比较每侧最多 8 MiB。")
            }
            return bytes
        }
    }
}

private struct RawFileComparisonSide: Sendable {
    let text: String
    let ranges: [ByteRange]
}

private struct RawFileComparisonPreview: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    private static let rowBytes = 16
    private static let previewBytes = 256
    let original: RawFileComparisonSide
    let revised: RawFileComparisonSide
    let description: String

    /// 业务作用：确立整个文件的第一个原字节差异，再抽取两边对齐的同一偏移上下文。
    /// 参数说明:
    /// - left: 已确认的完整左侧字节。
    /// - right: 已确认的完整右侧字节。
    /// - permit: 原比较请求仍有计算资格。
    /// 返回：确切相等证据或首个不同偏移，并生成只含清楚标注范围的有界十六进制预览。
    init(left: Data, right: Data, permit: @Sendable () -> Bool) throws {
        let shared = min(left.count, right.count)
        let first = try left.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            try right.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Int? in
                for index in 0..<shared {
                    if index.isMultiple(of: 4096), !permit() {
                        throw CancellationError()
                    }
                    if a[index] != b[index] {
                        return index
                    }
                }
                return left.count == right.count ? nil : shared
            }
        }
        guard permit() else {
            throw CancellationError()
        }
        let end = max(left.count, right.count)
        let start = max(0, ((first ?? 0) / Self.rowBytes - 2) * Self.rowBytes)
        let shown = start..<min(end, start + Self.previewBytes)
        original = Self.side(left, other: right, shown: shown)
        revised = Self.side(right, other: left, shown: shown)
        let difference = first.map { "首处不同偏移 0x" + String($0, radix: 16, uppercase: true) } ?? "全部原字节相同"
        description =
            "\(difference) · 左 \(left.count) B · 右 \(right.count) B · 预览偏移 \(shown.lowerBound)..<\(shown.upperBound)"
    }

    /// 业务作用：每个十六进制单元绑定相同原字节偏移，对面缺少字节时明确标记。
    /// 参数说明:
    /// - bytes: 本侧已确认的完整内容。
    /// - other: 对面的完整已确认内容。
    /// - shown: 两侧采用的同一原字节范围。
    /// 返回：有限十六进制文本和可独立显示的实际字节差异范围。
    private static func side(_ bytes: Data, other: Data, shown: Range<Int>) -> RawFileComparisonSide {
        var text = ""
        var marks: [ByteRange] = []
        var position = 0
        for row in stride(from: shown.lowerBound, to: shown.upperBound, by: rowBytes) {
            let label = String(format: "%08X  ", UInt32(row))
            text += label
            position += label.utf8.count
            for index in row..<min(row + rowBytes, shown.upperBound) {
                let a = index < bytes.count ? bytes[bytes.startIndex + index] : nil
                let b = index < other.count ? other[other.startIndex + index] : nil
                if a != b {
                    marks.append(ByteRange(position, position + 2))
                }
                text += a.map { String(format: "%02X ", UInt32($0)) } ?? "-- "
                position += 3
            }
            text += "\n"
            position += 1
        }
        return RawFileComparisonSide(text: text, ranges: marks)
    }
}

extension ApplicationController {
    /// 业务作用：严格文本解码失败后切换到清楚标注的原字节对照，无效的路径和权限不会被忽略。
    /// 参数说明:
    /// - original: 原左侧文件或工作区正文。
    /// - revised: 原右侧来源。
    /// - origin: 发起比较的原生窗口。
    /// - permit: 两侧来源经读取后仍有呈现资格。
    /// 返回：只读原字节窗口已打开；读错、过期、等待取消或超限时抛错。
    func openRawFileComparison(
        _ original: ComparisonSource,
        _ revised: ComparisonSource,
        in origin: EditorWindow,
        permit: @MainActor () -> Bool
    ) async throws {
        let left = original.rawInput
        let right = revised.rawInput
        let catalog = codecs
        let access = fileAccess
        let preview = try await documentComparison.io.readCancellable { token in
            let readingAllowed: @Sendable () -> Bool = { !token.isCancelled }
            let a = try left.bytes(access: access, catalog: catalog, permit: readingAllowed)
            let b = try right.bytes(access: access, catalog: catalog, permit: readingAllowed)
            return try RawFileComparisonPreview(left: a, right: b, permit: readingAllowed)
        }
        // 数据只具有只读展示权限，晚到内容不能进入另一个来源或写回磁盘。
        guard permit() else {
            throw CancellationError()
        }
        let a = DocumentBuffer(text: preview.original.text)
        let b = DocumentBuffer(text: preview.revised.text)
        a.isReadOnly = true
        b.isReadOnly = true
        let visible = try TextComparison(original: a.text, revised: b.text)
        let leftMarks = try PreparedDocumentMarks(
            snapshot: a.markSnapshot,
            ranges: preview.original.ranges,
            style: .style1,
            append: false
        )
        let rightMarks = try PreparedDocumentMarks(
            snapshot: b.markSnapshot,
            ranges: preview.revised.ranges,
            style: .style2,
            append: false
        )
        let window = try TextComparisonWindow(
            original: a,
            revised: b,
            comparison: visible,
            originalMarks: leftMarks,
            revisedMarks: rightMarks,
            originalTitle: left.title,
            revisedTitle: right.title,
            formatDetail: preview.description,
            font: origin.editor.font,
            showsBytePreview: true
        )
        window.window?.title = "原始字节比较 · 十六进制预览"
        window.window?.appearance = origin.window?.appearance
        window.onClose = { [weak self, weak window] in
            self?.retainedWindows.removeAll { $0 === window }
        }
        retainedWindows.append(window)
        window.showWindow(nil)
    }
}

extension ComparisonSource {
    /// 业务作用：在进入后台前固定原路径或当前已提交正文及其真实编码，避免异步读取 AppKit 控件。
    /// 参数说明: 无。
    /// 返回：可以独立读取的原字节来源。
    @MainActor fileprivate var rawInput: RawComparisonInput {
        switch self {
        case .file(let url): .disk(url)
        case .directoryFile(let file): .verified(file)
        case .document(let document):
            .document(
                document.buffer.text,
                document.encoding,
                (document.url?.path ?? document.name) + " · 当前正文"
            )
        }
    }
}
