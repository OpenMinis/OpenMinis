import Foundation
import Darwin
#if canImport(UIKit)
import UIKit
#endif

/// [T-crash-breadcrumbs] Periodic resource sample for the crash breadcrumbs:
/// every 15 s and on every foreground/background switch, one line of
///   fp   phys_footprint (what jetsam judges), MB
///   vm   virtual_size (address space in use, incl. iSH's reservation), MB
///   thr  thread count
///   gp   live iSH guest processes (-1 when the process table was busy)
///   gmem iSH guest anonymous memory, MB
///   va   free address space / its largest hole, MB, and the user tag
///        holding the most of it (tag:MB, system reservations excluded)
/// into the ring and the fixed "res" slot.
///
/// On 2026-10-01 a crash came 11 s after the app returned from 37 s in the
/// background with app memory up from 326 to 738 MB, and the log - sampled
/// only on lifecycle switches - could not say whether the app or the guest
/// (31 node threads) had grown. This answers that.
///
/// Cost: one task_info, one task_threads (ports released) and one non-blocking
/// guest table scan per sample, on a utility queue - not on the main thread
/// and nowhere near scrolling or streaming.
final class ResourceSampler {
    static let shared = ResourceSampler()

    static let interval: TimeInterval = 15

    private let queue = DispatchQueue(label: "com.minis.resourceSampler", qos: .utility)
    private var timer: DispatchSourceTimer?

    private init() {}

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: Self.interval, leeway: .seconds(2))
            t.setEventHandler { [weak self] in self?.sample(reason: "tick") }
            t.resume()
            self.timer = t
        }
    }

    /// An extra sample now - on foreground/background switches.
    func sampleNow(reason: String) {
        queue.async { self.sample(reason: reason) }
    }

    private func sample(reason: String) {
        let vm = Self.vmInfo()
        let threads = Self.threadCount()
        var guestProcs: Int32 = -1
        var guestAnon: Int64 = 0
        let kernel = ISHKernel.shared
        if kernel.isBooted {
            kernel.getGuestProcessCount(&guestProcs, anonBytes: &guestAnon)
        }
        // [FEAT-261107-03] For the crash context.
        minis_diag_gauge_set(.ishBooted, kernel.isBooted ? 1 : 0)
        minis_diag_gauge_set(.ishGuestProcs, Int64(max(guestProcs, 0)))
        let va = Self.addressSpace()
        let line = "fp=\(vm.footprint >> 20)MB vm=\(vm.virtual >> 20)MB thr=\(threads) "
            + "gp=\(guestProcs) gmem=\(guestAnon >> 20)MB "
            + "va=\(va.free >> 20)/\(va.largestHole >> 20)MB top=\(va.topTag):\(va.topBytes >> 20)MB why=\(reason)"
        CrashBreadcrumbs.record("res", detail: line)
        CrashBreadcrumbs.setSlot("res", value: line)
        // [FEAT-261027-15] iSH counters: every 5 min while guests run, and on
        // every app switch.
        if reason == "tick" {
            ISHDiagLog.shared.tick(guestProcesses: guestProcs)
        } else {
            ISHDiagLog.shared.snapshot(reason: reason)
        }
    }

    static func vmInfo() -> (footprint: UInt64, virtual: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, info.virtual_size)
    }

    /// [FIX-261024-01] What is left of the address space. Crash point
    /// DhemsjGwPpbRu8ebdnwiVc (1.16(11), iOS 17.1.1) died twice in CoreGraphics
    /// right after the kernel failed to map memory for the app
    /// (`mach_vm_allocate_kernel failed ... vm_map_enter`, KERN_NO_SPACE) with
    /// no guest thread running, and `vm` alone could not say whether the
    /// space was gone or who held it. `free` sums the holes between the
    /// task's min and max address and `largestHole` is the biggest one (a
    /// mapping needs one hole); `topTag` is the user tag holding the most
    /// address space among regions the app can use - regions whose maximum
    /// protection is none (the kernel's guard and shared-region reservations)
    /// are left out. About 500 regions: a few hundred microseconds a sample.
    // BEGIN addressSpace
    static func addressSpace() -> (free: UInt64, largestHole: UInt64, topTag: UInt32, topBytes: UInt64) {
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0, 0, 0) }
        var free: UInt64 = 0, largestHole: UInt64 = 0
        var byTag: [UInt32: UInt64] = [:]
        var cursor = UInt64(vm.min_address)
        var address = vm_address_t(vm.min_address)
        var depth: natural_t = 0
        while true {
            var size: vm_size_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            if kr != KERN_SUCCESS { break }
            if info.is_submap != 0 {
                depth += 1
                continue
            }
            let start = UInt64(address), length = UInt64(size)
            if start > cursor {
                free += start - cursor
                largestHole = max(largestHole, start - cursor)
            }
            cursor = max(cursor, start + length)
            if info.max_protection != VM_PROT_NONE {
                byTag[info.user_tag, default: 0] += length
            }
            address += size
        }
        let end = UInt64(vm.max_address)
        if end > cursor {
            free += end - cursor
            largestHole = max(largestHole, end - cursor)
        }
        let top = byTag.max { $0.value < $1.value }
        return (free, largestHole, top?.key ?? 0, top?.value ?? 0)
    }
    // END addressSpace

    /// Thread count. Every port task_threads hands out is released, and the
    /// array is freed - a leaked port per sample would add up over a day.
    static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(count) {
            mach_port_deallocate(mach_task_self_, list[i])
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }
}

