import SwiftUI

// MARK: - History View

struct BrowserHistoryView: View {
    @ObservedObject var historyStore: BrowserHistoryStore
    var onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            Group {
                if historyStore.entries.isEmpty {
                    emptyState
                } else {
                    historyList
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !historyStore.entries.isEmpty {
                        Button("Clear", role: .destructive) {
                            showClearConfirm = true
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Clear Browsing History?", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("Clear All History", role: .destructive) {
                    historyStore.clearAll()
                }
            } message: {
                Text("This will remove all browsing history from the past 7 days.")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("No History")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Pages you visit will appear here for 7 days.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }

    private var historyList: some View {
        List {
            ForEach(historyStore.groupedByDay, id: \.date) { group in
                Section {
                    ForEach(group.entries) { entry in
                        Button {
                            onSelect(entry.url)
                            dismiss()
                        } label: {
                            historyRow(entry)
                        }
                    }
                } header: {
                    Text(dayLabel(group.date))
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func historyRow(_ entry: BrowserHistoryEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title.isEmpty ? entry.domain : entry.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color(UIColor.label))
                    .lineLimit(1)

                Text(entry.url)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(timeLabel(entry.timestamp))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func dayLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d"
        return formatter.string(from: date)
    }

    private func timeLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
