import CoreFoundation
import Foundation
import NateCore

struct UnidentifiedFileEncoding: LocalizedError {
    /// 业务作用：区分缺少编码证据与已知编码解码失败，后者仍应明确报告原错误。
    /// 参数说明: 无。
    /// 返回：与非法 UTF-8 正文一致的用户提示。
    var errorDescription: String? {
        NateError.invalidText.localizedDescription
    }
}

enum FileEncodingSuggestion {
    /// 业务作用：从原字节的有界文本样本提供传统编码候选，供用户选择重新解释方式。
    /// 参数说明:
    /// - data: 同一磁盘读取所得的原字节。
    /// - catalog: 与正式打开相同的严格代码页映射。
    /// 返回：系统统计候选能按产品代码页精确解释样本时返回候选；其它情况由用户直接选择。
    static func candidate(in data: Data, catalog: LegacyCodecCatalog?) -> TextEncoding? {
        let byteLimit = 32_768
        var prefix = data.prefix(byteLimit)
        // 采样边界优先落在原始物理行末，避免将跨界字节交给检测器当作非法序列。
        if data.count > byteLimit,
            let newline = prefix.suffix(1024).lastIndex(where: { $0 == 0x0A || $0 == 0x0D })
        {
            prefix = prefix.prefix(through: newline)
        }
        // 极短、缺少非 ASCII 字节或包含二进制控制字节的样本没有足够证据提供候选。
        guard prefix.count >= 64, prefix.lazy.filter({ $0 >= 0x80 }).prefix(8).count == 8,
            !prefix.contains(where: { ($0 < 0x20 && ![9, 10, 12, 13].contains($0)) || $0 == 0x7F })
        else {
            return nil
        }
        let sample = Data(prefix)
        var converted: NSString?
        var lossy: ObjCBool = false
        let detected = NSString.stringEncoding(
            for: sample,
            encodingOptions: [.allowLossyKey: false],
            convertedString: &converted,
            usedLossyConversion: &lossy
        )
        // 系统编码名称可能指向不同的映射。只有正文与原字节都能按实际代码页逐字节复现才显示。
        guard detected != 0, !lossy.boolValue, let native = converted as String? else {
            return nil
        }
        let systemEncoding = CFStringConvertNSStringEncodingToEncoding(detected)
        guard
            let encoding = TextEncoding.legacyFileFallbacks.first(where: { $0.cfEncoding == systemEncoding }),
            let text = try? encoding.decode(sample, catalog: catalog), text.utf8.elementsEqual(native.utf8),
            text.unicodeScalars.lazy.filter({ !$0.isASCII && $0.properties.isAlphabetic }).prefix(8).count
                == 8,
            !text.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control && ![9, 10, 12, 13].contains($0.value)
            }),
            let reencoded = try? encoding.encode(text, catalog: catalog), reencoded == sample
        else {
            return nil
        }
        return encoding
    }
}