/// [T-ios-chat-body-stack-erase] How much of the main thread's stack is left
/// at a few deep SwiftUI body points, recorded only when it reaches a new low.
///
/// The main thread has 1MB of stack on iOS. The 2026-10-02 13:34 crash ran it
/// out (stack-guard SIGSEGV) while the chat page's body was first evaluated
/// during a push, with no log line pointing at it. A new low below
/// `warnBelow` becomes a crash breadcrumb and a warning, so the next
/// "how close was it" question has a number. Cost per call: a pthread field
/// read and an integer compare; a breadcrumb only on a new 32KB step down.
enum MainStackHeadroom {
    private static let step = 32 * 1024
    private static let warnBelow = 384 * 1024
    private static let logger = AppLogger(category: "StackHeadroom")
    /// Lowest headroom seen so far, rounded down to `step`. Main thread only.
    nonisolated(unsafe) private static var lowest = Int.max
    /// [INV-261110-02] " ipad" / " ios16" on the breadcrumb, for the iPad and
    /// iOS 16 crash.
    private static let platformTag: String = {
        var tag = ""
        #if canImport(UIKit)
        if UIDevice.current.userInterfaceIdiom == .pad { tag += " ipad" }
        #endif
        if #unavailable(iOS 17) { tag += " ios16" }
        return tag
    }()

    /// [INV-261110-02] Once at launch: the main thread's stack size as the
    /// system set it up. The app links with -stack_size 16 MB; "1024KB" here
    /// means the system ignored it.
    static func recordLaunchSize() {
        guard pthread_main_np() != 0 else { return }
        let size = pthread_get_stacksize_np(pthread_self())
        CrashBreadcrumbs.record("stack.main", detail: "size=\(size / 1024)KB\(platformTag)")
        logger.info("[StackHeadroom] main thread stack size \(size / 1024)KB")
    }

    static func note(_ site: StaticString) {
        guard pthread_main_np() != 0 else { return }
        let thread = pthread_self()
        // pthread_get_stackaddr_np is the HIGH end; the stack grows down.
        let top = Int(bitPattern: pthread_get_stackaddr_np(thread))
        let size = pthread_get_stacksize_np(thread)
        var marker = 0
        let here = withUnsafeMutablePointer(to: &marker) { Int(bitPattern: $0) }
        let headroom = here - (top - size)
        let bucket = headroom / step * step
        guard bucket < lowest else { return }
        lowest = bucket
        guard headroom < warnBelow else { return }
        CrashBreadcrumbs.record("stack.low", detail: "\(site) headroom=\(headroom / 1024)KB of \(size / 1024)KB\(platformTag)")
        logger.warning("[StackHeadroom] \(site) main-thread headroom \(headroom / 1024)KB of \(size / 1024)KB")
    }
}

// MARK: - iSH diagnostic probes  [FEAT-261027-15]

// BEGIN ISHDiagFormat
/// [FEAT-261027-15] The text of `diag-probes.log`, pure so it can be tested:
/// iSH's counters ("key=value ..." from kernel/diag.c) turned into deltas,
/// the network failure tally and the launch line. Numbers, enum-like names
/// and thread names only - no URL, host, path or command line ever reaches it.
enum ISHDiagFormat {
    /// The log is rotated past this size (one older copy is kept).
    static let maxLogBytes = 256 * 1024

