#!/usr/bin/env swift
// [FEAT-261109-02, OpenMinis/OpenMinis#541] apple-bluetooth notify --stream.
//
// 1. compiles the shipping BLEStreamQueue block (BEGIN/END in
//    NativeOffloads/BluetoothOffload.m) with an Objective-C probe and checks
//    the JSONL event shapes, the per-session seq, the bounded queue and its
//    overflow, waiting / waking and the line format;
// 2. source guards: the CoreBluetooth callback only enqueues in stream mode,
//    the default batch output keeps its fields, write --session refuses a
//    stale session, the options and the abort hook are registered.
//
// Run: swift BLENotifyStreamTests.swift   (needs clang, macOS)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardized
let src = (try? String(contentsOf: root.appendingPathComponent("ios/NativeOffloads/BluetoothOffload.m"), encoding: .utf8)) ?? ""
guard let a = src.range(of: "// BEGIN BLEStreamQueue\n"), let b = src.range(of: "// END BLEStreamQueue") else {
    print("❌ BEGIN/END BLEStreamQueue not found"); exit(1)
}
let block = String(src[a.upperBound..<b.lowerBound])
let probe = #"""
#import <Foundation/Foundation.h>
"""# + block + #"""
static void p(const char *k, BOOL v) { printf("%s=%s\n", k, v ? "true" : "false"); }
static NSDictionary *parse(NSData *line) {
    return [NSJSONSerialization JSONObjectWithData:[line subdataWithRange:NSMakeRange(0, line.length - 1)] options:0 error:nil];
}
int main(void) { @autoreleasepool {
    BLEStreamQueue *q = [[BLEStreamQueue alloc] initWithSession:@"S-1" generation:7 device:@"DEV" service:@"180D"
                                                characteristic:@"2A37" capacity:3];
    NSDate *t = [NSDate dateWithTimeIntervalSince1970:1794199211.5];
    NSDictionary *ready = [q readyEventAt:t];
    NSSet *readyKeys = [NSSet setWithArray:@[@"type", @"session", @"generation", @"device", @"service", @"characteristic", @"ts"]];
    p("readyShape", [[NSSet setWithArray:ready.allKeys] isEqualToSet:readyKeys] && [ready[@"type"] isEqual:@"ready"]
      && [ready[@"generation"] isEqual:@7] && [ready[@"device"] isEqual:@"DEV"]);
    p("tsIso", [ready[@"ts"] hasSuffix:@"Z"] && [ready[@"ts"] containsString:@".500"]);
    p("push1", [q pushNotifyHex:@"0a0b" at:t]);
    p("push2", [q pushNotifyHex:@"0c" at:t]);
    p("push3", [q pushNotifyHex:@"" at:t]);
    p("push4Overflow", ![q pushNotifyHex:@"ff" at:t] && q.overflowed && q.pendingCount == 3 && q.lastSeq == 3);
    p("push5StillRefused", ![q pushNotifyHex:@"ff" at:t] && q.lastSeq == 3);
    NSArray *got = [q takeWaitingUntil:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    NSDictionary *n1 = got.firstObject;
    NSSet *notifyKeys = [NSSet setWithArray:@[@"type", @"session", @"generation", @"seq", @"ts", @"device", @"service", @"characteristic", @"value_hex"]];
    p("notifyShape", got.count == 3 && [[NSSet setWithArray:n1.allKeys] isEqualToSet:notifyKeys]
      && [n1[@"type"] isEqual:@"notify"] && [n1[@"value_hex"] isEqual:@"0a0b"] && [n1[@"session"] isEqual:@"S-1"]);
    p("seqFrom1", [got[0][@"seq"] isEqual:@1] && [got[1][@"seq"] isEqual:@2] && [got[2][@"seq"] isEqual:@3]);
    p("drained", q.pendingCount == 0);
    NSDictionary *closed = [q closedEventWithReason:@"duration"];
    p("closedShape", closed.count == 3 && [closed[@"type"] isEqual:@"closed"] && [closed[@"reason"] isEqual:@"duration"]);
    NSDictionary *err = [q errorEventWithCode:@"overflow" message:@"m"];
    p("errorShape", err.count == 4 && [err[@"type"] isEqual:@"error"] && [err[@"code"] isEqual:@"overflow"]);
    // Line: one compact object, newline, keys sorted, round-trips.
    NSData *line = [BLEStreamQueue lineForEvent:n1];
    NSString *text = [[NSString alloc] initWithData:line encoding:NSUTF8StringEncoding];
    p("lineOneLine", [text hasSuffix:@"\n"] && [[text substringToIndex:text.length - 1] rangeOfString:@"\n"].location == NSNotFound
      && ![text containsString:@" "]);
    p("lineSorted", [text hasPrefix:@"{\"characteristic\":\"2A37\",\"device\":\"DEV\",\"generation\":7,\"seq\":1,"]);
    p("lineRoundTrip", [parse(line) isEqualToDictionary:n1]);
    // A fresh queue: seq per session starts at 1 again; waiting without
    // events returns empty after the limit; a push wakes the waiter.
    BLEStreamQueue *q2 = [[BLEStreamQueue alloc] initWithSession:@"S-2" generation:8 device:@"DEV" service:@"180D"
                                                 characteristic:@"2A37" capacity:1024];
    NSDate *t0 = [NSDate date];
    p("emptyWait", [q2 takeWaitingUntil:[NSDate dateWithTimeIntervalSinceNow:0.15]].count == 0
      && [[NSDate date] timeIntervalSinceDate:t0] >= 0.12);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
        [q2 pushNotifyHex:@"01" at:[NSDate date]];
    });
    t0 = [NSDate date];
    NSArray *woke = [q2 takeWaitingUntil:[NSDate dateWithTimeIntervalSinceNow:5]];
    p("pushWakes", woke.count == 1 && [woke[0][@"seq"] isEqual:@1] && [[NSDate date] timeIntervalSinceDate:t0] < 2);
    // 1024 fit, the 1025th overflows.
    BLEStreamQueue *q3 = [[BLEStreamQueue alloc] initWithSession:@"S-3" generation:9 device:@"D" service:@"S"
                                                 characteristic:@"C" capacity:1024];
    BOOL all = YES;
    for (int i = 0; i < 1024; i++) all = all && [q3 pushNotifyHex:@"00" at:t];
    p("cap1024", all && ![q3 pushNotifyHex:@"00" at:t] && q3.overflowed && q3.pendingCount == 1024);
} return 0; }
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ble-stream-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainM = tmp.appendingPathComponent("main.m")
try! probe.write(to: mainM, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("probe").path
func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run()
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation", "-o", exe, mainM.path])
check("BLEStreamQueue compiles on its own (Foundation only)", cc == 0)
if cc != 0 { print(ccOut) }
let out = cc == 0 ? run(exe, []).1 : ""
func ok(_ k: String) -> Bool { out.contains("\(k)=true") }
check("ready: type, session, generation, device, service, characteristic, ts (ISO 8601, ms)", ok("readyShape") && ok("tsIso"))
check("notify: the spec's nine fields; value_hex as given", ok("notifyShape"))
check("seq counts from 1 per session, in order", ok("seqFrom1") && ok("pushWakes"))
check("bounded: the push past capacity is refused, marks overflow, keeps seq", ok("push1") && ok("push2") && ok("push3") && ok("push4Overflow") && ok("push5StillRefused"))
check("1024 events fit, the 1025th overflows", ok("cap1024"))
check("take drains the queue; an empty wait returns at its limit; a push wakes it", ok("drained") && ok("emptyWait") && ok("pushWakes"))
check("closed {type,session,reason} and error {type,session,code,message}", ok("closedShape") && ok("errorShape"))
check("each event is one compact line with sorted keys that parses back", ok("lineOneLine") && ok("lineSorted") && ok("lineRoundTrip"))

// Source guards on the handler.
check("stream mode: the CoreBluetooth callback only enqueues and returns",
      src.contains("if (stream) {\n            [stream pushNotifyHex:hex at:[NSDate date]];\n            return;\n        }"))
check("default batch output keeps its fields",
      src.contains("@\"duration_seconds\": @(elapsed),") && src.contains("@\"count\": @(samples.count),")
      && src.contains("@\"samples\": samples,") && src.contains("@\"timestamp\": [fmt stringFromDate:now],")
      && src.contains("noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @\"notify\", data), compact, quiet);"))
check("stream only with --stream; ready after the subscription is confirmed",
      src.contains("BOOL stream = noff_has_flag(argc, argv, \"--stream\");")
      && src.range(of: "if (stream) {\n        return cmd_notify_stream(")!.lowerBound > src.range(of: "Timed out waiting for subscription to activate.")!.lowerBound)
check("the stream ends on overflow, disconnect, guest signal, duration and a broken stdout, and always unsubscribes",
      src.contains("errorEventWithCode:@\"overflow\"") && src.contains("errorEventWithCode:@\"disconnected\"")
      && src.contains("closedEventWithReason:@\"duration\"") && src.contains("streamCancelReason(sig)")
      && src.contains("stdout is gone - unsubscribing") && src.contains("[peripheral setNotifyValue:NO forCharacteristic:characteristic];\n        });\n        dispatch_semaphore_wait(ble.notifyStateSem"))
check("write --session refuses a stale session", src.contains("stale_session: that notify --stream session has ended")
      && src.contains("stale_session: no notify --stream session is running."))
check("--stream and --session are known options; a guest stop signal reaches notify",
      src.contains("@\"--session=\", @\"--stream\"") && src.contains("native_offload_set_abort_handler(\"apple-bluetooth\", bluetooth_abort_requested);"))
check("notify is still outside the request lock (write can run during a stream)",
      src.contains("NSSet<NSString *> *requestCommands = [NSSet setWithObjects:@\"status\", @\"scan\", @\"connect\", @\"disconnect\",\n                                          @\"services\", @\"read\", @\"write\", nil];"))

try? FileManager.default.removeItem(at: tmp)
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
