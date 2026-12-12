#!/usr/bin/env swift
// [T-offload-serialize] Follow-up to the calendar deadlock (T-calendar-store-
// serial): an audit of the other native offload tools for the same shape -
// several parallel invocations sharing one framework object with per-call
// state.
//
// - apple-speak: one AVSpeechSynthesizer, one delegate. A second parallel
//   `speak` replaced the delegate while the first was still talking. Measured
//   on iPadOS 26 (vphone) with 4 parallel speaks: one returned in 1 s, three
//   took 60 s each and answered `timeout`. Now they queue (4 s total), and
//   `stop` also cancels the queued ones.
// - apple-bluetooth: one BLEHelper with one semaphore and shared result
//   properties for every request/response command (not testable on the VM).
//
//   [1] the shipping noff_run_serialized, compiled into an ObjC harness
//   [2] source guards: speak holds the lock for the whole utterance, stop does
//       not take it and cancels queued speaks; bluetooth request commands are
//       serialized and notify is not
//
// Run: swift OffloadSerializeTests.swift   (needs clang)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let utils = source("NativeOffloads/NativeOffloadUtils.m")
let speak = source("NativeOffloads/SpeakOffload.m")
let bluetooth = source("NativeOffloads/BluetoothOffload.m")
guard let block = between(utils, "// BEGIN NoffRunSerialized", "// END NoffRunSerialized") else {
    print("❌ NoffRunSerialized block not found"); exit(1)
}

