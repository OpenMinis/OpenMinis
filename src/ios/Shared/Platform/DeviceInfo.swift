import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import Darwin
#endif

/// What `UIDevice.current` reported, on iOS and macOS.
enum DeviceInfo {
    /// User-visible device name ("Alex's iPhone", "Alex's MacBook Pro").
    static var name: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #endif
    }

    /// "iPhone", "iPad" or "Mac".
    static var model: String {
        #if os(iOS)
        UIDevice.current.model
        #else
        "Mac"
        #endif
    }

    /// "iOS", "iPadOS" or "macOS".
    static var systemName: String {
        #if os(iOS)
        UIDevice.current.systemName
        #else
        "macOS"
        #endif
    }

    /// "18.4", "14.6.1".
    static var systemVersion: String {
        #if os(iOS)
        UIDevice.current.systemVersion
        #else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)"
            : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        #endif
    }

    /// True on iPad (including an iPad app running on a Mac).
    static var isPad: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    /// True for the native macOS app (not an iPad app running on a Mac).
    static var isNativeMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// Bytes this process can still allocate. iOS: `os_proc_available_memory()`
    /// (the jetsam budget; 0 when the limit is unknown). macOS has no
    /// per-process limit: the system's free, inactive and purgeable memory.
    static var availableMemory: Int {
        #if os(iOS)
        Int(os_proc_available_memory())
        #else
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return 0 }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
        return Int(pages * UInt64(vm_kernel_page_size))
        #endif
    }
}