    /// "a=1 b=22 ..." to a dictionary; anything that is not key=integer is skipped.
    static func parse(_ text: String) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            guard let eq = token.firstIndex(of: "="), eq != token.startIndex,
                  let value = Int64(token[token.index(after: eq)...]) else { continue }
            out[String(token[..<eq])] = value
        }
        return out
    }

    /// Gauges are shown as they are; every other key as its growth since `old`.
    static let gauges: Set<String> = ["procs", "peak_procs", "node", "peak_node", "aot_images", "aot_rejected",
                                      // [FEAT-261027-20] LLM session pool
                                      "size", "inuse"]

    /// The keys that changed, sorted, as "key=value" (gauges) or "key=+delta".
    /// Empty when nothing moved.
    static func delta(old: [String: Int64], new: [String: Int64]) -> String {
        var parts: [String] = []
        for key in new.keys.sorted() {
            let value = new[key] ?? 0
            if gauges.contains(key) {
                if old[key] != value { parts.append("\(key)=\(value)") }
            } else {
                let step = value - (old[key] ?? 0)
                if step != 0 { parts.append("\(key)=+\(step)") }
            }
        }
        return parts.joined(separator: " ")
    }

    /// A failed URLSession task: its error domain shortened, the code, and
    /// whether it ended in the TLS handshake (Secure Transport / CFNetwork
    /// SSL codes) - the BoringSSL teardown runs on exactly those.
    static func netKey(domain: String, code: Int) -> String {
        let short: String
        switch domain {
        case NSURLErrorDomain: short = "url"
        case "kCFErrorDomainCFNetwork": short = "cf"
        case NSPOSIXErrorDomain: short = "posix"
        case NSOSStatusErrorDomain: short = "os"
        default: short = "other"
        }
        return "\(short)\(code)"
    }

    static func isHandshake(domain: String, code: Int) -> Bool {
        if domain == NSURLErrorDomain { return (-1206 ... -1200).contains(code) }   // secure connection failed .. client certificate required
        return (-9899 ... -9800).contains(code)                                      // errSSL*
    }

    /// "net url-1005=3 url-1200=1 hs=1 hs_procs_max=4": failures by code since
    /// the last line, handshake failures and the most guest processes seen at one.
    static func netLine(counts: [String: Int], handshakes: Int, handshakeProcsMax: Int) -> String {
        guard !counts.isEmpty else { return "" }
        let body = counts.keys.sorted().map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " ")
        return "net \(body) hs=\(handshakes) hs_procs_max=\(handshakeProcsMax)"
    }

    /// [FEAT-261027-20] The periodic line: one section per source, each left
    /// out when nothing in it moved; nil when nothing moved at all.
    ///   snap why=5min thermal=1 ish: execs=+4 ... | pool: acq=+12 hit=+10 ... | net url-1005=3 hs=0 hs_procs_max=0
    static func snapshotLine(reason: String, thermal: Int, ish: String, pool: String, net: String) -> String? {
        var sections: [String] = []
        if !ish.isEmpty { sections.append("ish: \(ish)") }
        if !pool.isEmpty { sections.append("pool: \(pool)") }
        if !net.isEmpty { sections.append(net) }
        guard !sections.isEmpty else { return nil }
        return "snap why=\(reason) thermal=\(thermal) " + sections.joined(separator: " | ")
    }

    struct LastRun: Codable, Equatable {
        var build: String
        var os: String
        var machine: String
        var startedAt: Double
        var lastAt: Double
        var counters: [String: Int64]
        var aot: Bool
        var thermal: Int
    }

    /// The previous run, one line, at launch.
    static func launchLine(previous: LastRun?, abnormal: Bool, crashedInKernel: String) -> String {
        guard let p = previous else { return "launch prev=none abnormal=\(abnormal)" }
        let c = p.counters
        return "launch prev_build=\(p.build) prev_os=\(p.os) machine=\(p.machine) abnormal=\(abnormal)"
            + " crash_thread_in_kernel=\(crashedInKernel)"
            + " ran_s=\(Int(max(0, p.lastAt - p.startedAt)))"
            + " node_default=\(c["node_default"] ?? 0) node_jitless=\(c["node_jitless"] ?? 0)"
            + " aot=\(p.aot) peak_procs=\(c["peak_procs"] ?? 0) peak_node=\(c["peak_node"] ?? 0) thermal=\(p.thermal)"
    }

    /// From the previous run's crash context: whether the crashing thread was
    /// running iSH kernel code ("yes" / "no"), or "n/a" without an iSH line.
    static func crashedInKernel(context: String) -> String {
        guard let line = context.split(separator: "\n").first(where: { $0.hasPrefix("[ish-diag] thread=") }) else { return "n/a" }
        return line.contains(" in_kernel=yes") ? "yes" : "no"
    }

    /// [FEAT-261030-03] The previous run's crash context lines that belong
    /// next to the launch line: the signal line and the LLM pool state at the
    /// crash (`[net-pool]` counters, `[net-fail]` recent failures), each
    /// prefixed "prev_crash ". Before this the log's last line about a crashed
    /// run was the launch line written after it, which said nothing of the
    /// pool at the moment of the crash.
    /// [FEAT-261107-03] Also the PC=0 / BoringSSL diagnostics: canaries,
    /// registers, regions, thread, network environment, gauges, recent
    /// network events (CrashSignalHandler.m DiagCore).
    static let previousCrashPrefixes = ["signal=", "[net-pool]", "[net-fail]", "[diag]", "[gauges]", "[canary]",
                                        "[net-env]", "[regs]", "[net-ev]", "[thread]", "[region]",
                                        // [FEAT-261107-04/07] guard pages
                                        "[guard]", "[guard-state]", "[fault-bt]",
                                        // [FEAT-261107-06] path / gate / teardown timing
                                        "[net-timing]"]

    static func previousCrashLines(context: String) -> [String] {
        context.split(separator: "\n").compactMap { line in
            guard previousCrashPrefixes.contains(where: { line.hasPrefix($0) }) else { return nil }
            return "prev_crash " + line
        }
    }

    // MARK: [FEAT-261107-06] The crashed run's tail, kept apart (INV-261107-05)

    /// Crash tails kept ("diag-probes.crash-<yyyyMMdd-HHmmss>.log").
    static let crashTailKeep = 3
    static let crashTailPrefix = "diag-probes.crash-"

    /// The last `maxBytes` of the rotated copy followed by the current log,
    /// starting at a line boundary: what the crashed run left behind.
    static func crashTail(rotated: Data, current: Data, maxBytes: Int = maxLogBytes) -> Data {
        let all = rotated + current
        guard all.count > maxBytes else { return all }
        let cut = all.suffix(maxBytes)
        guard let nl = cut.firstIndex(of: 0x0A) else { return Data(cut) }
        return Data(cut[cut.index(after: nl)...])
    }

    /// The crash tails to delete so that the newest `keep` remain (names sort by time).
    static func crashTailsToDelete(_ names: [String], keep: Int = crashTailKeep) -> [String] {
        let tails = names.filter { $0.hasPrefix(crashTailPrefix) && $0.hasSuffix(".log") }.sorted(by: >)
        return Array(tails.dropFirst(keep))
    }
}
// END ISHDiagFormat

