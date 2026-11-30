struct LineEndingConversion {
    let text: PieceTree
    let changes: [PositionChange]
    let positions: LineEndingPositionMap

    /// 业务作用：分块转换物理行尾，保留未修改的正文子树及原 Unicode 字节。
    /// 参数说明:
    /// - original: 转换前的完整正文。
    /// - target: 统一的物理行尾。
    /// 返回：完整结果、供撤销使用的单个修改范围及宽度索引；取消时不返回部分正文。
    init(original: PieceTree, target: LineEnding) throws {
        let ending = Array(target.text.utf8)
        var fragments: [PieceTree] = []
        var changedStarts: [Int] = []
        var firstChanged: Int?
        var lastChangedEnd = 0
        var offset = 0
        var carriedCR = false

        try original.forEachChunk { chunk in
            try Task.checkCancellation()
            let start = carriedCR ? offset - 1 : offset
            offset += chunk.byteCount
            if !carriedCR && chunk.tree.lineCount == 1 {
                fragments.append(chunk.tree)
                return
            }

            var bytes = chunk.bytes()
            let includedPreviousCR = carriedCR
            if includedPreviousCR {
                bytes.insert(13, at: 0)
            }
            // 跨子树的 CRLF 只算一个行尾，先保留尚无法确认是否带 LF 的最后一个 CR。
            carriedCR = offset < original.byteCount && bytes.last == 13
            let end = bytes.count - (carriedCR ? 1 : 0)
            var cursor = 0
            var copiedThrough = 0
            var converted: [UInt8] = []
            while cursor < end {
                let first = bytes[cursor]
                if first != 10 && first != 13 {
                    cursor += 1
                    continue
                }
                let width = first == 13 && cursor + 1 < end && bytes[cursor + 1] == 10 ? 2 : 1
                if width != ending.count || first != ending[0] {
                    let position = start + cursor
                    firstChanged = firstChanged ?? position
                    lastChangedEnd = position + width
                    if width != ending.count {
                        changedStarts.append(position)
                    }
                    converted.append(contentsOf: bytes[copiedThrough..<cursor])
                    converted.append(contentsOf: ending)
                    copiedThrough = cursor + width
                }
                cursor += width
            }
            if copiedThrough == 0 && !includedPreviousCR && !carriedCR {
                fragments.append(chunk.tree)
            }
            else {
                converted.append(contentsOf: bytes[copiedThrough..<end])
                fragments.append(PieceTree(String(decoding: converted, as: UTF8.self)))
            }
        }

        try Task.checkCancellation()
        let originalWidth = ending.count == 1 ? 2 : 1
        positions = LineEndingPositionMap(
            originalStarts: changedStarts,
            originalWidth: originalWidth,
            convertedWidth: ending.count
        )
        if let firstChanged {
            let widthDelta = changedStarts.count * (ending.count - originalWidth)
            changes = [
                PositionChange(
                    range: ByteRange(firstChanged, lastChangedEnd),
                    insertedByteCount: lastChangedEnd - firstChanged + widthDelta
                )
            ]
            text = PieceTree.joining(fragments)
        }
        else {
            changes = []
            text = original
        }
    }
}
