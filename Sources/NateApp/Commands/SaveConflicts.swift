import AppKit
import NateCore
import NatePlatform
import NateStorage

extension ApplicationController {
    /// 业务作用：冲突选择绑定当前修订和可检查的磁盘证据，确认不能成为永久覆盖授权。
    /// 参数说明: 无。
    /// 返回：比较、单次保留本地写回、重新载入或取消，失败保留正文与恢复副本。
    func resolveSaveState() async {
        guard let document = active else {
            return
        }
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard mainWindow?.editor.finishComposition() != false else {
            return
        }
        if document.url == nil && document.pendingOriginalPath != nil {
            verifyRecoveryBinding(document)
            return
        }
        guard let url = document.url else {
            await saveAs(document)
            return
        }
        if !document.conflict {
            if document.recoveryError != nil {
                _ = await flushRecovery()
            }
            _ = await flush(document)
            refreshUI()
            return
        }
        let revision = document.buffer.revision
        let generation = document.targetGeneration
        let baseline = document.baseline
        let stillOwnsBinding = {
            document.url == url && document.targetGeneration == generation
                && self.documents.contains { $0 === document }
        }
        let stillOwnsChoice = {
            !self.closing && !document.closing && self.active === document && document.conflict
                && stillOwnsBinding() && document.baseline == baseline && document.buffer.revision == revision
        }
        let staleChoice = "当前文档、正文或原路径已变化，请重新处理保存冲突。"
        let expected = try? await readIO.readCancellable {
            token in
            try self.fileAccess.baseline(
                url,
                permit: {
                    !token.isCancelled
                }
            )
        }
        // 后台磁盘确认期间可能打开了别的文档。只有最初所选的同一修订和绑定才能打开确认面板。
        guard stillOwnsChoice(), !document.bindingChange else {
            mainWindow?.status.stringValue = staleChoice
            return
        }
        let alert = NSAlert()
        alert.messageText = "外部文件与本地缓冲区冲突"
        alert.informativeText =
            document.name + "\n" + (document.failure ?? "磁盘内容已经变化。")
            + "\n保留本地仅授权覆盖本次检查的磁盘内容；后续外部变化仍会暂停自动覆盖。"
        alert.addButton(withTitle: "比较磁盘与本地")
        alert.addButton(withTitle: "保留本地并写回")
        alert.addButton(withTitle: "载入外部内容")
        alert.addButton(withTitle: "取消")
        let choice = alert.runModal()
        // 同一路径往返后仍需新的确认。模态面板返回的旧选择不能给新绑定授权。
        guard stillOwnsChoice(), !document.bindingChange else {
            mainWindow?.status.stringValue = staleChoice
            return
        }
        if choice == .alertFirstButtonReturn {
            await compareWithDisk(document)
            return
        }
        if choice == .alertThirdButtonReturn {
            await reload(document)
            return
        }
        guard choice == .alertSecondButtonReturn else {
            return
        }
        guard let expected, !document.buffer.isReadOnly, !document.bindingChange else {
            SystemIntegration.alert("原目标不可覆盖", "目标缺失、只读或正在变更，请使用另存为建立明确的新目标。")
            return
        }
        guard await flushRecovery() else {
            return
        }
        // 恢复等待期间可以发生关闭、只读切换或其他目标动作，旧确认不能跨越这些边界。
        guard stillOwnsChoice(), !document.bindingChange, !document.buffer.isReadOnly,
            !document.buffer.isEditingSuspended
        else {
            mainWindow?.status.stringValue = staleChoice
            return
        }
        document.bindingChange = true
        defer {
            document.bindingChange = false
        }
        guard await waitForOriginalSave(document) else {
            return
        }
        // 恢复落盘与在途写入均可挂起，授权只属于用户刚刚审阅的正文。
        guard stillOwnsChoice(),
            !document.buffer.isReadOnly, !document.buffer.isEditingSuspended
        else {
            mainWindow?.status.stringValue = staleChoice
            return
        }
        let snapshot = document.buffer.snapshot
        let changeSavePoint = document.buffer.changeHistorySavePoint()
        let encoding = document.encoding
        let catalog = codecs
        let permit = CancellationToken()
        let request = fileOperations.begin(
            title: "确认冲突写回",
            target: url,
            documentID: snapshot.id,
            revision: snapshot.revision,
            targetGeneration: generation,
            permission: permit
        )
        document.savePermit = permit
        document.saveOperation = request
        defer {
            if document.savePermit === permit {
                document.savePermit = nil
            }
            if document.saveOperation?.id == request.id {
                document.saveOperation = nil
            }
        }
        do {
            let backup = try saveBackupRequest(request)
            let result = try await fileIO.run {
                try self.fileOperations.perform(request) {
                    let content = try FileWriteContent(
                        text: snapshot.text,
                        encoding: encoding,
                        catalog: catalog,
                        permit: { !request.permission.isCancelled }
                    )
                    return try self.fileOperations.write(
                        using: self.fileAccess,
                        request: request,
                        content,
                        to: url,
                        expected: expected,
                        backup: backup
                    )
                }
            }
            // 写入结果只更新它实际持久化的绑定。仍在该文件中的后继输入继续由保存点判断是否已落盘。
            guard stillOwnsBinding() else {
                return
            }
            document.baseline = result
            document.savedText = snapshot.text
            document.savedEncoding = encoding
            document.lastSavedRevision = snapshot.revision
            document.conflict = false
            document.failure = nil
            document.state = "已保存"
            document.evaluateDirty()
            scheduleSavedModifications(changeSavePoint, document: document)
            refreshUI()
        }
        catch is CancellationError {
            fileOperations.complete(request, error: CancellationError())
            guard stillOwnsBinding() else {
                return
            }
            document.state = "本次写回已取消"
            refreshUI()
        }
        catch {
            fileOperations.complete(request, error: error)
            guard stillOwnsBinding() else {
                return
            }
            document.failure = error.localizedDescription
            refreshUI()
        }
    }