/// [FEAT-261027-15] Always-on diagnostic log, `Library/Logs/diag-probes.log`
/// (the daily log is off by default, so this does not go through AppLogger):
/// a launch line about the previous run, then iSH counter deltas every 5 min
/// while guest processes run and on memory warnings, thermal changes and
/// app switches, plus a tally of failed network tasks. A few KB an hour; part
/// of the Crash Diagnostics export. The iSH section is there only when the
/// iSH build has its probes.
/// [FEAT-261027-20] Also the LLM streaming session pool: its counters as a
/// "pool:" section of the same snapshot, and its failed requests and retries
/// as they happen (`note`).
final class ISHDiagLog {
    static let shared = ISHDiagLog()

    /// Every this many ResourceSampler ticks (15 s): 5 min.
    static let ticksPerSnapshot = 20

    private let queue = DispatchQueue(label: "com.minis.ishDiag", qos: .utility)
    private var last: [String: Int64] = [:]
    private var lastPool: [String: Int64] = [:]
    private var ticks = 0
    private let startedAt = Date().timeIntervalSince1970
    private var observers: [NSObjectProtocol] = []

    private let netLock = NSLock()
    private var netCounts: [String: Int] = [:]
    private var netHandshakes = 0
    private var netHandshakeProcsMax = 0

    private init() {}

