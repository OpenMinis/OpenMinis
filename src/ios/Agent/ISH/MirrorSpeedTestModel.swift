import SwiftUI

// MARK: - ViewModel

private let logger = AppLogger(category: "MirrorSpeedTest")

@MainActor
final class MirrorSpeedTestViewModel: ObservableObject {
    static let shared = MirrorSpeedTestViewModel()

    // In-memory test results (not persisted)
    @Published var results: [MirrorCategory: [MirrorTestResult]] = [:]
    @Published var isTesting = false
    @Published var testProgress: Double = 0

    // Persisted selections
    @Published var selectedMirrorId: [MirrorCategory: String] = [:]   // category → mirror.id
    @Published var useCustomMirror: [MirrorCategory: Bool] = [:]      // category → enabled

    private var testTask: Task<Void, Never>?

    private init() {
        loadPersistedSelections()
    }

    // MARK: - Persistence

    private func loadPersistedSelections() {
        let ud = UserDefaults.standard
        for cat in MirrorCategory.allCases {
            if let url = ud.string(forKey: "mirror.selected.\(cat.rawValue)"),
               let entry = MirrorEntry.find(baseURL: url) {
                selectedMirrorId[cat] = entry.id
            }
            useCustomMirror[cat] = ud.bool(forKey: "mirror.useCustom.\(cat.rawValue)")
        }
    }

    private func persistSelection(for category: MirrorCategory) {
        let ud = UserDefaults.standard
        if let mirrorId = selectedMirrorId[category],
           let entry = MirrorEntry.allMirrors.first(where: { $0.id == mirrorId }) {
            ud.set(entry.baseURL, forKey: "mirror.selected.\(category.rawValue)")
        }
        ud.set(useCustomMirror[category] == true, forKey: "mirror.useCustom.\(category.rawValue)")
    }

    // MARK: - Auto-Detect on First Use

    /// Run mirror speed test once after a fresh rootfs install, pick the fastest, and apply.
    /// Triggers when `rootfs.freshInstall` flag is set (by RootfsManager.installIfNeeded).
    /// Safe to call multiple times — only fires once per fresh install.
    func autoDetectOnceIfNeeded() {
        let ud = UserDefaults.standard
        guard ud.bool(forKey: "rootfs.freshInstall") else { return }
        ud.removeObject(forKey: "rootfs.freshInstall")
        logger.info("Fresh rootfs detected — running auto mirror detection")

        Task {
            // Reuse the normal test flow
            await runAllTestsAndWait()

            // Enable custom mirror and apply for every category that got a successful result
            for cat in MirrorCategory.allCases {
                guard let fastest = results[cat]?.first(where: { $0.isSuccess }),
                      !fastest.mirror.isOfficial else { continue }
                // Only apply if the fastest is NOT the official — otherwise no benefit
                selectedMirrorId[cat] = fastest.mirror.id
                useCustomMirror[cat] = true
                persistSelection(for: cat)
                applyMirror(for: cat)
            }
            logger.info("Auto mirror detection applied")
        }
    }

    /// Run all tests and wait for completion (used by autoDetect).
    private func runAllTestsAndWait() async {
        await withCheckedContinuation { continuation in
            runAllTests()
            // Observe isTesting to know when done
            Task {
                // Wait for the test task to finish
                await testTask?.value
                continuation.resume()
            }
        }
    }

    // MARK: - Speed Test

    func runAllTests() {
        testTask?.cancel()
        testTask = Task {
            isTesting = true
            testProgress = 0
            results = [:]

            let allMirrors = MirrorEntry.allMirrors
            let total = allMirrors.count
            var completed = 0
            var categoryResults: [MirrorCategory: [MirrorTestResult]] = [:]

            await withTaskGroup(of: MirrorTestResult.self) { group in
                for mirror in allMirrors {
                    group.addTask { [weak self] in
                        await self?.testMirror(mirror) ?? MirrorTestResult(mirror: mirror, latencyMs: nil, error: "Cancelled")
                    }
                }
                for await result in group {
                    guard !Task.isCancelled else { break }
                    completed += 1
                    categoryResults[result.mirror.category, default: []].append(result)
                    testProgress = Double(completed) / Double(total)
                }
            }

            guard !Task.isCancelled else {
                isTesting = false
                return
            }

            // Sort: successful by latency, then failed at end
            for (cat, list) in categoryResults {
                categoryResults[cat] = list.sorted {
                    switch ($0.latencyMs, $1.latencyMs) {
                    case let (a?, b?): return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return false
                    }
                }
            }

            results = categoryResults

            // Auto-select fastest for categories without prior selection
            for cat in MirrorCategory.allCases {
                if selectedMirrorId[cat] == nil,
                   let fastest = categoryResults[cat]?.first(where: { $0.isSuccess }) {
                    selectedMirrorId[cat] = fastest.mirror.id
                    persistSelection(for: cat)
                }
            }

            isTesting = false
            logger.info("Mirror speed test complete: \(categoryResults.mapValues { $0.count })")
        }
    }

