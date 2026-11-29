enum BaanNames {
    /// 业务作用：归一后的原标识符可通过表名、索引、SQL 列及动态库形式取得专用原生样式。
    /// 参数说明:
    /// - name: 已由词法器取得的有界小写原字节。
    /// - count: 未截断原词元的实际字节数。
    /// 返回：符合确切长度及字段模板的样式，其它名称保留普通标识符。
    static func classify(_ name: [UInt8], count: Int) -> BaanStyle {
        let bareTable = isTableStem(in: name, at: 0)
        switch count {
        case 8:
            if bareTable {
                return .tableDefinition
            }
        case 9:
            if name[0] == 116, isTableStem(in: name, at: 1) {
                return .tableDefinition
            }
            if bareTable, name[8] == 46 {
                return .tableSQL
            }
        case 13:
            if bareTable, name[8] == 46 {
                return .tableSQL
            }
            if name.prefix(5).elementsEqual("rcd.t".utf8), isTableStem(in: name, at: 5) {
                return .tableDefinition
            }
        case 14, 15:
            if bareTable, name[8] == 46, name[13] != 58 {
                return .tableSQL
            }
        case 16, 17:
            if bareTable, name[8..<15].elementsEqual("._index".utf8), BaanScanner.digit(UInt32(name[15])) {
                return .tableDefinition
            }
            if bareTable, name[8..<16].elementsEqual("._compnr".utf8) {
                return .tableDefinition
            }
        default:
            break
        }
        if count > 14, name[5..<9].elementsEqual(".dll".utf8), name[13] == 46,
            letters(name[..<5]), numbers(name[9..<13])
        {
            return .libraryFunction
        }
        if count > 15, name[2..<9].elementsEqual("int.dll".utf8),
            letters(name[..<2]), letters(name[9..<14])
        {
            return .libraryFunction
        }
        if count > 11, name[0] == 105, name[10] == 46, letters(name[1..<6]), numbers(name[6..<10]) {
            return .libraryFunction
        }
        return .identifier
    }

    /// 业务作用：Baan 表名只有五个真正字母及其后的三个数字。
    /// 参数说明:
    /// - name: 当前已规范化的实际名称。
    /// - offset: 预期表名主段在实际名称中的起点。
    /// 返回：完整匹配表名主段时为真。
    private static func isTableStem(in name: [UInt8], at offset: Int) -> Bool {
        name.count >= offset + 8
            && letters(name[offset..<(offset + 5)])
            && numbers(name[(offset + 5)..<(offset + 8)])
    }

    /// 业务作用：真实表、库和函数模板的字母部分保持原生 ASCII 限制。
    /// 参数说明:
    /// - bytes: 已确定实际长度的名称区间。
    /// 返回：整个区间均为 ASCII 字母时为真。
    private static func letters(_ bytes: ArraySlice<UInt8>) -> Bool {
        bytes.allSatisfy {
            BaanScanner.alpha(UInt32($0))
        }
    }

    /// 业务作用：表、库和索引模板在数字段只接纳真实 ASCII 数字。
    /// 参数说明:
    /// - bytes: 已确定实际长度的数字区间。
    /// 返回：全区间符合原生数字规则时为真。
    private static func numbers(_ bytes: ArraySlice<UInt8>) -> Bool {
        bytes.allSatisfy {
            BaanScanner.digit(UInt32($0))
        }
    }
}
