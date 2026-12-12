#!/usr/bin/env swift
// [T-calendar-store-serial] Field report: the agent created six calendar
// events with six parallel `apple-calendar create` calls; all six ran to the
// 15 min shell timeout and one event was saved. Reproduced on iPadOS 26
// (vphone): of 6 concurrent creates 2 returned and 4 never did, and after that
// every calendar command - `list` included - hung until the app restarted.
// Alone, a create takes 0.07 s. Each command called
// -saveEvent:span:commit:YES on the one shared EKEventStore from its own
// thread, with nothing serializing them.
//
//   [1] the shipping CalendarStoreSerial block, compiled into an ObjC harness:
//       24 threads never run a command body at the same time, results are
//       returned, the lock is released when a body throws, and a command that
//       cannot get the lock answers `busy` instead of waiting forever
//   [2] source guards: both tools dispatch every command through it
//
// Run: swift CalendarStoreSerialTests.swift   (needs clang)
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

let calendar = source("NativeOffloads/CalendarOffload.m")
let reminders = source("NativeOffloads/RemindersOffload.m")
guard var block = between(calendar, "// BEGIN CalendarStoreSerial", "// END CalendarStoreSerial") else {
    print("❌ CalendarStoreSerial block not found"); exit(1)
}
check("the wait for the lock is bounded (120 s)", block.contains("static const NSTimeInterval kStoreLockWait = 120;"))
// The harness cannot wait two minutes for the busy path.
block = block.replacingOccurrences(of: "kStoreLockWait = 120;", with: "kStoreLockWait = 0.4;")

let harness = """
#import <Foundation/Foundation.h>
#import <stdatomic.h>
// Stand-ins for NativeOffloadUtils.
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

        // 24 commands at once: never two bodies inside together.
        __block atomic_int inside = 0, maxInside = 0, ran = 0, sum = 0;
        dispatch_group_t g = dispatch_group_create();
        dispatch_queue_t q = dispatch_queue_create("t", DISPATCH_QUEUE_CONCURRENT);
        for (int i = 0; i < 24; i++) {
            dispatch_group_async(g, q, ^{
                int rc = calendar_store_serialized(@"apple-calendar", @"create", 1, YES, NO, ^int{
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
        CHECK("24 concurrent commands all ran", atomic_load(&ran) == 24);
        CHECK("never two command bodies at the same time", atomic_load(&maxInside) == 1);
        CHECK("each command's own exit code is returned", atomic_load(&sum) == (23 * 24) / 2);
        CHECK("nothing was reported busy", emitted.count == 0);

        // A body that throws releases the lock.
        @try {
            calendar_store_serialized(@"apple-calendar", @"create", 1, YES, NO, ^int{
                @throw [NSException exceptionWithName:@"X" reason:@"boom" userInfo:nil];
            });
        } @catch (NSException *e) {}
        CHECK("the lock is released when a command throws",
              calendar_store_serialized(@"apple-calendar", @"list", 1, YES, NO, ^int{ return 7; }) == 7);

        // One command stuck (as EventKit was): the next one gives up with `busy`.
        dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
        dispatch_group_async(g, q, ^{
            calendar_store_serialized(@"apple-calendar", @"create", 1, YES, NO, ^int{
                dispatch_semaphore_signal(entered);
                dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
                return 0;
            });
        });
        dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);
        __block BOOL bodyRan = NO;
        NSDate *t0 = [NSDate date];
        int rc = calendar_store_serialized(@"apple-reminders", @"list", 1, YES, NO, ^int{ bodyRan = YES; return 0; });
        NSTimeInterval waited = -[t0 timeIntervalSinceNow];
        CHECK("a command behind a stuck one gives up after the bounded wait", waited >= 0.35 && waited < 5);
        CHECK("it does not run its body", !bodyRan && rc == NOFF_EXIT_NOT_AVAILABLE);
        NSDictionary *err = emitted.lastObject;
        CHECK("it answers a `busy` JSON error for its own tool and action",
              emitted.count == 1 && [err[@"error"][@"code"] isEqualToString:@"busy"]
              && [err[@"tool"] isEqualToString:@"apple-reminders"] && [err[@"action"] isEqualToString:@"list"]);
        CHECK("the message tells the model what to do",
              [err[@"error"][@"message"] containsString:@"one at a time"]);
        dispatch_semaphore_signal(release);
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        CHECK("once the stuck command ends, commands run again",
              calendar_store_serialized(@"apple-calendar", @"list", 1, YES, NO, ^int{ return 3; }) == 3);
    }
    return fails;
}
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cal-serial-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("h.m"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wno-unused-function",
                                         "-framework", "Foundation", src.path, "-o", bin])
check("block compiles in an ObjC harness", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("serialization checks all pass", status == 0 && !out.contains("FAIL "))
}

print("[2] source guards")
let calHandler = between(calendar, "static int calendar_handler(", "void calendar_offload_register(void) {") ?? ""
check("apple-calendar runs every command through the lock",
      calHandler.contains("return calendar_store_serialized(TOOL_NAME, subcmd, stdout_fd, compact, quiet, ^int{")
      && ["cmd_list(", "cmd_freebusy(", "cmd_calendars(", "cmd_create(", "cmd_update(", "cmd_delete(",
          "calendar_cmd_remind(", "calendar_cmd_update_reminder(", "calendar_cmd_complete_reminder(",
          "calendar_cmd_delete_reminder(", "calendar_cmd_reminders("].allSatisfy { call in
              guard let lock = calHandler.range(of: "calendar_store_serialized("),
                    let use = calHandler.range(of: call) else { return false }
              return lock.lowerBound < use.lowerBound
          })
let remHandler = between(reminders, "static int reminders_handler(", "\n}\n") ?? ""
check("apple-reminders shares the same lock for every command",
      remHandler.contains("return calendar_store_serialized(TOOL_NAME, subcmd, stdout_fd, compact, quiet, ^int{")
      && ["calendar_cmd_reminders(", "calendar_cmd_reminder_lists(", "calendar_cmd_read_reminder(", "calendar_cmd_remind(",
          "calendar_cmd_update_reminder(", "calendar_cmd_complete_reminder(", "calendar_cmd_delete_reminder("].allSatisfy { call in
              guard let lock = remHandler.range(of: "calendar_store_serialized("),
                    let use = remHandler.range(of: call) else { return false }
              return lock.lowerBound < use.lowerBound
          })
check("--help and a missing command do not take the lock",
      { guard let help = calHandler.range(of: "noff_emit_help(stderr_fd, HELP_TEXT);"),
              let lock = calHandler.range(of: "calendar_store_serialized(") else { return false }
        return help.lowerBound < lock.lowerBound }())
check("one lock, declared for RemindersOffload",
      calendar.components(separatedBy: "[[NSLock alloc] init]").count - 1 == 1
      && source("NativeOffloads/CalendarOffload.h").contains("int calendar_store_serialized(NSString *tool, NSString *action, int stdout_fd,"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
