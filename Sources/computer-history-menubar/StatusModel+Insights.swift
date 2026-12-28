import AppKit
import ComputerHistoryCore
import Foundation

/// `StatusModel` 的行为节律、个人基线、可选自标注与跨天建议加载扩展。
extension StatusModel {
    func openInsights() {
        push(.insights)
        loadInsights()
    }

    func loadInsights() {
        guard !insightsLoading else { return }
        insightsLoading = true
        let targetRoot = root
        Task { [weak self] in
            let bundle = await Task.detached(priority: .utility) {
                let weekly = WeeklyInsightsAnalyzer(root: targetRoot).analyze()
                let state = BehaviorStateEngine(root: targetRoot).evaluate()
                let outcomes = BehaviorOutcomeAnalyzer(root: targetRoot).analyze()
                return (weekly, state, outcomes)
            }.value
            guard let self, !self.stopped else { return }
            self.weeklyInsights = bundle.0
            self.behaviorStateReport = bundle.1
            self.outcomeSignals = bundle.2
            self.insightsLoading = false
        }
    }

    func applyBehaviorTag(_ tagID: String?, note: String? = nil) {
        let targetRoot = root
        let day = behaviorStateReport?.date ?? DateFormatting.day(Date())
        Task { [weak self] in
            let updated = await Task.detached(priority: .userInitiated) { () -> BehaviorStateReport? in
                do {
                    if let tagID, !tagID.isEmpty {
                        let preset = BehaviorSelfTag.preset(for: tagID)
                        let tag = BehaviorSelfTag(
                            date: day,
                            tag: tagID,
                            note: note,
                            suppressDeviationInference: preset?.suppressesDeviation ?? false
                        )
                        try BehaviorTagStore.set(tag, root: targetRoot)
                    } else {
                        try BehaviorTagStore.remove(date: day, root: targetRoot)
                    }
                    return BehaviorStateEngine(root: targetRoot).evaluate(day: day)
                } catch {
                    return nil
                }
            }.value
            guard let self, !self.stopped, let updated else { return }
            self.behaviorStateReport = updated
        }
    }

    func copySuggestion(_ suggestion: WeeklyInsightsAnalyzer.AutomationSuggestion) {
        writeToPasteboard(suggestion.exportPromptMarkdown)
        copiedSuggestionID = suggestion.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if self?.copiedSuggestionID == suggestion.id {
                self?.copiedSuggestionID = nil
            }
        }
    }

    func openMemoryFile(named fileName: String) {
        let url = root.appendingPathComponent("memories").appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        }
    }
}
