import AppKit
import ComputerHistoryCore
import SwiftUI

/// 总结用量与费用面板：支持时段/任务/主备筛选、按日分组折叠以及逐次请求详情查看。
struct ModelUsagePane: View {
    @ObservedObject var model: StatusModel
    private var filter: ModelRequestFilter { model.usageFilter }

    var body: some View {
        PanelPage(
            title: model.requestDetail == nil ? "总结用量与费用" : "请求详情",
            backHelp: model.requestDetail == nil ? "返回主面板" : "返回用量列表",
            backIdentifier: "usage-back",
            onBack: {
                if model.requestDetail != nil {
                    model.requestDetail = nil
                } else {
                    model.closeUsage()
                }
            },
            trailing: {
                Button {
                    model.refreshSlow()
                    if let detail = model.requestDetail {
                        model.openRequest(detail)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(DesignTokens.Typography.footnoteMedium)
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("刷新用量记录")
            }
        ) {
            ZStack(alignment: .topLeading) {
                // 保留列表及其滚动控件，详情返回时继续使用原来的浏览位置。
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("时段", selection: $model.usageFilter.period) {
                            ForEach(ModelRequestFilter.Period.allCases, id: \.self) {
                                Text($0.rawValue).tag($0)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack(spacing: 12) {
                            Picker("任务", selection: $model.usageFilter.task) {
                                Text("全部任务").tag("")
                                Text("十分钟记忆").tag("10min")
                                Text("活动整理").tag("narrative")
                                Text("活动归属").tag("narrative-grouping")
                                Text("日报").tag("daily")
                                Text("周报").tag("weekly")
                            }
                            Picker("来源", selection: $model.usageFilter.source) {
                                ForEach(ModelRequestFilter.Source.allCases, id: \.self) {
                                    Text($0.rawValue).tag($0)
                                }
                            }
                        }
                        .font(DesignTokens.Typography.footnote)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)

                    Divider().opacity(0.4)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if model.usageLoaded {
                                totals(filter.period.rawValue, records: filteredRequests)
                                Text("仅统计模型请求，包含补齐、重试和降级；本地整理不产生请求。费用按请求时的单价估算。")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(.secondary)
                                if filteredRequests.isEmpty {
                                    Text("这个范围内暂无请求")
                                        .font(DesignTokens.Typography.body)
                                        .foregroundStyle(.secondary)
                                        .padding(.vertical, 16)
                                }
                            }
                            if let error = model.requestError {
                                Text(error).foregroundStyle(.red)
                            }
                            ForEach(requestDays, id: \.self) { day in
                                Text(day)
                                    .font(DesignTokens.Typography.footnoteSemibold)
                                    .foregroundStyle(.secondary)
                                ForEach(tasks(on: day), id: \.self) { task in
                                    ModelRequestGroup(
                                        records: requests(on: day, task: task),
                                        groupID: day + "-" + task,
                                        model: model
                                    )
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                    }
                    .overlay {
                        if !model.usageLoaded {
                            ProgressView("正在加载用量").controlSize(.small)
                        }
                    }
                }
                .opacity(model.requestDetail == nil ? 1 : 0)
                .allowsHitTesting(model.requestDetail == nil)
                .accessibilityHidden(model.requestDetail != nil)

                if let request = model.requestDetail {
                    ScrollView {
                        requestBody(request)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .id(request.id)
                }
            }
            .font(DesignTokens.Typography.footnote)
        }
    }

    private var filteredRequests: [ModelRequest] { filter.apply(model.modelRequests) }

    private func day(_ date: Date) -> String {
        DateFormatting.day(date)
    }

    private var requestDays: [String] {
        Set(filteredRequests.map { day($0.startedAt) }).sorted(by: >)
    }

    private func tasks(on date: String) -> [String] {
        var seen = Set<String>()
        return filteredRequests
            .filter { day($0.startedAt) == date }
            .compactMap { seen.insert($0.task).inserted ? $0.task : nil }
    }

    private func requests(on date: String, task: String) -> [ModelRequest] {
        filteredRequests.filter { day($0.startedAt) == date && $0.task == task }
    }

    private func totals(_ title: String, records: [ModelRequest]) -> some View {
        let costs = records.reduce(into: [String: Double]()) { values, record in
            if let price = record.pricing, let cost = record.estimatedCost {
                values[price.currency, default: 0] += cost
            }
        }
        let input = records.compactMap(\.usage).reduce(0) { $0 + $1.promptTokens }
        let output = records.compactMap(\.usage).reduce(0) { $0 + $1.completionTokens }
        let unknown = records.filter { $0.usage == nil || $0.estimatedCost == nil }.count
        let costSummary = costs.isEmpty
            ? "—"
            : costs.keys.sorted().map { "\($0) " + String(format: "%.4f", costs[$0] ?? 0) }.joined(separator: " / ")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title + " · 估算总花费")
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(.secondary)
                    Text(costSummary)
                        .font(DesignTokens.Typography.roundedTotal)
                        .foregroundStyle(.primary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(records.count) 次请求")
                        .font(DesignTokens.Typography.footnoteSemibold)
                        .foregroundStyle(.primary)
                    Text("入 \(input) · 出 \(output) token")
                        .font(DesignTokens.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                }
            }

            if unknown > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "info.circle")
                        .font(DesignTokens.Typography.caption)
                    Text("\(unknown) 次请求用量或费用未知，未计入对应合计")
                        .font(DesignTokens.Typography.caption)
                }
                .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                )
        )
    }

    private func requestBody(_ request: ModelRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(request.taskLabel + " · " + request.statusLabel)
                    .font(DesignTokens.Typography.bodySemibold)
                Text(request.model)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(request.startedAt, format: .dateTime.month().day().hour().minute())
                    Spacer()
                    Text(request.costLabel)
                    if let duration = request.durationSeconds {
                        Text(String(format: "%.1f 秒", duration))
                    }
                }
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
            }
            if let error = request.error {
                textBlock("错误", error)
            }
            if let redacted = request.redactedCount, redacted > 0 {
                Label("本次请求已在本地脱敏 \(redacted) 处敏感片段", systemImage: "lock.shield")
                    .font(DesignTokens.Typography.captionMedium)
                    .foregroundStyle(.secondary)
            }
            textBlock("模型输出", request.output ?? "尚无输出")
            if let tokens = request.outputTokenBudget {
                Text("本次输出额度：\(tokens) token")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let parent = request.retryOf,
               let previous = model.modelRequests.first(where: { $0.id == parent }) {
                Button("查看加长重试前的请求") { model.openRequest(previous) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
            ForEach(model.modelRequests.filter { $0.retryOf == request.id }) { retry in
                Button("查看加长重试结果") { model.openRequest(retry) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
            if let parent = request.fallbackOf,
               let primary = model.modelRequests.first(where: { $0.id == parent }) {
                Button("查看失败的主模型请求") { model.openRequest(primary) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
            ForEach(model.modelRequests.filter { $0.fallbackOf == request.id }) { fallback in
                Button("查看降级结果 · " + fallback.model) { model.openRequest(fallback) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
            if let usage = request.usage {
                VStack(alignment: .leading, spacing: 4) {
                    Text("输入 \(usage.promptTokens) · 输出 \(usage.completionTokens) token")
                    HStack {
                        if let cached = usage.cachedPromptTokens {
                            Text("缓存命中 \(cached)")
                        }
                        Text("思考 \(usage.reasoningTokens)")
                    }
                }
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("服务未返回用量")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Divider().opacity(0.4)
            if !request.sources.isEmpty {
                RequestDisclosure(title: "原始来源", text: request.sources.joined(separator: "\n"))
            }
            RequestDisclosure(title: "系统提示词", text: request.system)
            RequestDisclosure(title: "原始输入", text: request.input)
            RequestDisclosure(title: "服务地址", text: request.endpoint)
        }
        .font(DesignTokens.Typography.footnote)
        .id(request.id)
    }

    private func textBlock(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(DesignTokens.Typography.footnoteSemibold)
                Spacer()
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .buttonStyle(.plain)
                .font(.caption)
            }
            Text(text)
                .font(DesignTokens.Typography.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(6)
        }
    }
}

extension ModelRequest {
    var statusColor: Color {
        switch status {
        case "success": return .green
        case "running": return .orange
        case "empty", "truncated": return .yellow
        default: return .red
        }
    }
}

/// 按日期与任务类型归组的模型请求折叠卡片。
struct ModelRequestGroup: View {
    let records: [ModelRequest]
    let groupID: String
    @ObservedObject var model: StatusModel

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if model.expandedRequestGroups.contains(groupID) {
                        model.expandedRequestGroups.remove(groupID)
                    } else {
                        model.expandedRequestGroups.insert(groupID)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.expandedRequestGroups.contains(groupID) ? "chevron.down" : "chevron.right")
                        .font(DesignTokens.Typography.disclosureChevron)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(taskLabel)
                        .font(DesignTokens.Typography.footnoteSemibold)
                    Spacer()
                    Text("\(records.count) 次")
                        .font(DesignTokens.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("usage-group-" + groupID)

            if model.expandedRequestGroups.contains(groupID) {
                LazyVStack(spacing: 6) {
                    ForEach(records) { request in
                        requestRow(request)
                    }
                }
                .padding([.horizontal, .bottom], 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.025))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
                )
        )
    }

    private func requestRow(_ request: ModelRequest) -> some View {
        let badgeText = request.retryOf != nil
            ? "加长重试"
            : (request.fallbackOf != nil ? "降级" : "主模型")
        return Button {
            model.openRequest(request)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(badgeText)
                        .font(DesignTokens.Typography.captionSemibold)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.12))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    Text(request.model)
                        .font(DesignTokens.Typography.footnoteMedium)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    Text(request.costLabel)
                        .font(DesignTokens.Typography.monoFootnoteMedium)
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(request.statusColor)
                        .frame(width: 5, height: 5)
                    Text(request.statusLabel)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(request.startedAt, style: .time)
                        .font(DesignTokens.Typography.monoCaption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if let usage = request.usage {
                        Text("入 \(usage.promptTokens) / 出 \(usage.completionTokens)")
                            .font(DesignTokens.Typography.monoSub)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("用量未知")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.04), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("usage-request-" + request.id)
    }

    private var taskLabel: String {
        records.first.map { ModelRequest.label(forTask: $0.task) } ?? "请求"
    }
}

/// 请求详情中的可折叠长文本区（整行标题可点击展开，内置一键复制）。
struct RequestDisclosure: View {
    let title: String
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(DesignTokens.Typography.disclosureChevron)
                        .frame(width: 10)
                    Text(title)
                        .font(DesignTokens.Typography.footnoteSemibold)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? "已展开" : "已收起")

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Spacer()
                        Button("复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                        .buttonStyle(.plain)
                        .font(DesignTokens.Typography.caption)
                    }
                    Text(text)
                        .font(DesignTokens.Typography.footnote)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.top, 6)
            }
        }
    }
}
