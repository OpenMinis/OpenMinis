#!/usr/bin/env swift
// [FIX-261030-13] `apple-healthkit log --type menstrual-flow` always failed:
// HealthKit requires HKMetadataKeyMenstrualCycleStart on menstrual flow, the
// CLI had no way to pass metadata, and every unknown option was silently
// dropped, so each attempt (--meta, --cycle-start, ...) hit the same error.
//
//   [1] the shipping hk_parse_log_args / hk_log_missing_metadata_message,
//       compiled into an ObjC harness: the reporter's cases A-F, --meta value
//       typing and validation, --cycle-start, unknown options, old options
//   [2] source guards: cmd_log parses first and both sample constructors get
//       the metadata
//
// Run: swift HealthKitLogArgsTests.swift   (needs clang)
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

let hk = source("NativeOffloads/HealthKitOffload.m")
guard let block = between(hk, "// BEGIN HKLogArgs", "// END HKLogArgs") else {
    print("❌ HKLogArgs block not found"); exit(1)
}

print("[1] log argument parsing")
let harness = """
#import <Foundation/Foundation.h>
#import <HealthKit/HealthKit.h>
#include <dlfcn.h>
#include <math.h>
\(block)
static int fails = 0;
#define CHECK(label, cond) do { if (cond) printf("  ✅ %s\\n", label); else { printf("  FAIL %s\\n", label); fails++; } } while (0)

// Parse "apple-healthkit <args...>" the way the kernel hands argv to the handler.
static NSString *lastError;
static NSDictionary *parse(NSArray<NSString *> *args) {
    int argc = (int)args.count + 1;
    char **argv = calloc(argc + 1, sizeof(char *));
    argv[0] = strdup("apple-healthkit");
    for (int i = 1; i < argc; i++) argv[i] = strdup(args[i - 1].UTF8String);
    NSString *err = nil;
    NSDictionary *r = hk_parse_log_args(argc, argv, &err);
    for (int i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    lastError = err;
    if (!r) printf("    -> error: %s\\n", err.UTF8String);
    return r;
}
static NSString *json(id obj) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingSortedKeys error:nil];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static BOOL isBool(id v) { return v == (id)kCFBooleanTrue || v == (id)kCFBooleanFalse; }

int main(void) {
    @autoreleasepool {
        NSString *cs = HKMetadataKeyMenstrualCycleStart;   // stored name: HKMenstrualCycleStart
        printf("  (HKMetadataKeyMenstrualCycleStart is stored as \\"%s\\")\\n", cs.UTF8String);
        NSArray *flow = @[@"log", @"--type", @"menstrual-flow", @"--value", @"medium", @"--date", @"2026-10-28"];

        // ── The reporter's cases ──
        NSDictionary *a = parse([flow arrayByAddingObjectsFromArray:@[@"--meta", @"HKMetadataKeyMenstrualCycleStart=false"]]);
        CHECK("A: --meta HKMetadataKeyMenstrualCycleStart=false -> boolean false under HealthKit's stored key",
              a && [a[@"metadata"][cs] isEqual:@NO] && isBool(a[@"metadata"][cs]) && [a[@"metadata"] count] == 1
              && !hk_log_missing_metadata_message(a[@"--type"], a[@"metadata"]));
        CHECK("A: serialises as JSON false", a && [json(a[@"metadata"]) isEqualToString:@"{\\"HKMenstrualCycleStart\\":false}"]);
        NSDictionary *b = parse([flow arrayByAddingObjectsFromArray:@[@"--cycle-start", @"false"]]);
        CHECK("B: --cycle-start false -> same metadata as A",
              b && [b[@"metadata"] isEqual:a[@"metadata"]] && [b[@"cycle_start_given"] boolValue]
              && !hk_log_missing_metadata_message(b[@"--type"], b[@"metadata"]));
        NSDictionary *c = parse(flow);
        NSString *cMsg = c ? hk_log_missing_metadata_message(c[@"--type"], c[@"metadata"]) : nil;
        printf("    C message: %s\\n", cMsg.UTF8String);
        CHECK("C: no metadata -> actionable error naming --cycle-start and --meta",
              cMsg && [cMsg containsString:@"--cycle-start true"] && [cMsg containsString:@"--cycle-start false"]
              && [cMsg containsString:@"--meta HKMetadataKeyMenstrualCycleStart"]);
        CHECK("D: --meta 'foo={\\"a\\":1}' -> rejected as JSON",
              !parse(@[@"log", @"--type", @"weight", @"--value", @"75.5", @"--meta", @"foo={\\"a\\":1}"])
              && [lastError containsString:@"looks like JSON"]);
        CHECK("E: --bogus-flag x -> unknown option: --bogus-flag",
              !parse(@[@"log", @"--type", @"weight", @"--value", @"75.5", @"--bogus-flag", @"x"])
              && [lastError hasPrefix:@"unknown option: --bogus-flag"]);
        NSDictionary *f = parse(@[@"log", @"--type", @"weight", @"--value", @"75.5"]);
        CHECK("F: plain quantity log -> parses, no metadata, nothing required",
              f && [f[@"--type"] isEqual:@"weight"] && [f[@"--value"] isEqual:@"75.5"] && [f[@"metadata"] count] == 0
              && !hk_log_missing_metadata_message(@"weight", f[@"metadata"]));

        // ── --meta typing ──
        NSDictionary *m = parse(@[@"log", @"--type", @"weight", @"--value", @"1",
            @"--meta", @"t=TRUE", @"--meta", @"f=False", @"--meta", @"i=42", @"--meta", @"n=-7",
            @"--meta", @"d=-1.5", @"--meta", @"e=1e3", @"--meta", @"s=abc", @"--meta", @"z=007",
            @"--meta", @"sp=a b=c", @"--meta", @"big=12345678901234567890"]);
        NSDictionary *md = m[@"metadata"];
        CHECK("repeated --meta keeps every key", md.count == 10);
        CHECK("true/false (any case) -> boolean", isBool(md[@"t"]) && [md[@"t"] boolValue] && isBool(md[@"f"]) && ![md[@"f"] boolValue]);
        CHECK("integers -> integer numbers", [md[@"i"] isEqual:@42] && [md[@"n"] isEqual:@(-7)] && [md[@"z"] isEqual:@7]
              && !isBool(md[@"i"]) && strcmp([md[@"i"] objCType], "q") == 0);
        CHECK("decimals -> double numbers", [md[@"d"] isEqual:@(-1.5)] && [md[@"e"] isEqual:@1000.0] && strcmp([md[@"d"] objCType], "d") == 0);
        CHECK("anything else -> string, value split at the first '='",
              [md[@"s"] isEqual:@"abc"] && [md[@"sp"] isEqual:@"a b=c"]);
        CHECK("an integer too long for 64 bits becomes a double", [md[@"big"] isKindOfClass:[NSNumber class]] && strcmp([md[@"big"] objCType], "d") == 0);
        NSDictionary *k = parse(@[@"log", @"--type", @"blood-glucose", @"--value", @"105",
            @"--meta", @"HKMetadataKeyBloodGlucoseMealTime=1", @"--meta", @"com.example.note=fasting"]);
        CHECK("Apple constant names map to the stored key; custom keys pass through",
              [k[@"metadata"][HKMetadataKeyBloodGlucoseMealTime] isEqual:@1] && [k[@"metadata"][@"com.example.note"] isEqual:@"fasting"]
              && !k[@"metadata"][@"HKMetadataKeyBloodGlucoseMealTime"]);

        // ── --meta validation ──
        NSArray *w = @[@"log", @"--type", @"weight", @"--value", @"1", @"--meta"];
        CHECK("JSON array rejected", !parse([w arrayByAddingObject:@"k=[1,2]"]) && [lastError containsString:@"looks like JSON"]);
        CHECK("missing '=' rejected", !parse([w arrayByAddingObject:@"justakey"]) && [lastError containsString:@"expects KEY=VALUE"]);
        CHECK("empty key rejected", !parse([w arrayByAddingObject:@"=x"]) && [lastError containsString:@"empty key"]);
        CHECK("empty value rejected", !parse([w arrayByAddingObject:@"k="]) && [lastError containsString:@"empty value"]);
        CHECK("key with spaces rejected", !parse([w arrayByAddingObject:@"a b=1"]) && [lastError containsString:@"may only contain"]);
        CHECK("unknown HKMetadataKey constant rejected",
              !parse([w arrayByAddingObject:@"HKMetadataKeyNoSuchThing=1"]) && [lastError containsString:@"not a HealthKit metadata key"]);
        CHECK("same key twice rejected (also via its stored name)",
              !parse([w arrayByAddingObjectsFromArray:@[@"k=1", @"--meta", @"k=2"]]) && [lastError containsString:@"more than once"]
              && !parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--meta", @"HKMetadataKeyMenstrualCycleStart=true",
                          @"--meta", @"HKMenstrualCycleStart=true"]));
        CHECK("--meta without a value rejected", !parse(w) && [lastError isEqualToString:@"option --meta requires a value"]);

        // ── --cycle-start ──
        NSDictionary *yes = parse([flow arrayByAddingObjectsFromArray:@[@"--cycle-start", @"TRUE"]]);
        CHECK("--cycle-start TRUE -> boolean true", [yes[@"metadata"][cs] isEqual:@YES] && isBool(yes[@"metadata"][cs]));
        CHECK("--cycle-start yes/1 accepted", [parse([flow arrayByAddingObjectsFromArray:@[@"--cycle-start", @"yes"]])[@"metadata"][cs] boolValue]
              && [parse([flow arrayByAddingObjectsFromArray:@[@"--cycle-start", @"1"]])[@"metadata"][cs] boolValue]);
        CHECK("--cycle-start maybe -> rejected",
              !parse([flow arrayByAddingObjectsFromArray:@[@"--cycle-start", @"maybe"]]) && [lastError containsString:@"expects true or false"]);
        CHECK("--cycle-start on another type -> rejected",
              !parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--cycle-start", @"true"])
              && [lastError containsString:@"only applies to --type menstrual-flow"]);
        CHECK("--cycle-start and --meta disagreeing -> conflict",
              !parse([flow arrayByAddingObjectsFromArray:@[@"--meta", @"HKMetadataKeyMenstrualCycleStart=true", @"--cycle-start", @"false"]])
              && [lastError containsString:@"conflicts"]);
        CHECK("--cycle-start and --meta agreeing -> fine",
              [parse([flow arrayByAddingObjectsFromArray:@[@"--meta", @"HKMetadataKeyMenstrualCycleStart=true", @"--cycle-start", @"true"]])[@"metadata"][cs] boolValue]);
        CHECK("Menstrual-Flow type name is case-insensitive for --cycle-start",
              parse(@[@"log", @"--type", @"Menstrual-Flow", @"--value", @"light", @"--cycle-start", @"false"]) != nil);

        // ── Unknown options and stray arguments ──
        CHECK("unknown option error lists what log accepts",
              !parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--metadata", @"x"])
              && [lastError containsString:@"--meta KEY=VALUE"]);
        CHECK("bare unknown flag rejected", !parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--force"])
              && [lastError hasPrefix:@"unknown option: --force"]);
        CHECK("--meta=K=V points at the spaced form",
              !parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--meta=a=1"]) && [lastError containsString:@"write it as '--meta a=1'"]);
        CHECK("positional KEY=VALUE -> unexpected argument, pointing at --meta",
              !parse([flow arrayByAddingObject:@"HKMetadataKeyMenstrualCycleStart=false"])
              && [lastError containsString:@"unexpected argument"] && [lastError containsString:@"--meta HKMetadataKeyMenstrualCycleStart=false"]);
        CHECK("--type with no value -> requires a value",
              !parse(@[@"log", @"--value", @"1", @"--type"]) && [lastError isEqualToString:@"option --type requires a value"]);

        // ── Old options keep working ──
        NSDictionary *old = parse(@[@"--compact", @"log", @"-q", @"--type", @"sleep", @"--value", @"deep",
            @"--start", @"2024-01-01T23:00", @"--end", @"2024-01-02T07:00", @"--quiet"]);
        CHECK("--type/--value/--start/--end and --compact/-q/--quiet, flags before the subcommand too",
              [old[@"--type"] isEqual:@"sleep"] && [old[@"--value"] isEqual:@"deep"]
              && [old[@"--start"] isEqual:@"2024-01-01T23:00"] && [old[@"--end"] isEqual:@"2024-01-02T07:00"]);
        NSDictionary *neg = parse(@[@"log", @"--type", @"weight", @"--value", @"-5", @"--date", @"-2h"]);
        CHECK("values starting with '-' are values, not options", [neg[@"--value"] isEqual:@"-5"] && [neg[@"--date"] isEqual:@"-2h"]);
        NSDictionary *dup = parse(@[@"log", @"--type", @"weight", @"--value", @"70", @"--value", @"80"]);
        CHECK("first occurrence wins, as noff_find_arg did", [dup[@"--value"] isEqual:@"70"]);
        CHECK("a value that is literally 'log' is still a value",
              [parse(@[@"log", @"--type", @"weight", @"--value", @"1", @"--meta", @"src=log"])[@"metadata"][@"src"] isEqual:@"log"]);

        // ── Required keys ──
        NSString *ins = hk_log_missing_metadata_message(@"insulin-delivery", @{});
        CHECK("insulin-delivery without its reason -> message with 1 = basal / 2 = bolus",
              [ins containsString:@"HKMetadataKeyInsulinDeliveryReason=1"] && [ins containsString:@"bolus"]);
        CHECK("insulin-delivery with --meta HKMetadataKeyInsulinDeliveryReason=2 -> nothing missing",
              !hk_log_missing_metadata_message(@"insulin-delivery",
                  parse(@[@"log", @"--type", @"insulin-delivery", @"--value", @"4",
                          @"--meta", @"HKMetadataKeyInsulinDeliveryReason=2"])[@"metadata"]));
    }
    return fails;
}
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hk-logargs-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("h.m"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wno-unused-function",
                                         "-mmacosx-version-min=14.0",
                                         "-framework", "Foundation", "-framework", "HealthKit", src.path, "-o", bin])
check("hk_parse_log_args compiles in an ObjC harness", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("every parsing check passes", status == 0 && !out.contains("FAIL "))
}

print("[2] source guards")
let cmdLog = between(hk, "static int cmd_log(", "#pragma mark - delete") ?? ""
check("cmd_log parses its arguments before anything else",
      { guard let parse = cmdLog.range(of: "hk_parse_log_args(argc, argv, &argErr)"),
              let bp = cmdLog.range(of: "blood-pressure-systolic") else { return false }
        return parse.lowerBound < bp.lowerBound }())
check("cmd_log reads options only through the parser", !cmdLog.contains("noff_find_arg"))
check("required metadata is checked before authorization",
      { guard let need = cmdLog.range(of: "hk_log_missing_metadata_message(typeName, metadata)"),
              let auth = cmdLog.range(of: "requestHealthKitAccessResult") else { return false }
        return need.lowerBound < auth.lowerBound }())
check("both sample constructors receive the metadata",
      cmdLog.contains("endDate:sampleDate\n                                                     metadata:sampleMetadata];")
      && cmdLog.contains("endDate:endDate\n                                                     metadata:sampleMetadata];"))
check("help documents --meta, --cycle-start, required keys and the code 6 hint",
      hk.contains("--meta KEY=VALUE     Attach HealthKit metadata") && hk.contains("--cycle-start true|false\\n")
      && hk.contains("menstrual-flow    HKMetadataKeyMenstrualCycleStart") && hk.contains("(HKError code 6)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