    /// 业务作用：比较展示共同保存基线、本地与外部，比较本身不会覆盖文件。
    /// 参数说明:
    /// - document: 冲突文档。
    /// 返回：发起窗口和快照仍有效时显示只读结果；取消停止等待，迟到结果无法取得当前结果区。
    func compareWithDisk(_ document: WorkspaceDocument) async {
        guard !Task.isCancelled, !closing, !document.closing, active === document, let window = mainWindow,
            window.editor.document === document.buffer, !window.hasMarkedEditorInput, let url = document.url
        else {
            return
        }
        let local = document.buffer.snapshot
        let base = document.savedText
        let target = document.targetGeneration
        let baseline = document.baseline
        let presentation = window.resultGeneration
        let focus = window.editor.focusGeneration
        let encoding = document.encoding
        let access = fileAccess, catalog = codecs
        let runtime = documentComparison
        let request = UUID()
        // 后继请求先接管呈现资格，撤销旧任务的计算与读取等待权。
        runtime.conflictRequest = request
        runtime.conflictTask?.cancel()
        if runtime.task == nil {
            runtime.failure = nil
        }
        let stillOwnsResult = {
            !Task.isCancelled && !self.closing && !document.closing && self.active === document
                && self.mainWindow === window && window.editor.document === document.buffer
                && window.editor.focusGeneration == focus && !window.hasMarkedEditorInput
                && document.url == url && document.targetGeneration == target && document.baseline == baseline
                && document.buffer.revision == local.revision && window.resultGeneration == presentation
                && runtime.conflictRequest == request
        }
        let task = Task {
            defer {
                if runtime.conflictRequest == request {
                    runtime.conflictRequest = nil
                    runtime.conflictTask = nil
                }
            }
            do {
                // 先限制内存中的原文和磁盘描述符读取，外部大文件不能挤占正常打开和保存的通道。
                guard base.byteCount <= TextComparison.maximumBytesPerSide,
                    local.text.byteCount <= TextComparison.maximumBytesPerSide
                else {
                    throw NateError.message("三方比较每份正文最多 8 MiB。")
                }
                let external = try await runtime.io.readCancellable {
                    token in
                    try access.load(
                        url,
                        encoding: encoding,
                        catalog: catalog,
                        maximumBytes: TextComparison.maximumBytesPerSide + 4,
                        permit: {
                            !token.isCancelled
                        }
                    )
                }
                // 读取结束后旧窗口可能已经失去呈现资格，无需再用旧快照占用计算通道。
                guard stillOwnsResult() else {
                    return
                }
                let output = try await runtime.io.readCancellable { token in
                    try Self.conflictComparisonResult(
                        base: base,
                        local: local.text,
                        disk: external.tree,
                        permit: { !token.isCancelled }
                    )
                }
                // 其它标签、新正文或同窗后继工具操作已经接管结果区域时，旧差异没有呈现资格。
                guard stillOwnsResult() else {
                    return
                }
                window.showResults(output)
            }
            catch is CancellationError {
                return
            }
            catch {
                if stillOwnsResult() {
                    SystemIntegration.alert("无法比较冲突", error.localizedDescription)
                }
            }
        }
        runtime.conflictTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 业务作用：以同一基线精确比较两份原字节正文，按物理行展示可区分的换行及空范围。
    /// 参数说明:
    /// - base: 最后一次有效保存的共同正文。
    /// - local: 当前待保存正文。
    /// - disk: 本次完整读取的外部正文。
    /// - permit: 后台比较仍拥有执行资格。
    /// 返回：两组完整差异；任何一组超过行数、时间或呈现容量时整体失败。
    private nonisolated static func conflictComparisonResult(
        base: PieceTree,
        local: PieceTree,
        disk: PieceTree,
        permit: @escaping @Sendable () -> Bool
    ) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        // 索引提供三份正文的物理行总数，超限时不扫描和分配两组完整行数据。
        guard
            physicalComparisonLineCount(base) + physicalComparisonLineCount(local)
                + physicalComparisonLineCount(disk)
                <= TextComparison.maximumCombinedLines
        else {
            throw NateError.message("三方比较合计最多十万个物理行。")
        }
        let working = try TextComparison(original: base, revised: local, deadline: deadline, permit: permit)
        let external = try TextComparison(original: base, revised: disk, deadline: deadline, permit: permit)
        let sections = [
            ("共同保存基线 → 本地", local, working),
            ("共同保存基线 → 外部磁盘", disk, external),
        ]
        let maximumResultBytes = 1_048_576
        let capacityError = NateError.message("三方比较结果超过 1 MiB，未显示部分差异。")
        var output = ""
        var outputBytes = 0
        for (heading, revised, comparison) in sections {
            let header =
                (output.isEmpty ? "" : "\n") + heading + "\n"
                + (comparison.hunks.isEmpty ? "正文相同。\n" : "")
            output += header
            outputBytes += header.utf8.count
            for hunk in comparison.hunks {
                guard permit() else {
                    throw CancellationError()
                }
                guard .now < deadline else {
                    throw NateError.message("三方比较超过五秒，未显示部分差异。")
                }
                // 先限制原字节再建立可见的转义文本，避免单个变更在呈现前放大内存。
                guard hunk.originalRange.count + hunk.revisedRange.count <= maximumResultBytes - outputBytes
                else {
                    throw capacityError
                }
                let removed =
                    Self.conflictLineLabel(hunk.originalLines) + " − "
                    + String(reflecting: base.text(in: hunk.originalRange))
                let inserted =
                    Self.conflictLineLabel(hunk.revisedLines) + " + "
                    + String(reflecting: revised.text(in: hunk.revisedRange))
                let change = removed + "\n" + inserted + "\n"
                let changeBytes = change.utf8.count
                guard changeBytes <= maximumResultBytes - outputBytes else {
                    throw capacityError
                }
                output += change
                outputBytes += changeBytes
            }
        }
        guard permit() else {
            throw CancellationError()
        }
        guard .now < deadline else {
            throw NateError.message("三方比较超过五秒，未显示部分差异。")
        }
        guard outputBytes <= maximumResultBytes else {
            throw capacityError
        }
        return output
    }

    /// 业务作用：采用与逐行比较相同的物理行定义，正文末尾的编辑停靠点不占比较容量。
    /// 参数说明:
    /// - text: 带原始换行索引的不可变正文。
    /// 返回：含真实正文或行结束符的物理行数；空正文为零。
    private nonisolated static func physicalComparisonLineCount(_ text: PieceTree) -> Int {
        switch text.byte(at: text.byteCount - 1) {
        case nil, 10, 13:
            return text.lineCount - 1
        default:
            return text.lineCount
        }
    }

    /// 业务作用：把增删区间定位到从一开始计数的物理行，空区间展示插入位置。
    /// 参数说明:
    /// - lines: 以零为起点的半开物理行范围。
    /// 返回：单行、连续行或行前位置的只读标签。
    private nonisolated static func conflictLineLabel(_ lines: Range<Int>) -> String {
        let first = lines.lowerBound + 1
        switch lines.count {
        case 0:
            return "第 \(first) 行前"
        case 1:
            return "第 \(first) 行"
        default:
            return "第 \(first)–\(lines.upperBound) 行"
        }
    }
}
