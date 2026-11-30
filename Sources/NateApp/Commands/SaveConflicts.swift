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
    /// 返回：发起窗口和快照仍有效时显示只读结果；迟到结果无法取得当前结果区。
    func compareWithDisk(_ document: WorkspaceDocument) async {
        guard !closing, !document.closing, active === document, let window = mainWindow,
            window.editor.document === document.buffer, !window.hasMarkedEditorInput, let url = document.url
        else {
            return
        }
        let local = document.buffer.snapshot
        let base = document.savedText
        let target = document.targetGeneration
        let baseline = document.baseline
        let presentation = window.resultGeneration
        let encoding = document.encoding
        let catalog = codecs
        let runtime = documentComparison
        let request = UUID()
        runtime.conflictRequest = request
        defer {
            if runtime.conflictRequest == request {
                runtime.conflictRequest = nil
            }
        }
        let stillOwnsResult = {
            !Task.isCancelled && !self.closing && !document.closing && self.active === document
                && self.mainWindow === window && window.editor.document === document.buffer
                && !window.hasMarkedEditorInput
                && document.url == url && document.targetGeneration == target && document.baseline == baseline
                && document.buffer.revision == local.revision && window.resultGeneration == presentation
                && runtime.conflictRequest == request
        }
        do {
            let output = try await readIO.readCancellable {
                token in
                let external = try self.fileAccess.load(
                    url,
                    encoding: encoding,
                    catalog: catalog,
                    permit: {
                        !token.isCancelled
                    }
                )
                let original = TextTransforms.lines(base.text()).map(\.body)
                let current = TextTransforms.lines(local.text.text()).map(\.body)
                let disk = TextTransforms.lines(external.text).map(\.body)
                guard original.count + current.count + disk.count <= 100_000 else {
                    throw NateError.message("三方逐行比较超过 100000 行预算，请选择较小范围。")
                }
                let localDiff = current.difference(from: original).map {
                    String(describing: $0)
                }.joined(separator: "\n")
                let diskDiff = disk.difference(from: original).map {
                    String(describing: $0)
                }.joined(separator: "\n")
                return "共同保存基线 → 本地\n" + localDiff + "\n\n共同保存基线 → 外部磁盘\n" + diskDiff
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
}
