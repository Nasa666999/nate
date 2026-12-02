import Foundation

extension DocumentBuffer {
    /// 业务作用：按真实选区掩盖原标量，完整范围继续选中，物理行结束符保留原字节和行锚点。
    /// 参数说明:
    /// - command: 用户或宏明确请求的块字符或圆点掩盖。
    /// 返回：有实际字节变化且提交成功时为真，空选区或无变化时为假，预算或权限失败时不改正文。
    @discardableResult
    public func maskSelection(_ command: TextCommand) throws -> Bool {
        guard command.isSelectionMask else {
            return false
        }
        let ranges = normalizedSelections().map(\.range).filter { !$0.isEmpty }
        // 空光标和虚拟选区没有正文写权限，掩盖不得使用普通转换的默认全文范围。
        guard !ranges.isEmpty else {
            return false
        }
        // 只读文件的选择可用于浏览和复制，不能用于提交替换。
        guard !isReadOnly else {
            throw NateError.readOnly
        }
        // 已失效的矩形不再授权原字节范围。关闭或文件切换也已固定最后可编辑修订。
        guard !isEditingSuspended, let selectionState else {
            throw NateError.message("当前文档无法发布选区掩盖。")
        }
        if case .rectangle(let rectangle) = selectionState.shape, rectangle.needsRevalidation {
            throw NateError.message("矩形边缘已失效，请重新选择后掩盖。")
        }
        let source = snapshot
        let budget = SelectionPreparationBudget(permit: { true })
        let mask = command.maskSymbol(codePage: source.format.codePage)
        let maskWidth = mask.utf8.count
        let outputLimit = 256 * 1024 * 1024
        let documentLimit = 1024 * 1024 * 1024
        var runs: [(range: ByteRange, scalars: Int)] = []
        var outputBytes = 0
        var removedBytes = 0
        for range in ranges {
            try budget.check()
            let selected = try source.text.slicing(range)
            var offset = range.lower
            var start = offset
            var scalars = 0
            try selected.forEachChunk(maximumBytes: 65_536) { chunk in
                try budget.check()
                for byte in chunk.bytes() {
                    // 物理行尾保留原字节，未掩盖的行锚点因此仍对应自己的物理行。
                    if byte == 13 || byte == 10 {
                        if scalars > 0 {
                            runs.append((ByteRange(start, offset), scalars))
                            removedBytes += offset - start
                            scalars = 0
                        }
                        start = offset + 1
                    }
                    // 每个 UTF-8 标量的首字节只产生一个掩盖符。
                    else if byte & 0xC0 != 0x80 {
                        guard maskWidth <= outputLimit - outputBytes else {
                            throw NateError.message("选区掩盖输出超过 256 MiB，未提交任何修改。")
                        }
                        outputBytes += maskWidth
                        scalars += 1
                    }
                    offset += 1
                }
                // 跨多行的选区必须共用已有逐项编辑上限，不分配部分替换。
                guard runs.count <= 100_000 else {
                    throw NateError.message("选区掩盖超过十万个独立正文片段，未提交任何修改。")
                }
            }
            if scalars > 0 {
                runs.append((ByteRange(start, offset), scalars))
                removedBytes += offset - start
            }
        }
        guard !runs.isEmpty else {
            return false
        }
        guard runs.count <= 100_000, source.text.byteCount - removedBytes <= documentLimit - outputBytes
        else {
            throw NateError.message("选区掩盖超过正文或编辑目标容量，未提交任何修改。")
        }
        var edits: [TextEdit] = []
        for run in runs {
            try budget.check()
            edits.append(TextEdit(run.range, String(repeating: mask, count: run.scalars)))
        }
        let name = command == .maskBlocks ? "掩盖为块字符" : "掩盖为圆点"
        let deadline = budget.deadline
        let transaction = try PreparedTransaction(
            snapshot: source,
            edits: edits,
            name: name,
            retainingSelectedBoundaries: true
        ) {
            ContinuousClock.now < deadline
        }
        // 相同字节不建立撤销项，真实变更经提交入口复验选择、权限及正文后一次发布。
        guard !transaction.edits.isEmpty else {
            return false
        }
        return try commit(transaction)
    }
}
