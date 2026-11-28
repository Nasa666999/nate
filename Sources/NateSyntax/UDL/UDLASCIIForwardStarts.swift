struct UDLASCIIForwardStarts {
    private let starts: [Bool]

    /// 业务作用：确定默认上下文中可能从普通词元内部开始的前向标记，供连续 ASCII 正文安全合并。
    /// 参数说明:
    /// - definition: 当前已验证的完整定义。
    /// - comments: 注释字段按原位置展开后的候选。
    /// - delimiters: 分隔符字段按原位置展开后的候选。
    /// - budget: 规则准备与实际词法扫描共用的额度。
    /// 返回：可精确判定 ASCII 开端时提供索引，Unicode 大小写回退规则保持逐字符判定。
    init?(
        definition: UDLDefinition,
        comments: [Int: [String]],
        delimiters: [Int: [String]],
        budget: UDLScanBudget
    ) throws {
        var groups: [[String]] = [comments[0] ?? [], comments[3] ?? [], definition.lists["Operators1"] ?? []]
        for index in 0..<8 {
            groups.append(delimiters[index * 3] ?? [])
        }
        for action in UDLFoldRules.actions {
            groups.append(definition.lists["Folders in code1, " + action] ?? [])
        }
        var starts = Array(repeating: false, count: 128)
        for pattern in groups.joined() {
            try budget.consume()
            let bytes = pattern.utf8
            if definition.caseIgnored {
                // 原生非 ASCII 小写比较按完整字面执行，首字节不足以排除可能匹配。
                try budget.consume(bytes.count)
                if bytes.contains(where: { byte in
                    byte >= 128
                }) {
                    return nil
                }
            }
            guard let first = bytes.first, first < 128 else {
                continue
            }
            starts[Int(first)] = true
            if definition.caseIgnored {
                if (65...90).contains(first) {
                    starts[Int(first) + 32] = true
                }
                else if (97...122).contains(first) {
                    starts[Int(first) - 32] = true
                }
            }
        }
        self.starts = starts
    }

    /// 业务作用：合并已经失去整词起点资格的普通正文，保留前向标记、空白、NUL 和原始 Unicode 的判定位置。
    /// 参数说明:
    /// - bytes: 当前完整词法输入。
    /// - start: 已确认普通 ASCII 字节后的原字节位置。
    /// - budget: 本行共用的执行和取消额度。
    /// 返回：第一个仍须进行完整词法判定的位置，额度失效时抛错。
    func ordinaryEnd(in bytes: [UInt8], after start: Int, budget: UDLScanBudget) throws -> Int {
        var cursor = start
        while cursor < bytes.count {
            let limit = min(bytes.count, cursor + 256)
            let lower = cursor
            while cursor < limit, (33...126).contains(bytes[cursor]), !starts[Int(bytes[cursor])] {
                cursor += 1
            }
            try budget.consume(cursor - lower)
            if cursor < limit {
                break
            }
        }
        return cursor
    }
}
