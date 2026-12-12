import Charts
import SwiftUI

// [T-usage-step2] The usage page, built on the shared aggregation layer
// (UsageAggregator / UsageReport in ChatStore+UsageStats.swift, which runs the
// 44 shared vectors). Every number on screen comes from that report, so iOS
// and Android count the same way (src/shared/usage/USAGE_METRICS_SPEC.md):
// total = input + cache read + cache write + output; the cache hit rate only
// over rows that report a cache ("—" otherwise); ranges end at tomorrow 00:00.

// MARK: - ViewModel

@MainActor
final class UsageStatsViewModel: ObservableObject {
    /// Remembered per device (design §5.1, §3.3): range, dimension, exact ids.
    @Published var range: UsageRange {
        didSet { UserDefaults.standard.set(range.rawValue, forKey: Self.rangeKey); reload() }
    }
    @Published var groupBy: UsageGroupBy {
        didSet { UserDefaults.standard.set(groupBy.rawValue, forKey: Self.groupByKey); reload() }
    }
    @Published var exactModelIds: Bool {
        didSet { UserDefaults.standard.set(exactModelIds, forKey: Self.exactKey); reload() }
    }

    @Published private(set) var report: UsageReport?
    /// False when no stored row counts in ANY range (the first-run empty state).
    @Published private(set) var hasAnyUsage = true
    @Published private(set) var isLoading = false

    private static let rangeKey = "usageStats.range"
    private static let groupByKey = "usageStats.groupBy"
    private static let exactKey = "usageStats.exactModelIds"
    private var loadTask: Task<Void, Never>?

    init() {
        let d = UserDefaults.standard
        range = d.string(forKey: Self.rangeKey).flatMap(UsageRange.init(rawValue:)) ?? .last7Days
        groupBy = d.string(forKey: Self.groupByKey).flatMap(UsageGroupBy.init(rawValue:)) ?? .provider
        exactModelIds = d.bool(forKey: Self.exactKey)
    }

    func reload() {
        loadTask?.cancel()
        loadTask = Task { await load() }
    }

    /// The pure report, computed on a background thread.
    nonisolated static func aggregate(_ rows: [UsageRow], _ query: UsageQuery) async -> UsageReport {
        await Task.detached(priority: .userInitiated) {
            UsageAggregator.report(rows: rows, query: query)
        }.value
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        var query = UsageQuery(range: range, timeZone: .current, now: Date())
        query.groupBy = groupBy
        query.exactModelId = exactModelIds
        query.firstWeekday = Calendar.current.firstWeekday
        query.loadLiveProviders()
        // [T-usage-page-perf] Only the rows the range can contain are read
        // (inside the ChatStore actor, briefly); parsing and aggregating them
        // runs off that actor, so a running agent's message writes and sync
        // marking no longer queue behind a big history on every range switch.
        let rows = await ChatStore.shared.fetchUsageRows(since: UsageAggregator.boundedRangeStart(query))
        guard !Task.isCancelled else { return }
        let result = await Self.aggregate(rows, query)
        guard !Task.isCancelled else { return }
        // The first-run empty state needs to know whether ANY range has a
        // counted row; ALL answers that directly (no counted row → no range).
        var any = result.range != nil && (result.activeDays > 0 || result.totals.total > 0)
        if range == .all {
            any = result.range != nil
        } else if !any {
            var all = query
            all.range = .all
            let allRows = await ChatStore.shared.fetchUsageRows()
            guard !Task.isCancelled else { return }
            any = await Self.aggregate(allRows, all).range != nil
        }
        guard !Task.isCancelled else { return }
        report = result
        hasAnyUsage = any
    }
}

// MARK: - Formatting

