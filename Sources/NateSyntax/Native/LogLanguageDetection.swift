import Foundation
import NateCore

enum LogLanguageDetection {
    private static let maximumBytes = 64 * 1024
    private static let maximumLineBytes = 4096
    private static let maximumLines = 64
    private static let diagnosticStyles: Set<Int> = [1, 7, 14, 16, 17, 18, 19, 20, 22, 26]
    private static let tracebackHeader = Array("Traceback (most recent call last):".utf8)

    /// 业务作用：只让日志文件名进入额外内容探测，避免在普通代码或压缩文件名上误选日志模式。
    /// 参数说明:
    /// - name: 已按文件关联规则转成小写的文件名。
    /// 返回：`.log` 及以十进制数字结尾的常用轮转名为真。
    static func acceptsFilename(_ name: String) -> Bool {
        if name.hasSuffix(".log") {
            return true
        }
        guard let marker = name.range(of: ".log.", options: .backwards) else {
            return false
        }
        let rotation = name[marker.upperBound...].utf8
        return !rotation.isEmpty && rotation.allSatisfy { (48...57).contains($0) }
    }

    /// 业务作用：由完整物理行中的重复诊断或实际 SGR 控制字选择现有日志呈现模式。
    /// 参数说明:
    /// - source: 用于识别和显示的同一已解码正文快照。
    /// 返回：证据足够时给出 ErrorList 或 ANSI 的语言标识，证据不足、取消或超时时保持普通文本。
    static func language(in source: PieceTree) -> String? {
        var budget = ANSILexingBudget(deadline: .now + .milliseconds(60), maximumSteps: 1_048_576)
        var colored = false
        var diagnostics = 0
        var traceback = false
        do {
            for line in 0..<min(source.lineCount, maximumLines) {
                try budget.check()
                // 只分析带完整结束证据的物理行，不能让采样界限处的残缺标记提升语言资格。
                let physical = source.lineRange(line)
                guard physical.upper <= maximumBytes else {
                    break
                }
                let range = source.lineRange(line, includeEnding: false)
                guard range.count <= maximumLineBytes else {
                    continue
                }
                let bytes = source.bytes(in: range)
                if !colored {
                    colored = try containsSGR(bytes, budget: &budget)
                }
                if bytes.elementsEqual(tracebackHeader) {
                    traceback = true
                    continue
                }
                var recognizer = ErrorListRecognition(bytes: bytes, budget: budget)
                let style = try recognizer.style()
                let diagnostic = try isDiagnostic(style, recognizer: &recognizer)
                budget = recognizer.budget
                if diagnostic {
                    diagnostics += 1
                    if diagnostics >= 2 || (traceback && style == 1) {
                        try budget.check()
                        return "errorlist"
                    }
                }
            }
            try budget.check()
            return colored ? "escseq" : nil
        }
        catch {
            // 资源截止或任务取消都撤销当前探测结论，继续沿普通文本打开。
            return nil
        }
    }

    /// 业务作用：自动模式切换需要强于单行着色的证据，数字时间戳本身不能充当编译器位置。
    /// 参数说明:
    /// - style: 随包诊断词法器给出的原生类别。
    /// - recognizer: 同一完整物理行及共同读取预算。
    /// 返回：该行具有明确诊断类别，编译器还须有实际级别标记。
    private static func isDiagnostic(_ style: Int, recognizer: inout ErrorListRecognition) throws -> Bool {
        if style == 2 || style == 3 {
            if try recognizer.contains(": error:") || recognizer.contains(": warning:")
                || recognizer.contains(": fatal error:") || recognizer.contains(": note:")
                || recognizer.contains(": remark:")
            {
                return true
            }
            return try style == 3
                && (recognizer.contains(": error ") || recognizer.contains(": warning ")
                    || recognizer.contains(": fatal error ") || recognizer.contains(": note "))
        }
        return diagnosticStyles.contains(style)
    }

    /// 业务作用：从实际 ESC 字节确认完整 SGR，排除文本形式的转义拼写及非颜色控制命令。
    /// 参数说明:
    /// - bytes: 已取得完整结束证据的物理行正文。
    /// - budget: 与其它日志证据共用的工作量和截止。
    /// 返回：发现带真实结束符的有限 SGR 序列时为真。
    private static func containsSGR(_ bytes: [UInt8], budget: inout ANSILexingBudget) throws -> Bool {
        guard bytes.count >= 3 else {
            return false
        }
        for start in 0..<(bytes.count - 2) {
            try budget.consume()
            guard bytes[start] == 27, bytes[start + 1] == 91 else {
                continue
            }
            let end = min(bytes.count, start + 34)
            for cursor in (start + 2)..<end {
                try budget.consume()
                let byte = bytes[cursor]
                if byte == 109 {
                    return true
                }
                if !((48...57).contains(byte) || byte == 59 || byte == 58) {
                    break
                }
            }
        }
        return false
    }
}