let harness = """
#import <Foundation/Foundation.h>
#import <stdatomic.h>
enum { NOFF_EXIT_SUCCESS = 0, NOFF_EXIT_NOT_AVAILABLE = 4 };
static NSMutableArray<NSDictionary *> *emitted;
static NSDictionary *noff_json_error(NSString *tool, NSString *action, NSString *code, NSString *message) {
    return @{@"tool": tool, @"action": action, @"ok": @NO, @"error": @{@"code": code, @"message": message}};
}
static void noff_emit_json(int fd, NSDictionary *json, BOOL compact, BOOL quiet) {
    @synchronized (emitted) { [emitted addObject:json]; }
}
\(block)

static int fails;
#define CHECK(label, cond) do { BOOL ok_ = (cond); printf("  %s %s\\n", ok_ ? "PASS" : "FAIL", label); if (!ok_) fails++; } while (0)

int main(void) {
    @autoreleasepool {
        emitted = [NSMutableArray array];
        NSLock *lock = [[NSLock alloc] init], *other = [[NSLock alloc] init];

        __block atomic_int inside = 0, maxInside = 0, ran = 0, sum = 0;
        dispatch_group_t g = dispatch_group_create();
        dispatch_queue_t q = dispatch_queue_create("t", DISPATCH_QUEUE_CONCURRENT);
        for (int i = 0; i < 24; i++) {
            dispatch_group_async(g, q, ^{
                int rc = noff_run_serialized(lock, 30, @"apple-speak", @"speak", 1, YES, NO, @"busy", ^int{
                    int now = atomic_fetch_add(&inside, 1) + 1;
                    int seen = atomic_load(&maxInside);
                    while (now > seen && !atomic_compare_exchange_weak(&maxInside, &seen, now)) {}
                    usleep(2000);
                    atomic_fetch_sub(&inside, 1);
                    atomic_fetch_add(&ran, 1);
                    return i;
                });
                atomic_fetch_add(&sum, rc);
            });
        }
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        CHECK("24 concurrent commands all ran, never two at once", atomic_load(&ran) == 24 && atomic_load(&maxInside) == 1);
        CHECK("each body's exit code is returned", atomic_load(&sum) == (23 * 24) / 2 && emitted.count == 0);

        @try {
            noff_run_serialized(lock, 1, @"t", @"a", 1, YES, NO, @"busy", ^int{
                @throw [NSException exceptionWithName:@"X" reason:@"boom" userInfo:nil];
            });
        } @catch (NSException *e) {}
        CHECK("the lock is released when a body throws",
              noff_run_serialized(lock, 1, @"t", @"a", 1, YES, NO, @"busy", ^int{ return 7; }) == 7);

        dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
        dispatch_group_async(g, q, ^{
            noff_run_serialized(lock, 30, @"apple-bluetooth", @"scan", 1, YES, NO, @"busy", ^int{
                dispatch_semaphore_signal(entered);
                dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
                return 0;
            });
        });
        dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);
        CHECK("a different tool's lock is independent",
              noff_run_serialized(other, 1, @"apple-speak", @"speak", 1, YES, NO, @"busy", ^int{ return 5; }) == 5);
        __block BOOL bodyRan = NO;
        NSDate *t0 = [NSDate date];
        int rc = noff_run_serialized(lock, 0.4, @"apple-bluetooth", @"read", 1, YES, NO, @"one at a time please", ^int{ bodyRan = YES; return 0; });
        NSTimeInterval waited = -[t0 timeIntervalSinceNow];
        NSDictionary *err = emitted.lastObject;
        CHECK("behind a stuck command: gives up after maxWait, body not run", waited >= 0.35 && waited < 5 && !bodyRan && rc == NOFF_EXIT_NOT_AVAILABLE);
        CHECK("answers `busy` with the caller's message, tool and action",
              emitted.count == 1 && [err[@"error"][@"code"] isEqualToString:@"busy"]
              && [err[@"error"][@"message"] isEqualToString:@"one at a time please"]
              && [err[@"tool"] isEqualToString:@"apple-bluetooth"] && [err[@"action"] isEqualToString:@"read"]);
        dispatch_semaphore_signal(release);
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        CHECK("works again once the stuck command ends",
              noff_run_serialized(lock, 1, @"t", @"a", 1, YES, NO, @"busy", ^int{ return 3; }) == 3);
    }
    return fails;
}
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("noff-serial-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("h.m"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wno-unused-function",
                                         "-framework", "Foundation", src.path, "-o", bin])
check("noff_run_serialized compiles in an ObjC harness", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("serialization checks all pass", status == 0 && !out.contains("FAIL "))
}

print("[2] apple-speak")
let cmdSpeak = between(speak, "static int cmd_speak(", "static int cmd_voices(") ?? ""
check("the utterance is started and awaited inside the lock",
      { guard let lock = cmdSpeak.range(of: "noff_run_serialized(speakLock(), kSpeakQueueWait, TOOL_NAME, @\"speak\""),
              let start = cmdSpeak.range(of: "[sharedSynthesizer() speakUtterance:utterance];"),
              let wait = cmdSpeak.range(of: "result = dispatch_semaphore_wait(delegate.semaphore,"),
              let end = cmdSpeak.range(of: "if (lockRc != NOFF_EXIT_SUCCESS) return lockRc;") else { return false }
        return lock.lowerBound < start.lowerBound && start.lowerBound < wait.lowerBound && wait.lowerBound < end.lowerBound }())
check("a speak that was queued when the user said stop does not start",
      cmdSpeak.contains("NSInteger generationAtEntry = atomic_load(&speakStopGeneration);")
      && cmdSpeak.contains("if (atomic_load(&speakStopGeneration) != generationAtEntry) {\n            cancelledWhileQueued = YES;")
      && cmdSpeak.contains("cancelledWhileQueued ? @\"cancelled\""))
let cmdStop = between(speak, "static int cmd_stop(", "static int speak_handler(") ?? ""
check("stop does not wait for the lock, and cancels queued speaks",
      !cmdStop.contains("noff_run_serialized") && !cmdStop.contains("speakLock()")
      && cmdStop.contains("atomic_fetch_add(&speakStopGeneration, 1);")
      && cmdStop.contains("stopSpeakingAtBoundary:AVSpeechBoundaryImmediate"))
check("the queue wait is bounded (180 s)", speak.contains("static const NSTimeInterval kSpeakQueueWait = 180;"))

print("[3] apple-bluetooth")
let bleHandler = between(bluetooth, "static int bluetooth_handler(", "void bluetooth_offload_register(void) {") ?? ""
check("request/response commands run one at a time",
      bleHandler.contains("[NSSet setWithObjects:@\"status\", @\"scan\", @\"connect\", @\"disconnect\",")
      && bleHandler.contains("@\"services\", @\"read\", @\"write\", nil];")
      && bleHandler.contains("return noff_run_serialized(bleLock, 90, TOOL_NAME, subcmd, stdout_fd, compact, quiet,"))
check("each of them is dispatched inside the lock",
      ["cmd_status(", "cmd_scan(", "cmd_connect(", "cmd_disconnect(", "cmd_services(", "cmd_read(", "cmd_write("].allSatisfy { call in
          guard let lock = bleHandler.range(of: "noff_run_serialized(bleLock"), let use = bleHandler.range(of: call),
                let notify = bleHandler.range(of: "return cmd_notify(") else { return false }
          return lock.lowerBound < use.lowerBound && use.lowerBound < notify.lowerBound
      })
check("notify stays outside the lock (it can run until Ctrl-C)",
      { guard let end = bleHandler.range(of: "            return NOFF_EXIT_ERROR;\n        });\n    }"),
              let notify = bleHandler.range(of: "return cmd_notify(") else { return false }
        return end.upperBound <= notify.lowerBound && !bleHandler.contains("@\"notify\", nil]") }())

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
