import AppKit
import ComputerHistoryCore
import SwiftUI

// MARK: - 记忆文档详情页

/// 在面板内按 `###` 分节与列表项就地渲染完整记忆文档。
struct DetailPane: View {
    let content: StatusModel.DetailContent
    @ObservedObject var model: StatusModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            Divider().opacity(0.4)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(content.files) { file in
                        fileView(file)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.4)

            footer
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: DesignTokens.Dimensions.panelWidth, height: DesignTokens.Dimensions.panelHeight)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            PanelBackButton(helpText: "返回时间线", action: onClose)

            VStack(alignment: .leading, spacing: 2) {
                Text(content.title)
                    .font(DesignTokens.Typography.bodySemibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(timeLabel)
                    .font(DesignTokens.Typography.monoCaption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if !content.apps.isEmpty {
                ApplicationBadges(bundleIDs: content.apps)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Button {
                model.copyDetail()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.copiedDetail ? "checkmark" : "doc.on.doc")
                        .font(DesignTokens.Typography.caption)
                    Text(model.copiedDetail ? "已复制" : "复制全文")
                        .font(DesignTokens.Typography.footnote)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.copiedDetail ? Color.green : Color.primary)
            .help("复制整份记忆的 Markdown 原文")

            Button {
                NSWorkspace.shared.activateFileViewerSelecting(content.files.map(\.url))
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(DesignTokens.Typography.caption)
                    Text("在访达中显示")
                        .font(DesignTokens.Typography.footnote)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("在访达中定位该记忆文件")

            Button {
                if let first = content.files.first {
                    NSWorkspace.shared.open(first.url)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(DesignTokens.Typography.caption)
                    Text("外部打开")
                        .font(DesignTokens.Typography.footnote)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("使用系统默认应用打开文件")

            Spacer()
        }
    }

    private var timeLabel: String {
        DateFormatting.format(content.timestamp, pattern: "M-d HH:mm:ss")
    }

    @ViewBuilder
    private func fileView(_ file: StatusModel.DetailContent.MemoryFile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if content.files.count > 1 {
                HStack(spacing: 6) {
                    Text(file.title)
                        .font(DesignTokens.Typography.footnoteSemibold)
                        .lineLimit(1)
                    GranularityTag(granularity: file.granularity)
                    Spacer(minLength: 0)
                }
            }

            if file.sections.isEmpty {
                Text("这份记忆没有分节内容。")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(file.sections.enumerated()), id: \.offset) { _, section in
                    SectionBlock(heading: section.heading, content: section.content)
                }
            }
        }
    }
}

// MARK: - 通用详情与分节卡片

/// 一行「标签 值」。
struct DetailLine: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.tertiary)
                .frame(width: 32, alignment: .leading)
            Text(value)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

/// 粒度标签（10min / 6h）。
struct GranularityTag: View {
    let granularity: String

    var body: some View {
        Text(granularity)
            .font(DesignTokens.Typography.captionSemibold)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            .foregroundStyle(.secondary)
    }
}

/// 一个小节：标题 + 正文（列表项与段落分开渲染）。
struct SectionBlock: View {
    let heading: String
    let content: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(heading)
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.primary)

            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    if line.hasPrefix("- ") {
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(.tertiary)
                            inlineText(String(line.dropFirst(2)))
                        }
                    } else {
                        inlineText(line)
                    }
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func inlineText(_ raw: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed).font(DesignTokens.Typography.footnote)
        }
        return Text(raw).font(DesignTokens.Typography.footnote)
    }
}

// MARK: - 时间线摘要手动编辑页

private struct SummaryBodyEditor: NSViewRepresentable {
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String

        init(_ text: Binding<String>) {
            _text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            text = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let editor = scroll.documentView as? NSTextView {
            editor.isRichText = false
            editor.allowsUndo = true
            editor.font = .systemFont(ofSize: 12)
            editor.textContainerInset = NSSize(width: 2, height: 4)
            editor.string = text
            editor.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // 面板定时刷新时重设 string 会重置选区，也会打断输入法组词。
        guard let editor = scroll.documentView as? NSTextView,
              !editor.hasMarkedText(),
              editor.string != text else {
            return
        }
        editor.string = text
    }
}

/// 编辑单条时间线活动摘要或离开时段备注的标题与内容覆盖层。
struct SummaryEditPane: View {
    @ObservedObject var model: StatusModel

    private static let awayPresets = ["吃饭", "开会", "午休", "外出", "休息"]
    private static let systemAwaySummaries: Set<String> = [
        "锁屏或休眠",
        "长时间无操作，未锁屏",
        "长时间无操作、锁屏或休眠",
    ]

    var body: some View {
        let isAway = model.editingSummary?.isAway == true
        PanelPage(
            title: isAway ? "编辑离开时段" : "编辑摘要",
            backHelp: "返回时间线",
            onBack: { model.editingSummary = nil }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("标题")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                TextField(isAway ? "例如：吃饭、开会、午休" : "摘要标题", text: $model.editedTitle)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("summary-edit-title")
                if isAway {
                    HStack(spacing: DesignTokens.Spacing.sm6) {
                        ForEach(Self.awayPresets, id: \.self) { preset in
                            Button(preset) {
                                model.editedTitle = preset
                                let trimmed = model.editedSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                                if Self.systemAwaySummaries.contains(trimmed) {
                                    model.editedSummary = ""
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("away-preset-\(preset)")
                        }
                    }
                }
                Text(isAway ? "补充说明（可选）" : "内容")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                SummaryBodyEditor(text: $model.editedSummary)
                    .frame(minHeight: 120, maxHeight: .infinity)
                    .padding(4)
                    .background(Color.primary.opacity(0.035))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("summary-edit-body")
                Text(isAway ? "离开说明单独保存，不修改原始 away.json 与事件记录。" : "手动修改单独保存，可恢复自动摘要。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                if let error = model.editError {
                    Text(error)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    if model.editingSummary?.manualEdit == true {
                        Button(isAway ? "恢复默认记录" : "恢复自动摘要") { model.saveSummaryEdit(restore: true) }
                            .accessibilityIdentifier("summary-edit-restore")
                    }
                    Spacer()
                    Button("取消") { model.editingSummary = nil }
                    Button("保存") { model.saveSummaryEdit() }
                        .buttonStyle(.borderedProminent)
                        .frame(minWidth: 56)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("summary-edit-save")
                }
                .controlSize(.small)
            }
            .padding(14)
        }
    }
}
