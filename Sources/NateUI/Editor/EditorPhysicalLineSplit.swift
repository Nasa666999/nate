import AppKit
import NateCore
import NateSyntax

extension EditorView {
    /// 业务作用：按当前参考线或正文视口的原生断点准备实际换行，显示开关和旧行尾继续保留。
    /// 参数说明: 无。
    /// 返回：所有目标行的单个可撤销事务；没有有效选区或断点时为空，几何不完整时不准备部分结果。
    public func preparePhysicalLineSplit() throws -> PreparedTransaction? {
        let snapshot = document.snapshot
        // 只能读取同一可编辑正文上的普通选择，输入法投影和虚拟边缘不能授权实际换行。
        guard composition == nil, !document.isReadOnly, !document.isEditingSuspended,
            viewSelectionState == snapshot.selectionState,
            let rows = snapshot.selectionState?.selectedPhysicalRows(in: snapshot.text)
        else {
            return nil
        }
        let width = longLineGuideWidth ?? nativeBodyViewportWidth
        guard width.isFinite, width > 0 else {
            throw NateError.message("拆分行缺少可确认的参考线或正文宽度。")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var edits: [TextEdit] = []
        for row in rows {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("拆分行超过五秒，未插入任何换行。")
            }
            let body = snapshot.text.lineRange(row, includeEnding: false)
            if body.isEmpty {
                continue
            }
            // 显式参考宽度下必须取得整行几何。无完整原生段落时不能用视口裁剪猜测其它断点。
            guard body.count <= EditorNativeLayoutPolicy.maximumParagraphBytes else {
                throw NateError.message("拆分行需要 1 MiB 以内的完整原生段落，未插入任何换行。")
            }
            try requireGeometrySyntax(row: row)
            let tokens = presentationSyntaxTokens(for: row)
            let offsets = try autoreleasepool {
                try physicalLineBreaks(
                    in: snapshot,
                    body: body,
                    width: width,
                    tokens: tokens,
                    deadline: deadline
                )
            }
            guard offsets.count <= 100_000 - edits.count else {
                throw NateError.message("拆分行超过十万个断点，未插入任何换行。")
            }
            edits.append(
                contentsOf: offsets.map {
                    TextEdit(ByteRange($0, $0), snapshot.format.lineEnding.text)
                }
            )
        }
        guard !edits.isEmpty else {
            return nil
        }
        // 批量换行也受文档容量约束，超限时保留全部原物理行和当前选择。
        guard
            edits.count * snapshot.format.lineEnding.text.utf8.count
                <= EditorNativeLayoutPolicy.maximumDocumentBytes - snapshot.text.byteCount
        else {
            throw NateError.message("拆分行超过文档容量，未插入任何换行。")
        }
        return try PreparedTransaction(snapshot: snapshot, edits: edits, name: "拆分行") {
            ContinuousClock.now < deadline
        }
    }

    /// 业务作用：把完整 TextKit 视觉行转换为原段落中合法的完整字形边界。
    /// 参数说明:
    /// - snapshot: 本次动作固定的原正文。
    /// - body: 当前物理行的原字节范围，不含结束符。
    /// - width: 参考列或视口的真实像素宽度。
    /// - tokens: 与同一物理行匹配的语法样式和控制范围。
    /// - deadline: 所有原生测量和事务准备共享截止。
    /// 返回：不含物理行首尾的有序原字节断点；缺少连续视觉覆盖或切开原文时整体失败。
    private func physicalLineBreaks(
        in snapshot: DocumentSnapshot,
        body: ByteRange,
        width: CGFloat,
        tokens: [SyntaxToken],
        deadline: ContinuousClock.Instant
    ) throws -> [Int] {
        let layout = makeNativeParagraphLayout(
            snapshot: snapshot,
            range: body,
            width: width,
            tokens: tokens,
            wrapping: true
        )
        // 任何原生行缺失、截断或过期都可能把像素解释为错误文档边界，必须在写入前完整复验。
        guard ContinuousClock.now < deadline, layout.unavailableReason == nil,
            layout.content.projection == body, let native = snapshot.text.nsRange(body),
            native.length == layout.content.rendered.length, !layout.nativeLines.isEmpty
        else {
            throw NateError.message("无法确认拆分行的完整原生范围，未插入任何换行。")
        }
        let controls = tokens.filter {
            LineControlPresentation.isControlSequence(style: $0.lexicalStyle)
        }.map(\.range).sorted {
            $0.lower < $1.lower
        }
        var controlIndex = 0
        var boundary = 0
        var offsets: [Int] = []
        var graphemes = try GraphemeNavigation(text: snapshot.text)
        for row in layout.nativeLines {
            guard row.lower == boundary, row.upper > boundary else {
                throw NateError.message("拆分行的原生范围不连续，未插入任何换行。")
            }
            if boundary != 0 {
                guard let offset = snapshot.text.byteOffset(utf16: native.location + boundary),
                    body.lower < offset, offset < body.upper, try graphemes.isBoundary(at: offset)
                else {
                    throw NateError.message("原生断点缺少完整字形边界，未插入任何换行。")
                }
                while controlIndex < controls.count, controls[controlIndex].upper <= offset {
                    controlIndex += 1
                }
                // 即使原生占位在控制序列内部给出断点，原始转义仍须整体保留。
                guard controlIndex == controls.count || controls[controlIndex].lower >= offset else {
                    throw NateError.message("原生断点位于控制序列内部，未插入任何换行。")
                }
                offsets.append(offset)
            }
            boundary = row.upper
        }
        guard boundary == native.length else {
            throw NateError.message("拆分行缺少真实段落末端，未插入任何换行。")
        }
        return offsets
    }
}
