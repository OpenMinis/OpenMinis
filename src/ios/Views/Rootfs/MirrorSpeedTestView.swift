//
//  MirrorSpeedTestView.swift
//  MinisApp
//
//  Auto-detect fastest mirrors for Alpine APK, Python pip, and Node.js npm.
//

import SwiftUI

// MARK: - Views

/// Section content to embed in RootfsManagementView.
struct MirrorsSectionView: View {
    @ObservedObject private var vm = MirrorSpeedTestViewModel.shared

    var body: some View {
        Section(AppLocalized("Mirrors")) {
            Button {
                vm.runAllTests()
            } label: {
                Label {
                    Text(AppLocalized("Detect Fast Mirrors"))
                } icon: {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.white)
                        .frame(width: 21, height: 21)
                        .background(.orange, in: Circle())
                }
            }
            .disabled(vm.isTesting)

            if vm.isTesting {
                ProgressView(value: vm.testProgress)
                    .animation(.default, value: vm.testProgress)
            }

            ForEach(MirrorCategory.allCases) { category in
                NavigationLink {
                    MirrorCategoryDetailView(category: category)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: category.systemImage)
                            .font(.system(size: 9))
                            .foregroundStyle(.white)
                            .frame(width: 21, height: 21)
                            .background(category.iconColor, in: Circle())
                        Text(category.displayName)
                        Spacer()
                        if vm.isActive(for: category),
                           let selected = vm.selectedMirror(for: category) {
                            Text(selected.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let fastest = vm.fastestResult(for: category) {
                            latencyBadge(fastest.latencyMs)
                        }
                    }
                }
            }
        }
    }

    private func latencyBadge(_ ms: Int?) -> some View {
        Group {
            if let ms {
                Text("\(ms)ms")
                    .font(.caption.monospaced())
                    .foregroundStyle(ms < 200 ? .green : ms < 500 ? .orange : .red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((ms < 200 ? Color.green : ms < 500 ? Color.orange : Color.red).opacity(0.12))
                    .clipShape(Capsule())
            }
        }
    }
}

/// Detail view for a single mirror category — shows all test results, allows selection.
struct MirrorCategoryDetailView: View {
    let category: MirrorCategory
    @ObservedObject private var vm = MirrorSpeedTestViewModel.shared

    private var sortedResults: [MirrorTestResult] {
        vm.results[category] ?? []
    }

    var body: some View {
        List {
            Section(AppLocalized("Current")) {
                Toggle(AppLocalized("Use Mirror"), isOn: Binding(
                    get: { vm.useCustomMirror[category] == true },
                    set: { vm.setUseCustom($0, for: category) }
                ))
                .disabled(vm.selectedMirrorId[category] == nil)

                if vm.isActive(for: category), let mirror = vm.selectedMirror(for: category) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mirror.name).font(.body.weight(.medium))
                        Text(mirror.baseURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(AppLocalized("Official (default)"))
                        .foregroundStyle(.secondary)
                }
            }

            Section(sortedResults.isEmpty ? AppLocalized("Mirrors") : AppLocalized("Speed Test Results")) {
                if sortedResults.isEmpty {
                    // Show all mirrors for this category (no test results yet)
                    ForEach(MirrorEntry.mirrors(for: category), id: \.id) { mirror in
                        Button {
                            vm.selectMirror(mirror)
                        } label: {
                            mirrorRowStatic(mirror)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(sortedResults) { result in
                        Button {
                            vm.selectMirror(result.mirror)
                        } label: {
                            mirrorRow(result)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Button {
                    vm.runTest(for: category)
                } label: {
                    Label {
                        Text(AppLocalized("Test Speed"))
                    } icon: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.white)
                            .frame(width: 21, height: 21)
                            .background(.orange, in: Circle())
                    }
                }
                .disabled(vm.isTesting)

                if vm.isTesting {
                    ProgressView(value: vm.testProgress)
                }
            }
        }
        .navigationTitle(category.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func mirrorRowStatic(_ mirror: MirrorEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: vm.selectedMirrorId[category] == mirror.id ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(vm.selectedMirrorId[category] == mirror.id ? .blue : .secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(mirror.name)
                        .font(.body)
                    if mirror.isOfficial {
                        Text(AppLocalized("Official"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    Text(mirror.region)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(mirror.baseURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()
        }
        .contentShape(Rectangle())
    }

    private func mirrorRow(_ result: MirrorTestResult) -> some View {
        HStack(spacing: 10) {
            Image(systemName: vm.selectedMirrorId[category] == result.mirror.id ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(vm.selectedMirrorId[category] == result.mirror.id ? .blue : .secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(result.mirror.name)
                        .font(.body)
                    if result.mirror.isOfficial {
                        Text(AppLocalized("Official"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    Text(result.mirror.region)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(result.mirror.baseURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if let ms = result.latencyMs {
                Text("\(ms)ms")
                    .font(.caption.monospaced())
                    .foregroundStyle(ms < 200 ? .green : ms < 500 ? .orange : .red)
            } else {
                Text(AppLocalized("Timeout"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}
