import ComputerHistoryCore
import Foundation

/// `StatusModel` 的日报周报生成导出、GitHub 私有备份与模型请求用量详情扩展。
extension StatusModel {

    // MARK: - 日报、周报与材料导出

    func openReports() {
        showsReports = true
        loadReports()
    }

    func loadReports() {
        guard !reportBusy else { return }
        let root = root
        let period = ReportPeriod(kind: reportKind, date: reportDate)
        reportLoadTask?.cancel()
        reportLoading = true
        reportError = nil
        reportMessage = nil
        reportText = ""
        reportMaterial = ""
        reportLoadTask = Task { [weak self] in
            let result = await Task.detached { () -> Result<String, Error> in
                do {
                    let report = try ActivityReport.load(root: root, period: period)
                    return .success(report?.markdown ?? "")
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !self.stopped, !Task.isCancelled else { return }
            switch result {
            case .success(let text):
                self.reportText = text
            case .failure(let error):
                self.reportError = fileFeedback(error, file: period.title, formatAction: "请重新生成报告。")
            }
            self.reportLoading = false
        }
    }

    func generateReport() {
        var arguments = [
            "report",
            "--kind", reportKind.rawValue,
            "--day", ReportPeriod.day(reportDate),
            "--wait-lock",
        ]
        if !reportText.isEmpty {
            arguments.append("--overwrite")
        }
        runReportCommand(arguments, message: "报告已生成", generatingReport: true)
    }

    func runReportCommand(_ arguments: [String], message: String, generatingReport: Bool = false) {
        guard !reportBusy, !reportLoading else { return }
        let root = root
        let binary = commandExecutable
        reportBusy = true
        reportError = nil
        reportMessage = nil
        reportGenerating = generatingReport
        reportTask = Task { [weak self] in
            let worker = Task.detached {
                Result {
                    try Task.checkCancellation()
                    try LocalCommand.run(
                        binary.path,
                        arguments + ["--out", root.path],
                        timeout: 1800,
                        cancelled: { Task<Never, Never>.isCancelled }
                    )
                }
            }
            let result = await withTaskCancellationHandler(
                operation: { await worker.value },
                onCancel: {
                    if generatingReport { worker.cancel() }
                }
            )
            guard let self, !self.stopped else { return }
            self.reportBusy = false
            self.reportGenerating = false
            self.reportTask = nil
            switch result {
            case .failure(is CancellationError):
                self.reportMessage = "报告生成已停止"
            case .failure(let error):
                self.reportError = String(describing: error)
            case .success:
                self.loadReports()
                self.reportMessage = message
            }
        }
    }

    func cancelReportGeneration() {
        guard reportGenerating else { return }
        reportTask?.cancel()
    }

    func copyReport(material: Bool) {
        withReportText(material: material) { model, text in
            model.writeToPasteboard(text)
            model.reportMessage = material ? "已复制给 AI 的材料" : "已复制报告"
        }
    }

    func saveReport(to url: URL, material: Bool) {
        withReportText(material: material) { model, text in
            do {
                try ActivityExport.write(ActivityExport.formatted(text, format: url.pathExtension), to: url)
                model.reportMessage = "已导出 \(url.lastPathComponent)"
                model.reportError = nil
            } catch {
                model.reportError = fileFeedback(error, file: url.lastPathComponent, saving: true)
            }
        }
    }

    private func withReportText(material: Bool, action: @escaping (StatusModel, String) -> Void) {
        guard !reportBusy, !reportLoading else { return }
        if !material || !reportMaterial.isEmpty {
            let text = material ? reportMaterial : reportText
            if !text.isEmpty { action(self, text) }
            return
        }
        let root = root
        let period = ReportPeriod(kind: reportKind, date: reportDate)
        reportBusy = true
        reportError = nil
        reportMessage = nil
        reportTask = Task { [weak self] in
            let result = await Task.detached {
                Result { try ActivityExport.aiMaterial(root: root, period: period) }
            }.value
            guard let self, !self.stopped, !Task.isCancelled else { return }
            self.reportBusy = false
            switch result {
            case .success(let text):
                self.reportMaterial = text
                action(self, text)
            case .failure(let error):
                self.reportError = String(describing: error)
            }
        }
    }

    // MARK: - GitHub 私有备份设置

    func setBackupEnabled(_ enabled: Bool) {
        do {
            guard var settings = try BackupSettings.load(root: root) else {
                settingsTab = .backup
                openSummarySettings()
                reportError = "请先填写独立的 GitHub 私有仓库。"
                return
            }
            settings.enabled = enabled
            try settings.save(root: root)
            effectiveBackupEnabled = enabled
            backupEnabled = enabled
        } catch {
            settingsTab = .backup
            openSummarySettings()
            reportError = String(describing: error)
        }
    }

    func loadBackupSettings() {
        do {
            let settings = try BackupSettings.load(root: root)
            backupRepository = settings?.repository ?? ""
            backupEnabled = settings?.enabled ?? false
            backupFrequency = settings?.frequency ?? .daily
            savedBackupRepository = backupRepository
            savedBackupEnabled = backupEnabled
            savedBackupFrequency = backupFrequency
            effectiveBackupEnabled = backupEnabled
            backupLoaded = true
            let status = BackupStatus.load(root: root)
            let lastFormatted = status.lastSuccess.map {
                "最近备份：" + $0.formatted(date: .abbreviated, time: .shortened)
            }
            backupMessage = status.error ?? lastFormatted ?? "尚无成功备份"
        } catch {
            backupLoaded = false
            reportError = String(describing: error)
        }
    }

    func saveBackupSettings() {
        guard backupLoaded else { return }
        do {
            let trimmedRepo = backupRepository.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRepo.isEmpty && !backupEnabled {
                if var settings = try BackupSettings.load(root: root) {
                    settings.enabled = false
                    settings.frequency = backupFrequency
                    try settings.save(root: root)
                }
            } else {
                try BackupSettings(
                    repository: trimmedRepo,
                    enabled: backupEnabled,
                    frequency: backupFrequency
                ).save(root: root)
            }
            effectiveBackupEnabled = backupEnabled
            savedBackupRepository = backupRepository
            savedBackupEnabled = backupEnabled
            savedBackupFrequency = backupFrequency
            reportMessage = backupEnabled ? "已启用自动私有备份（\(backupFrequency.label)）" : "GitHub 备份已关闭"
            reportError = nil
        } catch {
            reportError = String(describing: error)
        }
    }

    // MARK: - 模型用量请求详情

    func openRequest(_ record: ModelRequest) {
        detailTask?.cancel()
        let url = root.appendingPathComponent("requests/" + record.id + ".json")
        let request = UUID()
        detailRequest = request
        requestError = nil
        detailTask = Task { [weak self] in
            let result = await Task.detached { () -> Result<ModelRequest, Error> in
                Result { try ModelRequest.load(url: url) }
            }.value
            guard let self, !self.stopped, !Task.isCancelled, self.detailRequest == request else { return }
            switch result {
            case .success(let value):
                self.requestDetail = value
            case .failure(let error):
                self.requestError = "读取请求失败：\(error.localizedDescription)"
            }
            self.detailTask = nil
        }
    }

    func closeUsage() {
        detailRequest = UUID()
        detailTask?.cancel()
        detailTask = nil
        requestDetail = nil
        showsUsage = false
    }
}