    static var logURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/diag-probes.log")
    }
    private static var lastRunURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("diag_last_run.json")
    }

    /// Once, at launch, after the previous run was classified.
    func start(previousRunAbnormal: Bool, previousContextPath: String) {
        let context = (try? String(contentsOfFile: previousContextPath, encoding: .utf8)) ?? ""
        let previous = (try? Data(contentsOf: Self.lastRunURL)).flatMap { try? JSONDecoder().decode(ISHDiagFormat.LastRun.self, from: $0) }
        let line = ISHDiagFormat.launchLine(previous: previous, abnormal: previousRunAbnormal,
                                            crashedInKernel: ISHDiagFormat.crashedInKernel(context: context))
        let crashLines = ISHDiagFormat.previousCrashLines(context: context)
        queue.async {
            // [FEAT-261107-06] Before this run writes (and rotates) anything:
            // the 11-07 14:18 crash window had been rotated away by the time
            // the log was read.
            if previousRunAbnormal { self.saveCrashTail() }
            self.append(line)
            for l in crashLines { self.append(l) }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.snapshot(reason: "thermal")
        })
        observers.append(center.addObserver(forName: AppLifecycle.didReceiveMemoryWarning, object: nil, queue: nil) { [weak self] _ in
            self?.snapshot(reason: "memory")
        })
    }

    /// From ResourceSampler's tick (its queue): a snapshot every 5 min. It
    /// writes a line only when something moved (guest processes ran, LLM
    /// streams went out).
    func tick(guestProcesses: Int32) {
        ticks += 1
        guard ticks >= Self.ticksPerSnapshot else { return }
        ticks = 0
        snapshot(reason: "5min")
    }

    /// [FEAT-261027-20] An event line as it happens (a failed LLM request, a
    /// retry). Numbers and labels only, like the rest of the file.
    func note(_ line: String) {
        queue.async { self.append(line) }
    }

    func snapshot(reason: String) {
        queue.async { self.writeSnapshot(reason: reason) }
    }

    /// From NetTrail when a task fails (not a cancel). Counts only.
    func noteNetworkFailure(_ error: NSError) {
        let handshake = ISHDiagFormat.isHandshake(domain: error.domain, code: error.code)
        let procs = handshake ? ISHKernel.shared.liveGuestProcessCount() : 0
        netLock.lock()
        netCounts[ISHDiagFormat.netKey(domain: error.domain, code: error.code), default: 0] += 1
        if handshake {
            netHandshakes += 1
            netHandshakeProcsMax = max(netHandshakeProcsMax, procs)
        }
        netLock.unlock()
    }

    private func writeSnapshot(reason: String) {
        let now = minis_ish_diag_counters().map(ISHDiagFormat.parse) ?? [:]
        let delta = ISHDiagFormat.delta(old: last, new: now)
        last = now
        let pool = ISHDiagFormat.parse(minis_netpool_counters())
        let poolDelta = ISHDiagFormat.delta(old: lastPool, new: pool)
        lastPool = pool
        netLock.lock()
        let net = ISHDiagFormat.netLine(counts: netCounts, handshakes: netHandshakes, handshakeProcsMax: netHandshakeProcsMax)
        netCounts = [:]
        netHandshakes = 0
        netHandshakeProcsMax = 0
        netLock.unlock()
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        if let line = ISHDiagFormat.snapshotLine(reason: reason, thermal: thermal, ish: delta, pool: poolDelta, net: net) {
            append(line)
        }
        let info = Bundle.main.infoDictionary
        let run = ISHDiagFormat.LastRun(
            build: "\(info?["CFBundleShortVersionString"] ?? "?")(\(info?["CFBundleVersion"] ?? "?"))",
            os: "\(DeviceInfo.systemName) \(DeviceInfo.systemVersion)", machine: Self.machine(),
            startedAt: startedAt, lastAt: Date().timeIntervalSince1970, counters: now,
            aot: ISHKernel.isAOJITEnabled(), thermal: thermal)
        if let data = try? JSONEncoder().encode(run) {
            try? data.write(to: Self.lastRunURL, options: .atomic)
        }
    }

    /// [FEAT-261107-06] Copies the previous (abnormally ended) run's tail of
    /// the log to diag-probes.crash-<time of its last line>.log, which is
    /// never rotated; the newest 3 are kept. On `queue`.
    private func saveCrashTail() {
        let url = Self.logURL
        let fm = FileManager.default
        let rotated = (try? Data(contentsOf: url.appendingPathExtension("1"))) ?? Data()
        let current = (try? Data(contentsOf: url)) ?? Data()
        let tail = ISHDiagFormat.crashTail(rotated: rotated, current: current)
        guard !tail.isEmpty else { return }
        let lastAt = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let dir = url.deletingLastPathComponent()
        let name = ISHDiagFormat.crashTailPrefix + df.string(from: lastAt) + ".log"
        try? tail.write(to: dir.appendingPathComponent(name), options: .atomic)
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for old in ISHDiagFormat.crashTailsToDelete(names) {
            try? fm.removeItem(at: dir.appendingPathComponent(old))
        }
        append("crash_tail saved=\(name) bytes=\(tail.count)")
    }

    private func append(_ line: String) {
        let url = Self.logURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > ISHDiagFormat.maxLogBytes {
            let old = url.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        guard let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            // [FIX-261107-01] The throwing API: seekToEndOfFile() / write(_:)
            // raise an ObjC exception on an I/O error, which Swift cannot
            // catch (TestFlight 1.16 (22) Mac crash in ISHDiagLog.append). A
            // line that cannot be written is skipped.
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {}
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