    func runTest(for category: MirrorCategory) {
        testTask?.cancel()
        testTask = Task {
            isTesting = true
            testProgress = 0

            let mirrors = MirrorEntry.mirrors(for: category)
            let total = mirrors.count
            var completed = 0
            var list: [MirrorTestResult] = []

            await withTaskGroup(of: MirrorTestResult.self) { group in
                for mirror in mirrors {
                    group.addTask { [weak self] in
                        await self?.testMirror(mirror) ?? MirrorTestResult(mirror: mirror, latencyMs: nil, error: "Cancelled")
                    }
                }
                for await result in group {
                    guard !Task.isCancelled else { break }
                    completed += 1
                    list.append(result)
                    testProgress = Double(completed) / Double(total)
                }
            }

            guard !Task.isCancelled else {
                isTesting = false
                return
            }

            list.sort {
                switch ($0.latencyMs, $1.latencyMs) {
                case let (a?, b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return false
                }
            }

            results[category] = list
            isTesting = false
        }
    }

    private nonisolated func testMirror(_ mirror: MirrorEntry) async -> MirrorTestResult {
        guard let url = URL(string: mirror.testURL) else {
            return MirrorTestResult(mirror: mirror, latencyMs: nil, error: "Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8

        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (_, response) = try await NetworkSessionFactory.plain().data(for: request)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            let ms = Int(elapsed * 1000)
            let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            if httpStatus >= 400 {
                return MirrorTestResult(mirror: mirror, latencyMs: nil, error: "HTTP \(httpStatus)")
            }
            return MirrorTestResult(mirror: mirror, latencyMs: ms, error: nil)
        } catch {
            return MirrorTestResult(mirror: mirror, latencyMs: nil, error: error.localizedDescription)
        }
    }

    // MARK: - Mirror Selection & Application

    func selectMirror(_ mirror: MirrorEntry) {
        selectedMirrorId[mirror.category] = mirror.id
        persistSelection(for: mirror.category)
    }

    func setUseCustom(_ enabled: Bool, for category: MirrorCategory) {
        useCustomMirror[category] = enabled
        persistSelection(for: category)
        if enabled {
            applyMirror(for: category)
        } else {
            restoreOfficial(for: category)
        }
    }

    /// Apply selected mirror to the rootfs config file. Backs up original as .bak first.
    func applyMirror(for category: MirrorCategory) {
        guard let mirrorId = selectedMirrorId[category],
              let mirror = MirrorEntry.allMirrors.first(where: { $0.id == mirrorId }) else { return }

        let dataPath = RootfsManager.shared.dataPath
        let configURL = dataPath.appendingPathComponent(category.configPath)
        let bakURL = dataPath.appendingPathComponent(category.configPath + ".bak")

        let fm = FileManager.default

        // Backup original if .bak doesn't exist yet
        if !fm.fileExists(atPath: bakURL.path), fm.fileExists(atPath: configURL.path) {
            do {
                try fm.copyItem(at: configURL, to: bakURL)
                logger.info("Backed up \(category.configPath) → .bak")
            } catch {
                logger.error("Failed to backup \(category.configPath): \(error)")
            }
        }

        // Write new config
        let content: String
        switch category {
        case .alpine:
            content = "\(mirror.baseURL)v3.21/main\n\(mirror.baseURL)v3.21/community\n"
        case .pip:
            let host = URL(string: mirror.baseURL)?.host ?? ""
            content = """
            [global]
            break-system-packages = true
            index-url = \(mirror.baseURL)
            trusted-host = \(host)

            """
        case .npm:
            content = "registry=\(mirror.baseURL)\n"
        }

        do {
            try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: configURL, atomically: true, encoding: .utf8)
            logger.info("Applied mirror \(mirror.name) to \(category.configPath)")
        } catch {
            logger.error("Failed to write \(category.configPath): \(error)")
        }
    }

    /// Restore original config from .bak file.
    func restoreOfficial(for category: MirrorCategory) {
        let dataPath = RootfsManager.shared.dataPath
        let configURL = dataPath.appendingPathComponent(category.configPath)
        let bakURL = dataPath.appendingPathComponent(category.configPath + ".bak")

        let fm = FileManager.default
        guard fm.fileExists(atPath: bakURL.path) else {
            logger.info("No .bak for \(category.configPath), skipping restore")
            return
        }

        do {
            if fm.fileExists(atPath: configURL.path) {
                try fm.removeItem(at: configURL)
            }
            try fm.copyItem(at: bakURL, to: configURL)
            logger.info("Restored \(category.configPath) from .bak")
        } catch {
            logger.error("Failed to restore \(category.configPath): \(error)")
        }
    }

    // MARK: - Helpers

    func selectedMirror(for category: MirrorCategory) -> MirrorEntry? {
        guard let id = selectedMirrorId[category] else { return nil }
        return MirrorEntry.allMirrors.first { $0.id == id }
    }

    func fastestResult(for category: MirrorCategory) -> MirrorTestResult? {
        results[category]?.first { $0.isSuccess }
    }

    func isActive(for category: MirrorCategory) -> Bool {
        useCustomMirror[category] == true && selectedMirrorId[category] != nil
    }
}
