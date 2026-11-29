import NateCore

protocol NativeByteStyle: RawRepresentable, Equatable, Sendable where RawValue == UInt8 {
    var kind: SyntaxKind { get }
    var paletteID: UInt8 { get }
}

extension NativeByteStyle {
    /// 业务作用：为同一主题颜色保留可独立判断的结构类别，例如字面内部仍采用运算符颜色的转义。
    /// 参数说明: 无。
    /// 返回：公开语言资源中的原生样式编号。
    var paletteID: UInt8 {
        rawValue
    }
}

struct NativeByteStyleRun<Style: NativeByteStyle>: Equatable, Sendable {
    let range: ByteRange
    let style: Style
    let indentationWarning: Bool
}

enum NativeByteStyleProjection {
    /// 业务作用：将原生原字节类别投影到完整 UTF-8 标量，发布区间不能拆开彩色字形。
    /// 参数说明:
    /// - styles: 词法扫描对每个原字节作出的类别决定。
    /// - bytes: 类别对应的完整原始字节。
    /// - base: 区间在原文正文中的起点。
    /// - indentationWarnings: 原生词法确认且有序的独立警示范围，端点与实际 UTF-8 标量一致。
    /// - budget: 完整分类、样式准备与投影的共同额度。
    /// 返回：最多 65536 个排序且无交叠的样式段，超过总量或范围不对应时拒绝整个区间。
    static func runs<Style: NativeByteStyle>(
        _ styles: [Style],
        bytes: [UInt8],
        base: Int,
        indentationWarnings: [ByteRange] = [],
        budget: inout ANSILexingBudget
    ) throws -> [NativeByteStyleRun<Style>] {
        guard styles.count == bytes.count else {
            throw NateError.invalidRange
        }
        var result: [NativeByteStyleRun<Style>] = []
        var start = 0
        var warningIndex = 0
        while start < styles.count {
            try budget.consume()
            while warningIndex < indentationWarnings.count,
                indentationWarnings[warningIndex].upper <= base + start
            {
                try budget.consume()
                warningIndex += 1
            }
            let warning = warningIndex < indentationWarnings.count ? indentationWarnings[warningIndex] : nil
            let warned = warning.map { $0.lower <= base + start } ?? false
            let boundary = warning.map { (warned ? $0.upper : $0.lower) - base } ?? styles.count
            let style = styles[start]
            var end = start + 1
            while end < styles.count, end < boundary, styles[end] == style || bytes[end] & 0xC0 == 0x80 {
                try budget.consume()
                end += 1
            }
            guard result.count < 65_536 else {
                throw NateError.message("原生词法区间样式超过 65536 段。")
            }
            result.append(
                NativeByteStyleRun(
                    range: ByteRange(base + start, base + end),
                    style: style,
                    indentationWarning: warned
                )
            )
            start = end
        }
        return result
    }

    /// 业务作用：仅为与此视口相交的真实原字节发出颜色、字体和原生数字类别。
    /// 参数说明:
    /// - requested: 当前请求的完整 UTF-8 原字节窗口。
    /// - runs: 来源相同的完整有序候选。
    /// - identifier: 原生数字类别所属的实际语言。
    /// - styles: 当次词法采用的完整主题资源。
    /// - result: 当前操作尚未对外发布的样式集合。
    /// - budget: 索引访问及样式输出的共同额度。
    /// 返回：发出完整且相交的投影；资源或容量失效时拒绝整个操作。
    static func append<Style: NativeByteStyle>(
        _ requested: ByteRange,
        from runs: [NativeByteStyleRun<Style>],
        identifier: String,
        styles: [String: LanguageTokenStyle],
        to result: inout [SyntaxToken],
        budget: inout ANSILexingBudget
    ) throws {
        var lower = 0
        var upper = runs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if runs[middle].range.upper <= requested.lower {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        for run in runs.dropFirst(lower) {
            try budget.consume()
            if run.range.lower >= requested.upper {
                break
            }
            let paletteID = run.style.paletteID
            let id = String(paletteID)
            guard let style = styles[id], result.count < 65_536 else {
                throw NateError.message("原生高亮缺少完整样式或超出 65536 个投影段。")
            }
            result.append(
                SyntaxToken(
                    range: ByteRange(
                        max(requested.lower, run.range.lower),
                        min(requested.upper, run.range.upper)
                    ),
                    kind: run.style.kind,
                    foreground: style.foreground,
                    background: style.background,
                    fontStyle: style.fontStyle,
                    lexicalStyle: identifier + ":" + id,
                    nativeStyle: paletteID,
                    indentationWarning: run.indentationWarning
                )
            )
        }
    }
}