enum UsageFormat {
    /// "850", "12.4k", "3.1M", "1.2B" — one format for every number on the page.
    static func tokens(_ n: Int64) -> String {
        let v = Double(n)
        switch n {
        case 1_000_000_000...: return String(format: "%.1fB", v / 1_000_000_000)
        case 1_000_000...: return String(format: "%.1fM", v / 1_000_000)
        case 1_000...:
            let k = v / 1_000
            return k.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(k))k" : String(format: "%.1fk", k)
        default: return "\(n)"
        }
    }

    static func percent(_ x: Double) -> String {
        x.formatted(.percent.precision(.fractionLength(0...1)))
    }

    static func bucketLabel(_ start: Date, granularity: String?) -> String {
        switch granularity {
        case "hour": return start.formatted(.dateTime.hour())
        case "month": return start.formatted(.dateTime.year().month(.abbreviated))
        case "week": return start.formatted(.dateTime.month(.abbreviated).day())
        default: return start.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    static func providerName(_ key: String) -> String {
        if key == "unknown" { return AppLocalized("Unknown") }
        return ProviderType(rawValue: key)?.displayName ?? key
    }
}

// MARK: - View

struct UsageStatsView: View {
    @StateObject private var vm = UsageStatsViewModel()
    @State private var selectedBucket: Date?
    @State private var showAllGroups = false

    var body: some View {
        List {
            Section {
                Picker("Range", selection: $vm.range) {
                    Text("Today").tag(UsageRange.today)
                    Text("7 Days").tag(UsageRange.last7Days)
                    Text("30 Days").tag(UsageRange.last30Days)
                    Text("All").tag(UsageRange.all)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            if !vm.hasAnyUsage {
                Section {
                    Text("No usage data yet. Start a conversation to see token statistics here.")
                        .foregroundStyle(.secondary)
                }
            } else if let report = vm.report {
                if report.totals.total == 0 && report.activeDays == 0 {
                    Section {
                        Text("No usage in this period")
                            .foregroundStyle(.secondary)
                        Button("Show all time") { vm.range = .all }
                    }
                } else {
                    overviewSection(report)
                    trendSection(report)
                    groupsSection(report)
                }
                notesSection(report)
            }
        }
        .navigationTitle("Usage")
        .overlay(alignment: .top) {
            if vm.isLoading && vm.report != nil {
                ProgressView().progressViewStyle(.linear).padding(.horizontal)
            }
        }
        .task { await vm.load() }
        .onChange(of: vm.range) { _ in selectedBucket = nil; showAllGroups = false }
        .onChange(of: vm.groupBy) { _ in showAllGroups = false }
        // Today's range ends at local midnight: a new day, or a new time zone,
        // moves every bucket (design §7.4).
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in vm.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in vm.reload() }
    }

    // MARK: Overview

    @ViewBuilder
    private func overviewSection(_ r: UsageReport) -> some View {
        let t = r.totals
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("Total tokens")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(UsageFormat.tokens(t.total))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("Non-cached \(UsageFormat.tokens(t.nonCached))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    if let avg = r.dailyAvg {
                        Text("Daily avg \(UsageFormat.tokens(Int64(avg.rounded())))")
                    }
                    Text("Active days \(r.activeDays)/\(r.calendarDays)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)

            breakdownBar(t)

            // Cache hit rate over cache-reporting rows only; hidden below a 5%
            // basis (design §2.3), and "—" when no row reports a cache.
            let rate = (t.cacheBasis ?? 0) >= 0.05 ? t.hitRate : nil
            LabeledContent {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(rate.map(UsageFormat.percent) ?? "—").monospacedDigit()
                    if rate != nil, let basis = t.cacheBasis, basis < 0.995 {
                        Text("Based on \(UsageFormat.percent(basis)) of input")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } label: {
                Text("Cache Hit Rate")
            }
        }
    }

    private func breakdownBar(_ t: UsageReport.Totals) -> some View {
        let parts: [(LocalizedStringKey, Int64, Color)] = [
            ("Input", t.input, .blue),
            ("Cache Write", t.cacheWrite, .orange),
            ("Cache Read", t.cacheRead, .blue.opacity(0.35)),
            ("Output", t.output, .green),
        ]
        let total = max(Double(t.total), 1)
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 1) {
                    ForEach(parts.indices, id: \.self) { i in
                        if parts[i].1 > 0 {
                            parts[i].2.frame(width: max(2, geo.size.width * Double(parts[i].1) / total))
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 10)
            // Legend with values: the split never depends on color alone.
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                ForEach(parts.indices, id: \.self) { i in
                    HStack(spacing: 6) {
                        Circle().fill(parts[i].2).frame(width: 8, height: 8)
                        Text(parts[i].0)
                        Spacer(minLength: 4)
                        Text(UsageFormat.tokens(parts[i].1)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Trend

    @ViewBuilder
    private func trendSection(_ r: UsageReport) -> some View {
        let unit: Calendar.Component = {
            switch r.granularity {
            case "hour": return .hour
            case "week": return .weekOfYear
            case "month": return .month
            default: return .day
            }
        }()
        let selected = selectedBucket.flatMap { s in r.series.first { $0.start == s } }
        let peak = r.series.max { $0.total < $1.total }
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    if let selected {
                        Text("\(UsageFormat.bucketLabel(selected.start, granularity: r.granularity)) · \(UsageFormat.tokens(selected.total))")
                    } else {
                        Text(verbatim: " ")
                    }
                }
                .font(.caption.weight(.semibold))
                .monospacedDigit()

                Chart(r.series, id: \.start) { b in
                    BarMark(x: .value("Time", b.start, unit: unit),
                            y: .value("Tokens", b.total))
                        .foregroundStyle(b.start == selectedBucket ? Color.accentColor : Color.accentColor.opacity(0.55))
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let v = value.as(Int64.self) { Text(UsageFormat.tokens(v)) }
                        }
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(SpatialTapGesture().onEnded { tap in
                                let x = tap.location.x - geo[proxy.plotAreaFrame].origin.x
                                guard let date: Date = proxy.value(atX: x) else { return }
                                // The bucket holding the tapped date; tap it again to clear.
                                let hit = r.series.last { $0.start <= date }?.start
                                selectedBucket = hit == selectedBucket ? nil : hit
                            })
                    }
                }
                .frame(height: 180)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Usage trend"))
                .accessibilityValue(Text(peak.map {
                    AppLocalized("Total \(UsageFormat.tokens(r.totals.total)), highest \(UsageFormat.tokens($0.total)) on \(UsageFormat.bucketLabel($0.start, granularity: r.granularity))")
                } ?? UsageFormat.tokens(r.totals.total)))
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: Groups

    @ViewBuilder
    private func groupsSection(_ r: UsageReport) -> some View {
        let shown = showAllGroups ? r.groups : Array(r.groups.prefix(8))
        let hidden = r.groups.count - shown.count
        Section {
            Picker("Group by", selection: $vm.groupBy) {
                Text("By provider").tag(UsageGroupBy.provider)
                Text("By model").tag(UsageGroupBy.model)
            }
            .pickerStyle(.segmented)
            if vm.groupBy == .model {
                Toggle("Exact model IDs", isOn: $vm.exactModelIds)
            }
            ForEach(shown, id: \.key) { g in
                groupRow(g, total: r.totals.total)
            }
            if hidden > 0 {
                Button("Other (\(hidden))") { showAllGroups = true }
            }
        }
    }

    private func groupLabel(_ g: UsageGroup) -> String {
        if vm.groupBy == .provider { return UsageFormat.providerName(g.key) }
        return g.label ?? AppLocalized("Model unknown")
    }

    private func childLabel(_ c: UsageGroup) -> String {
        if vm.groupBy == .model { return UsageFormat.providerName(c.key) }
        switch c.key {
        case "removed": return AppLocalized("Removed instances")
        case "unrecorded": return AppLocalized("Instance not recorded")
        default: return c.label ?? c.key
        }
    }

    @ViewBuilder
    private func groupRow(_ g: UsageGroup, total: Int64) -> some View {
        let share = total > 0 ? Double(g.total) / Double(total) : 0
        let rawIds = vm.groupBy == .model && !vm.exactModelIds ? (g.rawIds ?? []) : []
        let label = VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(groupLabel(g)).lineLimit(1)
                Spacer()
                Text(UsageFormat.tokens(g.total)).monospacedDigit()
                Text(UsageFormat.percent(share))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            ProgressView(value: share).tint(.accentColor)
        }
        if g.children.isEmpty && rawIds.count <= 1 && g.hitRate == nil {
            label
        } else {
            DisclosureGroup {
                if let rate = g.hitRate {
                    LabeledContent("Cache Hit Rate", value: UsageFormat.percent(rate))
                }
                ForEach(g.children, id: \.key) { c in
                    LabeledContent(childLabel(c), value: UsageFormat.tokens(c.total))
                }
                if rawIds.count > 1 || (rawIds.count == 1 && rawIds[0] != g.label) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Raw model IDs").font(.caption).foregroundStyle(.secondary)
                        ForEach(rawIds, id: \.self) { id in
                            Text(verbatim: id).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            } label: {
                label
            }
        }
    }

    // MARK: Notes

    @ViewBuilder
    private func notesSection(_ r: UsageReport) -> some View {
        Section {
            if r.legacyTurnFinalRows > 0 {
                Label("Older iOS records count only the final reply of each turn, so usage from before this update reads low.",
                      systemImage: "info.circle")
            }
            Text("Based on chats you still have; deleted chats are not counted.")
            Text("Excludes background calls such as titles and compaction.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
