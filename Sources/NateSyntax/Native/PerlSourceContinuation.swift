import Foundation
import NateCore

struct PerlSourceContinuation: Sendable, Equatable {
    private let document: UUID
    private let revision: UInt64
    private let source: UUID
    var next: Int
    let end: Int

    /// 业务作用：将跨片段确认的词法范围绑定到原文根，避免检查点在不同正文间传递样式。
    /// 参数说明:
    /// - snapshot: 提供后继字节的不可变快照。
    /// - next: 已交付片段的排他终点，也是下一次调用必须接续的位置。
    /// - end: 本次已确认词法范围的绝对排他终点。
    /// 返回：只保存来源身份和字节边界，不延长正文树的生命周期。
    init(snapshot: DocumentSnapshot, next: Int, end: Int) {
        document = snapshot.id
        revision = snapshot.revision
        source = snapshot.text.sourceIdentity
        self.next = next
        self.end = end
    }

    /// 业务作用：在沿用已确认的边界前，复验调用者交来的整个片段。
    /// 参数说明:
    /// - text: 本次实际输入，包含已确认范围之后可能存在的代码。
    /// - base: 实际输入的绝对字节起点。
    /// - snapshot: 本次扫描所绑定的快照，独立片段没有快照。
    /// 返回：来源、连续位置和原始 UTF-8 字节均一致时才可接续。
    func matches(_ text: String, base: Int, snapshot: DocumentSnapshot?) -> Bool {
        // 相同文档和修订也可能来自另一棵正文树，不能只凭长度或规范等价的字符串放行。
        guard let snapshot, document == snapshot.id, revision == snapshot.revision,
            source == snapshot.text.sourceIdentity, base == next,
            text.utf8.count <= snapshot.text.byteCount - base
        else {
            return false
        }
        // 长正文仍逐字节确认来源。直接比较 UTF-8 缓冲区，避免每个字节重复经过集合迭代。
        var input = text
        let original = snapshot.text.bytes(in: ByteRange(base, base + text.utf8.count))
        return input.withUTF8 { supplied in
            original.withUnsafeBufferPointer { expected in
                guard expected.count == supplied.count else {
                    return false
                }
                guard let left = expected.baseAddress, let right = supplied.baseAddress else {
                    return expected.isEmpty
                }
                return memcmp(left, right, expected.count) == 0
            }
        }
    }
}
