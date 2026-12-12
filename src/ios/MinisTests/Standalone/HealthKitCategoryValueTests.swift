#!/usr/bin/env swift
// [FIX-261030-13] `apple-healthkit log` saved every enum category value as its
// position in the `values` list instead of the HealthKit raw value, so a
// "moderate" headache was stored as mild, menstrual "medium" as light, sleep
// "deep" as REM and "present" as not present. The per-type enum maps existed
// but sat behind an index loop that returned first.
//
//   [1] the shipping categoryValueMap / resolveCategoryValue, compiled into an
//       ObjC harness against the macOS HealthKit SDK: every listed name and its
//       numeric index resolve to the HealthKit enum; junk is rejected
//   [2] source guard: no index-returning loop left in front of the maps
//
// Run: swift HealthKitCategoryValueTests.swift   (needs clang)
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
guard let block = between(hk, "// BEGIN HKCategoryValues", "// END HKCategoryValues") else {
    print("❌ HKCategoryValues block not found"); exit(1)
}

print("[1] category values resolve to the HealthKit enum")
let harness = """
#import <Foundation/Foundation.h>
#import <HealthKit/HealthKit.h>
\(block)
static int fails = 0;
#define CHECK(label, cond) do { if (cond) printf("  ✅ %s\\n", label); else { printf("  FAIL %s\\n", label); fails++; } } while (0)
static NSDictionary *info(NSString *ident, NSArray *values) { return @{@"id": ident, @"values": values}; }
static NSInteger resolve(NSDictionary *i, NSString *v, BOOL *ok) {
    NSInteger out = -999; NSString *err = nil;
    *ok = resolveCategoryValue(i, v, &out, &err);
    return out;
}
static BOOL all(NSDictionary *i, NSDictionary<NSString *, NSNumber *> *expected) {
    NSArray *values = i[@"values"];
    for (NSUInteger idx = 0; idx < values.count; idx++) {
        NSString *name = values[idx];
        NSInteger want = expected[name].integerValue;
        BOOL ok1 = NO, ok2 = NO, ok3 = NO;
        NSInteger byName = resolve(i, name, &ok1);
        NSInteger byUpper = resolve(i, name.uppercaseString, &ok2);
        NSInteger byIndex = resolve(i, [NSString stringWithFormat:@"%lu", (unsigned long)idx], &ok3);
        if (!expected[name] || !ok1 || !ok2 || !ok3 || byName != want || byUpper != want || byIndex != want) {
            printf("    %s: name=%ld upper=%ld index=%ld want=%ld\\n", name.UTF8String,
                   (long)byName, (long)byUpper, (long)byIndex, (long)want);
            return NO;
        }
    }
    return YES;
}
int main(void) {
    @autoreleasepool {
        NSArray *severity = @[@"not-present", @"mild", @"moderate", @"severe"];
        NSArray *presence = @[@"not-present", @"present"];
        CHECK("symptoms (headache): not-present/mild/moderate/severe = 1/2/3/4",
              all(info(HKCategoryTypeIdentifierHeadache, severity), @{
                  @"not-present": @(HKCategoryValueSeverityNotPresent), @"mild": @(HKCategoryValueSeverityMild),
                  @"moderate": @(HKCategoryValueSeverityModerate), @"severe": @(HKCategoryValueSeveritySevere)}));
        CHECK("presence (lactation): present = 0, not-present = 1",
              all(info(HKCategoryTypeIdentifierLactation, presence), @{
                  @"not-present": @(HKCategoryValuePresenceNotPresent), @"present": @(HKCategoryValuePresencePresent)}));
        CHECK("menstrual-flow: medium = 3 (was saved as 2 = light)",
              all(info(HKCategoryTypeIdentifierMenstrualFlow, @[@"unspecified", @"light", @"medium", @"heavy"]), @{
                  @"unspecified": @(HKCategoryValueMenstrualFlowUnspecified), @"light": @(HKCategoryValueMenstrualFlowLight),
                  @"medium": @(HKCategoryValueMenstrualFlowMedium), @"heavy": @(HKCategoryValueMenstrualFlowHeavy)}));
        CHECK("sleep: inBed/asleep/awake/rem/core/deep",
              all(info(HKCategoryTypeIdentifierSleepAnalysis, @[@"inBed", @"asleep", @"awake", @"rem", @"core", @"deep"]), @{
                  @"inBed": @(HKCategoryValueSleepAnalysisInBed), @"asleep": @(HKCategoryValueSleepAnalysisAsleepUnspecified),
                  @"awake": @(HKCategoryValueSleepAnalysisAwake), @"rem": @(HKCategoryValueSleepAnalysisAsleepREM),
                  @"core": @(HKCategoryValueSleepAnalysisAsleepCore), @"deep": @(HKCategoryValueSleepAnalysisAsleepDeep)}));
        CHECK("ovulation-test",
              all(info(HKCategoryTypeIdentifierOvulationTestResult, @[@"negative", @"luteinizing-hormone-surge", @"indeterminate", @"estrogen-surge"]), @{
                  @"negative": @(HKCategoryValueOvulationTestResultNegative),
                  @"luteinizing-hormone-surge": @(HKCategoryValueOvulationTestResultLuteinizingHormoneSurge),
                  @"indeterminate": @(HKCategoryValueOvulationTestResultIndeterminate),
                  @"estrogen-surge": @(HKCategoryValueOvulationTestResultEstrogenSurge)}));
        CHECK("cervical-mucus",
              all(info(HKCategoryTypeIdentifierCervicalMucusQuality, @[@"dry", @"sticky", @"creamy", @"watery", @"egg-white"]), @{
                  @"dry": @(HKCategoryValueCervicalMucusQualityDry), @"sticky": @(HKCategoryValueCervicalMucusQualitySticky),
                  @"creamy": @(HKCategoryValueCervicalMucusQualityCreamy), @"watery": @(HKCategoryValueCervicalMucusQualityWatery),
                  @"egg-white": @(HKCategoryValueCervicalMucusQualityEggWhite)}));
        CHECK("contraceptive",
              all(info(HKCategoryTypeIdentifierContraceptive, @[@"unspecified", @"implant", @"injection", @"iud", @"intravaginal-ring", @"oral", @"patch"]), @{
                  @"unspecified": @(HKCategoryValueContraceptiveUnspecified), @"implant": @(HKCategoryValueContraceptiveImplant),
                  @"injection": @(HKCategoryValueContraceptiveInjection), @"iud": @(HKCategoryValueContraceptiveIntrauterineDevice),
                  @"intravaginal-ring": @(HKCategoryValueContraceptiveIntravaginalRing), @"oral": @(HKCategoryValueContraceptiveOral),
                  @"patch": @(HKCategoryValueContraceptivePatch)}));
        NSDictionary *test3 = @{@"negative": @1, @"positive": @2, @"indeterminate": @3};
        CHECK("pregnancy-test", all(info(HKCategoryTypeIdentifierPregnancyTestResult, @[@"negative", @"positive", @"indeterminate"]), test3));
        CHECK("progesterone-test", all(info(HKCategoryTypeIdentifierProgesteroneTestResult, @[@"negative", @"positive", @"indeterminate"]), test3));
        CHECK("apple-stand-hour: stood = 0, idle = 1",
              all(info(HKCategoryTypeIdentifierAppleStandHour, @[@"idle", @"stood"]), @{
                  @"idle": @(HKCategoryValueAppleStandHourIdle), @"stood": @(HKCategoryValueAppleStandHourStood)}));
        CHECK("walking-steadiness-event",
              all(info(HKCategoryTypeIdentifierAppleWalkingSteadinessEvent, @[@"initial-low", @"initial-very-low", @"repeat-low", @"repeat-very-low"]), @{
                  @"initial-low": @(HKCategoryValueAppleWalkingSteadinessEventInitialLow),
                  @"initial-very-low": @(HKCategoryValueAppleWalkingSteadinessEventInitialVeryLow),
                  @"repeat-low": @(HKCategoryValueAppleWalkingSteadinessEventRepeatLow),
                  @"repeat-very-low": @(HKCategoryValueAppleWalkingSteadinessEventRepeatVeryLow)}));

        NSDictionary *flow = info(HKCategoryTypeIdentifierMenstrualFlow, @[@"unspecified", @"light", @"medium", @"heavy"]);
        BOOL ok = YES;
        resolve(flow, @"bogus", &ok);   CHECK("unknown name is rejected", !ok);
        resolve(flow, @"4", &ok);       CHECK("index past the end is rejected", !ok);
        resolve(flow, @"-1", &ok);      CHECK("negative index is rejected", !ok);
        resolve(flow, @"1.5", &ok);     CHECK("fractional index is rejected", !ok);
        resolve(flow, @"", &ok);        CHECK("empty value is rejected", !ok);
        NSInteger raw = resolve(@{@"id": HKCategoryTypeIdentifierMindfulSession}, @"0", &ok);
        CHECK("types without a vocabulary still take the raw integer", ok && raw == 0);
    }
    return fails;
}
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hk-catvalues-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("h.m"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wno-unused-function",
                                         "-mmacosx-version-min=14.0",
                                         "-framework", "Foundation", "-framework", "HealthKit", src.path, "-o", bin])
check("categoryValueMap / resolveCategoryValue compile in an ObjC harness", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("every category value check passes", status == 0 && !out.contains("FAIL "))
}

print("[2] source guard")
let resolver = block.range(of: "static BOOL resolveCategoryValue(").map { String(block[$0.lowerBound...]) } ?? ""
check("the resolved value comes from categoryValueMap, not the list index",
      resolver.contains("categoryValueMap(info[@\"id\"], validValues)") && !resolver.contains("*outValue = (NSInteger)i;"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
