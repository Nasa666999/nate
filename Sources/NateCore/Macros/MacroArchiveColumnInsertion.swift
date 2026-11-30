import Foundation

extension MacroArchiveWriter {
    /// 业务作用：列宏存储完整固定文字或生成参数，按播放时的目标重新生成结果。
    /// 参数说明:
    /// - value: 已验证的完整列编辑意图。
    /// 返回：写入稳定字段；超出归档容量或取消时整份失败。
    mutating func columnInsertion(_ value: ColumnInsertionValue) throws {
        switch value {
        case .text(let text):
            guard text.utf8.count <= maximumBytes - data.count - 37 else {
                throw NateError.message("宏列文本与归档索引超过 8 MiB。")
            }
            unsigned(UInt8(0))
            unsigned(UInt32(text.utf8.count))
            try append(Data(text.utf8))
        case .numbers(let format):
            guard data.count <= maximumBytes - 61 else {
                throw NateError.message("宏列数字与归档索引超过 8 MiB。")
            }
            let padding: UInt8
            switch format.padding {
            case .none: padding = 0
            case .zeros: padding = 1
            case .spaces: padding = 2
            }
            unsigned(UInt8(1))
            unsigned(UInt64(bitPattern: format.start))
            unsigned(UInt64(bitPattern: format.step))
            unsigned(UInt64(format.repetitions))
            unsigned(UInt8(format.radix))
            unsigned(UInt16(format.minimumWidth))
            unsigned(padding | (format.uppercase ? 4 : 0))
        }
    }
}

extension MacroArchiveReader {
    /// 业务作用：读取明确的列编辑模式及字段，不允许未知模式或填充位取得正文写入权。
    /// 参数说明: 无。
    /// 返回：尚未执行的完整文字或数字参数；截断、非法 UTF-8 或未知标识拒绝整份归档。
    mutating func columnInsertion() throws -> ColumnInsertionValue {
        switch try unsigned(UInt8.self) {
        case 0:
            let count = Int(try unsigned(UInt32.self))
            guard (1...ColumnInsertionValue.maximumTextBytes).contains(count),
                let text = UTF8Text.decode(try bytes(count))
            else {
                throw MacroArchiveError.unsupportedFormat
            }
            return .text(text)
        case 1:
            let start = Int64(bitPattern: try unsigned(UInt64.self))
            let step = Int64(bitPattern: try unsigned(UInt64.self))
            guard let repetitions = Int(exactly: try unsigned(UInt64.self)) else {
                throw MacroArchiveError.unsupportedFormat
            }
            let radix = Int(try unsigned(UInt8.self))
            let width = Int(try unsigned(UInt16.self))
            let flags = try unsigned(UInt8.self)
            guard flags <= 7 else {
                throw MacroArchiveError.unsupportedFormat
            }
            let padding: ColumnNumberPadding
            switch flags & 3 {
            case 0: padding = .none
            case 1: padding = .zeros
            case 2: padding = .spaces
            default: throw MacroArchiveError.unsupportedFormat
            }
            return .numbers(
                ColumnNumberFormat(
                    start: start,
                    step: step,
                    radix: radix,
                    repetitions: repetitions,
                    padding: padding,
                    minimumWidth: width,
                    uppercase: flags & 4 != 0
                )
            )
        default:
            throw MacroArchiveError.unsupportedFormat
        }
    }
}
