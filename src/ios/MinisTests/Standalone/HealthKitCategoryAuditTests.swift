#!/usr/bin/env swift
// [FEAT-261030-06] `apple-healthkit audit-category-samples`: which category
// samples Minis wrote may hold the list-position value builds before
// FIX-261030-13 stored instead of the HealthKit enum.
//
//   [1] the shipping HKCategoryValues + HKCategoryAudit blocks, compiled
//       against the macOS HealthKit SDK: every value of menstrual flow,
//       sleep, presence and severity, out-of-range values, 0, a type
//       without names, an unknown type, a sample older than the window,
//       and the text report
//   [2] source guards: the command only reads (no save / delete), only
//       Minis' own samples, is dispatched and documented
//
// Run: swift HealthKitCategoryAuditTests.swift   (needs clang)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
guard let values = between(hk, "// BEGIN HKCategoryValues", "// END HKCategoryValues"),
      let audit = between(hk, "// BEGIN HKCategoryAudit", "// END HKCategoryAudit") else {
    print("❌ HKCategoryValues / HKCategoryAudit block not found"); exit(1)
}

print("[1] verdicts (expected values come from the SDK's enums)")
let harness = """
#import <Foundation/Foundation.h>
#import <HealthKit/HealthKit.h>
\(values)
\(audit)
// "verdict|shows_as|legacy_meaning"
static NSString *v(NSString *catId, NSArray *vals, NSInteger stored, BOOL before) {
    NSDictionary *r = hk_category_audit_verdict(catId, @"t", vals, stored, before);
    id s = r[@"shows_as"], l = r[@"legacy_meaning"];
    return [NSString stringWithFormat:@"%@|%@|%@", r[@"verdict"], s == [NSNull null] ? @"-" : s, l == [NSNull null] ? @"-" : l];
}
int main(void) {
    @autoreleasepool {
        NSArray *flow = @[@"unspecified", @"light", @"medium", @"heavy"];
        NSString *F = HKCategoryTypeIdentifierMenstrualFlow;
        printf("flowLight=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowLight, NO).UTF8String);
        printf("flowMedium=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowMedium, NO).UTF8String);
        printf("flowUnspecified=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowUnspecified, NO).UTF8String);
        printf("flowHeavy=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowHeavy, NO).UTF8String);
        printf("flowZero=%s\\n", v(F, flow, 0, NO).UTF8String);
        printf("flowNone=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowNone, NO).UTF8String);
        printf("flowNegative=%s\\n", v(F, flow, -1, NO).UTF8String);
        NSArray *sleep = @[@"inBed", @"asleep", @"awake", @"rem", @"core", @"deep"];
        NSString *S = HKCategoryTypeIdentifierSleepAnalysis;
        for (NSInteger i = 0; i <= 5; i++) printf("sleep%ld=%s\\n", (long)i, v(S, sleep, i, NO).UTF8String);
        NSArray *presence = @[@"not-present", @"present"];
        NSString *P = HKCategoryTypeIdentifierLactation;
        printf("presencePresent=%s\\n", v(P, presence, HKCategoryValuePresencePresent, NO).UTF8String);
        printf("presenceNot=%s\\n", v(P, presence, HKCategoryValuePresenceNotPresent, NO).UTF8String);
        NSArray *sev = @[@"not-present", @"mild", @"moderate", @"severe"];
        NSString *H = HKCategoryTypeIdentifierHeadache;
        printf("sevModerate=%s\\n", v(H, sev, HKCategoryValueSeverityModerate, NO).UTF8String);
        printf("sevSevere=%s\\n", v(H, sev, HKCategoryValueSeveritySevere, NO).UTF8String);
        printf("sevZero=%s\\n", v(H, sev, 0, NO).UTF8String);
        printf("noNames=%s\\n", v(HKCategoryTypeIdentifierMindfulSession, nil, 0, NO).UTF8String);
        printf("unknownType=%s\\n", v(@"HKCategoryTypeIdentifierNotAType", @[@"a", @"b"], 1, NO).UTF8String);
        printf("beforeWindow=%s\\n", v(F, flow, HKCategoryValueMenstrualFlowLight, YES).UTF8String);
        NSDictionary *r = hk_category_audit_verdict(F, @"menstrual-flow", flow, HKCategoryValueMenstrualFlowLight, NO);
        printf("suggestion=%s\\n", [r[@"suggestion"] UTF8String]);
        printf("consistentSuggestion=%s\\n", hk_category_audit_verdict(F, @"menstrual-flow", flow, HKCategoryValueMenstrualFlowHeavy, NO)[@"suggestion"] == [NSNull null] ? "none" : "some");
        NSMutableDictionary *a = [r mutableCopy]; a[@"type"] = @"menstrual-flow"; a[@"start"] = @"2026-10-12T08:00:00+08:00";
        NSMutableDictionary *b = [hk_category_audit_verdict(S, @"sleep", sleep, 0, NO) mutableCopy]; b[@"type"] = @"sleep"; b[@"start"] = @"2026-10-11T23:00:00+08:00";
        NSString *text = hk_category_audit_render_text(@{@"days": @180, @"types_checked": @[@"menstrual-flow", @"sleep"],
            @"samples": @[a, b], @"summary": @{@"total": @2, @"suspect": @1, @"consistent": @1, @"cannot_verify": @0}});
        printf("TEXT<<\\n%sTEXT>>\\n", text.UTF8String);
    }
    return 0;
}
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hkaudit-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.m")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wno-unused-function",
                                         "-framework", "Foundation", "-framework", "HealthKit", file.path, "-o", exe])
check("the shipped blocks compile against the HealthKit SDK", cc == 0, ccOut)
if cc != 0 { exit(1) }
let output = run(exe, []).1
var o: [String: String] = [:]
for line in output.split(separator: "\n") {
    let p = line.split(separator: "=", maxSplits: 1).map(String.init)
    if p.count == 2 { o[p[0]] = p[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
check("menstrual flow 'light' (2): suspect, older builds meant 'medium' - the task's example", r("flowLight") == "suspect|light|medium", r("flowLight"))
check("menstrual flow 'medium' (3): suspect, meant 'heavy'", r("flowMedium") == "suspect|medium|heavy", r("flowMedium"))
check("menstrual flow 'unspecified' (1): suspect, meant 'light'", r("flowUnspecified") == "suspect|unspecified|light", r("flowUnspecified"))
check("menstrual flow 'heavy' (4): consistent - an older build could not store 4 (4 names)", r("flowHeavy") == "consistent|heavy|-", r("flowHeavy"))
check("0 value: not a menstrual flow value, but what older builds stored for 'unspecified' -> suspect", r("flowZero") == "suspect|-|unspecified", r("flowZero"))
check("a value outside both readings ('none' = 5, not in the list): cannot verify", r("flowNone") == "cannot_verify|-|-", r("flowNone"))
check("a negative value: cannot verify", r("flowNegative") == "cannot_verify|-|-", r("flowNegative"))
check("sleep inBed / asleep / awake (0-2): the same either way -> consistent",
      r("sleep0") == "consistent|inBed|inBed" && r("sleep1") == "consistent|asleep|asleep" && r("sleep2") == "consistent|awake|awake",
      "\(r("sleep0")) \(r("sleep1")) \(r("sleep2"))")
check("sleep 3 / 4 / 5: shows core / deep / rem, older builds meant rem / core / deep -> suspect",
      r("sleep3") == "suspect|core|rem" && r("sleep4") == "suspect|deep|core" && r("sleep5") == "suspect|rem|deep",
      "\(r("sleep3")) \(r("sleep4")) \(r("sleep5"))")
check("presence: present (SDK 0) and not-present (SDK 1) are each the other's list position -> both suspect",
      r("presencePresent") == "suspect|present|not-present" && r("presenceNot") == "suspect|not-present|present",
      "\(r("presencePresent")) \(r("presenceNot"))")
check("severity: moderate (3) suspect as 'severe'; severe (4) consistent; 0 suspect as 'not-present'",
      r("sevModerate") == "suspect|moderate|severe" && r("sevSevere") == "consistent|severe|-" && r("sevZero") == "suspect|-|not-present",
      "\(r("sevModerate")) \(r("sevSevere")) \(r("sevZero"))")
check("a type without named values (mindful session): cannot verify", r("noNames") == "cannot_verify|-|-", r("noNames"))
check("an unknown type: cannot verify (no value table), and no guess at an old meaning", r("unknownType") == "cannot_verify|-|-", r("unknownType"))
check("a sample older than the window: cannot verify (both readings still shown)", r("beforeWindow") == "cannot_verify|light|medium", r("beforeWindow"))
check("a suspect carries a Health-app suggestion naming what to check; a consistent one none",
      r("suggestion").contains("If you logged 'medium'") && r("suggestion").contains("Show All Data") && r("consistentSuggestion") == "none")
let text = between(output, "TEXT<<\n", "TEXT>>") ?? ""
check("text report: header, counts, the suspect with what older builds meant, the Health hint, read-only note",
      text.contains("last 180 days, category samples written by Minis (read only)")
      && text.contains("Checked 2 types: 2 samples - 1 suspect, 1 consistent, 0 cannot verify")
      && text.contains("SUSPECT") && text.contains("value 2 = light   older builds meant: medium")
      && text.contains("Health app > Browse") && text.hasSuffix("Nothing was changed: this command only reads.\n"), text)
check("the verdict never claims certainty (no 'definitely' / 'must be'; 'wrong' only as 'if it is wrong')",
      !audit.lowercased().contains("definitely") && !audit.contains("must be")
      && audit.components(separatedBy: "wrong").count - 1 == audit.components(separatedBy: "if it is wrong").count - 1
      && audit.contains("only a suspect"))

print("[2] source guards")
let cmd = between(hk, "static int cmd_audit_category_samples(", "// BEGIN KnownOptions") ?? ""
check("read only: no save, delete or write to HealthKit in the command",
      !cmd.isEmpty && !cmd.contains("saveObject") && !cmd.contains("deleteObject") && !cmd.contains("saveWithAuthRetry")
      && !cmd.contains("deleteObjectsOfType") && cmd.contains("requestHealthKitAccessResult(readTypes, nil, &authErr)"))
check("only samples this app wrote, within --days", cmd.contains("[HKQuery predicateForObjectsFromSource:[HKSource defaultSource]]")
      && cmd.contains("NSInteger days = daysStr ? daysStr.integerValue : 180;"))
check("only the types with named values (the ones the bug touched)", cmd.contains("if ([logCategoryTypeInfo(n)[@\"values\"] count] > 0) [names addObject:n];"))
check("text by default, JSON with --compact / --json / -q", cmd.contains("if (compact || quiet || json) {"))
check("dispatched, and in the help", hk.contains("if ([subcmd isEqualToString:@\"audit-category-samples\"])")
      && hk.contains("audit-category-samples  READ ONLY."))
check("its options (--days, --type) are on the tool's list, so the unknown-option check lets them through",
      (between(hk, "// BEGIN KnownOptions", "// END KnownOptions") ?? "").contains("@\"--days=\"")
      && (between(hk, "// BEGIN KnownOptions", "// END KnownOptions") ?? "").contains("@\"--type=\""))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
