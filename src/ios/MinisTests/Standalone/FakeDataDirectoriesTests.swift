// Tests for Shared/Platform/MinisAppDirectories.m on macOS: `--fake-data`
// moves the whole data root to a per-process temporary directory, so a
// screenshot or demo run never opens the user's stores (it read the real
// Token Usage before).
//
// - Without --fake-data the paths are the usual ones.
// - With it, home / Documents / Library / Application Support / Caches all
//   sit under <tmp>/com.openminis.mac-fake/<pid>, the answer is the same on
//   every call, and the directory is gone once the process exits.
// - At launch, directories of processes that no longer exist are removed;
//   a live process's directory is left alone (several runs at once).
//
// Standalone: `swift FakeDataDirectoriesTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = ios.appendingPathComponent("Shared/Platform/MinisAppDirectories.m").path

let harness = #"""
#import <Foundation/Foundation.h>
#import "MinisAppDirectories.h"
int main(void) {
    @autoreleasepool {
        printf("pid=%d\n", getpid());
        printf("home=%s\n", MinisHomeDirectory().UTF8String);
        printf("documents=%s\n", MinisDocumentsDirectory().UTF8String);
        printf("library=%s\n", MinisLibraryDirectory().UTF8String);
        printf("support=%s\n", MinisApplicationSupportDirectory().UTF8String);
        printf("caches=%s\n", MinisCachesDirectory().UTF8String);
        printf("stable=%d\n", [MinisHomeDirectory() isEqualToString:MinisHomeDirectory()] && [MinisCachesDirectory() isEqualToString:MinisCachesDirectory()]);
        BOOL isDir = NO;
        printf("exists=%d\n", [NSFileManager.defaultManager fileExistsAtPath:MinisHomeDirectory() isDirectory:&isDir] && isDir);
    }
    return 0;
}
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fdd-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.m")
try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation", "-I", (source as NSString).deletingLastPathComponent,
                                         "-o", bin, source, main.path])
check("MinisAppDirectories.m compiles standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
func values(_ out: String) -> [String: String] {
    var d: [String: String] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { d[parts[0]] = parts[1] }
    }
    return d
}

// The harness has no bundle id, so the folder is the fallback name.
let realSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
let realCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].path
let fakeParent = (NSTemporaryDirectory() as NSString).appendingPathComponent("com.openminis.mac-fake")

print("▶️  without --fake-data")
let plain = values(run(bin, []).1)
check("home is ~/Library/Application Support/com.openminis.mac", plain["home"] == realSupport + "/com.openminis.mac")
check("Library under it", plain["library"] == realSupport + "/com.openminis.mac/Library")
check("caches is ~/Library/Caches/com.openminis.mac", plain["caches"] == realCaches + "/com.openminis.mac")

print("▶️  with --fake-data")
// A crashed run's directory (no such process) and a live run's (this one).
try? FileManager.default.createDirectory(atPath: fakeParent, withIntermediateDirectories: true)
var deadPID: Int32 = 99_990
while kill(deadPID, 0) == 0 || errno != ESRCH { deadPID -= 1 }
let orphan = (fakeParent as NSString).appendingPathComponent(String(deadPID))
let live = (fakeParent as NSString).appendingPathComponent(String(getpid()))
try? FileManager.default.createDirectory(atPath: orphan, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(atPath: live, withIntermediateDirectories: true)

let fake = values(run(bin, ["--fake-data"]).1)
let root = (fakeParent as NSString).appendingPathComponent(fake["pid"] ?? "?")
check("home is <tmp>/com.openminis.mac-fake/<pid>", fake["home"] == root)
check("Documents, Library and Application Support follow it",
      fake["documents"] == root + "/Documents" && fake["library"] == root + "/Library"
          && fake["support"] == root + "/Library/Application Support")
check("so do the caches", fake["caches"] == root + "/Library/Caches")
check("nothing points at the real folders", !(fake.values.contains { $0.hasPrefix(realSupport) || $0.hasPrefix(realCaches + "/com.openminis.mac") }))
check("the same answer on every call", fake["stable"] == "1")
check("the directory existed while the run lasted", fake["exists"] == "1")
check("and is gone once it exited", !FileManager.default.fileExists(atPath: root))
check("a gone process's directory was removed at launch", !FileManager.default.fileExists(atPath: orphan))
check("a live process's directory was left alone", FileManager.default.fileExists(atPath: live))
try? FileManager.default.removeItem(atPath: live)

print(failures == 0 ? "🎉 FakeDataDirectoriesTests passed" : "💥 \(failures) failed")
exit(failures == 0 ? 0 : 1)
