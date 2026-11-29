import AppKit

struct LineVisualCaret {
    let offset: Int
    let atLeadingEdge: Bool
}

extension LineLayout {
    /// 业务作用：按实际原生视觉行导航，普通段落、空行和有界软换行共享同一入口。
    /// 参数说明: 无。
    /// 返回：完整逻辑行在当前视图中的视觉行数。
    var visualRowCount: Int {
        if let window = wideLine as? any VisualLineProjection {
            return window.rowCount
        }
        return max(1, nativeLines.count)
    }

    /// 业务作用：可见页边命中使用当前段落真实纵向断点，长行采用同一有界原生窗口。
    /// 参数说明:
    /// - y: 相对当前完整逻辑行的实际纵坐标。
    /// 返回：包含该点或夹到段落边界的真实视觉行，缺少几何时为空。
    func visualRow(at y: CGFloat) -> Int? {
        guard y.isFinite, unavailableReason == nil else {
            return nil
        }
        if let window = wideLine as? any VisualLineProjection {
            return window.row(at: y)
        }
        if wideLine != nil || characterCount == 0 {
            return 0
        }
        guard orderedHeights, !nativeLines.isEmpty else {
            return nil
        }
        var lower = 0
        var upper = nativeLines.count - 1
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if nativeLines[middle].bounds.maxY <= y {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        return lower
    }

    /// 业务作用：由原逻辑行的插入位置及当前亲和性确定所属真实视觉行。
    /// 参数说明:
    /// - local: 相对完整逻辑行的 UTF-16 位置。
    /// - downstream: 同一断点是否处于下一视觉行。
    /// 返回：有效的视觉行号；当前几何无效时为空。
    func visualRow(containing local: Int, downstream: Bool) -> Int? {
        guard unavailableReason == nil, (0...characterCount).contains(local) else {
            return nil
        }
        if let window = wideLine as? any VisualLineProjection {
            return window.visualRow(containing: local, downstream: downstream)
        }
        if wideLine != nil {
            return 0
        }
        if local == characterCount {
            return visualRowCount - 1
        }
        return nativeVisualRow(containing: local, downstream: downstream)
    }

    /// 业务作用：按原生软换行边界取得当前视觉行的源端点，保持混排的逻辑方向。
    /// 参数说明:
    /// - row: 完整逻辑行中的视觉行号。
    /// - atStart: 需要正文顺序的行首时为真，行尾为假。
    /// 返回：完整行 UTF-16 插入端点，缺少真实布局时为空。
    func visualBoundary(in row: Int, atStart: Bool) -> Int? {
        guard unavailableReason == nil, (0..<visualRowCount).contains(row) else {
            return nil
        }
        if let window = wideLine as? any VisualLineProjection {
            let result = window.visualBoundary(in: row, atStart: atStart)
            synchronizeWideProjection()
            return result
        }
        if wideLine != nil || characterCount == 0 {
            return atStart ? 0 : characterCount
        }
        guard nativeLines.indices.contains(row) else {
            return nil
        }
        return atStart ? nativeLines[row].lower : nativeLines[row].upper
    }

    /// 业务作用：以实际视觉行和目标横坐标选择原生插入端点，超过短行宽度时保留该行自己的末端。
    /// 参数说明:
    /// - row: 当前完整逻辑行的视觉行号。
    /// - x: 当前来源视图实际像素横坐标。
    /// 返回：真实 UTF-16 端点及其所在行的前沿身份；没有布局证据时为空。
    func visualCaret(in row: Int, x: CGFloat) -> LineVisualCaret? {
        guard (0..<visualRowCount).contains(row), x.isFinite, unavailableReason == nil else {
            return nil
        }
        if let window = wideLine as? any VisualLineProjection {
            let result = window.visualCaret(in: row, x: x)
            synchronizeWideProjection()
            return result
        }
        if characterCount == 0 {
            return LineVisualCaret(offset: 0, atLeadingEdge: true)
        }
        if wideLine != nil, row == 0 {
            let offset = character(at: NSPoint(x: x, y: height / 2))
            guard unavailableReason == nil else {
                return nil
            }
            return LineVisualCaret(offset: offset, atLeadingEdge: offset == 0)
        }
        guard nativeLines.indices.contains(row) else {
            return nil
        }
        let native = nativeLines[row]
        let measured = native.character(at: NSPoint(x: x, y: native.bounds.midY))
        let offset = min(native.upper, max(native.lower, measured))
        return LineVisualCaret(offset: offset, atLeadingEdge: offset == native.lower)
    }

    /// 业务作用：光标和字符标记沿原生端点选择断点的上游或下游行。
    /// 参数说明:
    /// - local: 当前原生段落内的 UTF-16 位置。
    /// - downstream: 在共享端点处使用实际后继视觉行时为真。
    /// 返回：真实原生行索引，系统未给出适用范围时为空。
    func nativeVisualRow(containing local: Int, downstream: Bool) -> Int? {
        guard orderedPositions else {
            return nativeLines.firstIndex {
                local >= $0.lower && (downstream ? local < $0.upper : local <= $0.upper)
            }
        }
        var lower = 0
        var upper = nativeLines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if downstream ? nativeLines[middle].upper <= local : nativeLines[middle].upper < local {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        guard nativeLines.indices.contains(lower), local >= nativeLines[lower].lower else {
            return nil
        }
        return lower
    }
}
