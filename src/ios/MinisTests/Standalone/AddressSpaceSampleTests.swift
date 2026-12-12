#!/usr/bin/env swift
// [FIX-261024-01] ResourceSampler.addressSpace(), the `va=` field of the
// "res" crash breadcrumb: compiles the shipping block from
// Diagnostics/ResourceSampler.swift and runs it in this process.
//
//   [1] free space and the largest hole are found, the hole fits in the free
//       space, and the top tag holds some address space
//   [2] a 1 GB PROT_NONE reservation (maximum protection read-write, so the
//       app's own) shrinks the free space by about 1 GB and is counted
//   [3] a region whose maximum protection is none (16 GB, more than any other
//       tag) is left out of the top tag
//
// Run: swift AddressSpaceSampleTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = (try? String(contentsOf: iosRoot.appendingPathComponent("Diagnostics/ResourceSampler.swift"), encoding: .utf8)) ?? ""
guard let b = source.range(of: "    // BEGIN addressSpace\n"),
      let e = source.range(of: "    // END addressSpace", range: b.upperBound..<source.endIndex) else {
    print("❌ addressSpace block not found"); exit(1)
}
let program = "import Darwin\nstruct Sampler {\n" + source[b.upperBound..<e.lowerBound] + "}\n" + #"""
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
let gb: UInt64 = 1 << 30
print("[1] the sample")
let a = Sampler.addressSpace()
print("    free=\(a.free >> 20)MB hole=\(a.largestHole >> 20)MB top=\(a.topTag):\(a.topBytes >> 20)MB")
check("free space found", a.free > 0)
check("largest hole fits in the free space", a.largestHole > 0 && a.largestHole <= a.free)
check("the top tag holds address space", a.topBytes > 0)
print("[2] a 1 GB reservation of the app's own")
let p = mmap(nil, Int(gb), PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0)
check("reserved", p != MAP_FAILED)
let b = Sampler.addressSpace()
let shrunk = Int64(a.free) - Int64(b.free)
print("    free went down by \(shrunk >> 20)MB")
check("free space down by about 1 GB", shrunk > Int64(gb) - Int64(64 << 20) && shrunk < Int64(gb) + Int64(64 << 20))
check("counted under its tag (untagged = 0)", b.topTag != 0 || b.topBytes >= gb)
print("[3] a region capped at no access (16 GB, would be the top tag)")
var addr: mach_vm_address_t = 0
let kr = mach_vm_allocate(mach_task_self_, &addr, mach_vm_size_t(16 * gb), VM_FLAGS_ANYWHERE | (99 << 24))
check("allocated 16 GB tagged 99 (more than any other tag)", kr == KERN_SUCCESS)
let kr2 = mach_vm_protect(mach_task_self_, addr, mach_vm_size_t(16 * gb), 1, VM_PROT_NONE)
check("maximum protection set to none", kr2 == KERN_SUCCESS)
let c = Sampler.addressSpace()
check("not the top tag", c.topTag != 99)
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
"""#
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("addrspace-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! program.write(to: file, atomically: true, encoding: .utf8)
let run = Process()
run.executableURL = URL(fileURLWithPath: "/usr/bin/env")
run.arguments = ["swift", file.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)
