#!/usr/bin/env swift
// [FEAT-261030-05] Unknown options on every native offload. noff_find_arg /
// noff_has_flag only look for what a tool asks about, so a typo or an option
// from another tool was silently ignored and the command ran without it. Each
// tool now lists the options it reads (its KnownOptions block) and its handler
// rejects anything else through noff_check_known_options.
//
//   [1] the shared checker (NativeOffloadUtils.m NoffKnownOptions), compiled
//       into an ObjC harness: valid, unknown, repeated, --key=value, short
//       options, -h / --help / --json, values that look like options, numbers
//   [2] real tools' lists, compiled from their sources: commands that ran
//       before still run (the traps: values starting with '-', short aliases,
//       wrapper helpers, option tables), an unknown option is rejected with the
//       standard message
//   [3] source guards: every registered tool is checked, except the pass-
//       throughs (ffmpeg, minis-bonjour's Swift parser, the DEBUG hang hook);
//       apple-healthkit log keeps its own parser; apple-reminders uses the
//       calendar helpers' list
//
// Run: swift OffloadKnownOptionsTests.swift   (needs clang)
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

let utils = source("NativeOffloads/NativeOffloadUtils.m")
guard let checker = between(utils, "// BEGIN NoffKnownOptions", "// END NoffKnownOptions") else {
    print("❌ NoffKnownOptions block not found"); exit(1)
}
// Each representative tool's list, renamed so they can sit in one harness.
func toolList(_ file: String, as name: String) -> String {
    guard let b = between(source("NativeOffloads/\(file)"), "// BEGIN KnownOptions", "// END KnownOptions") else {
        print("❌ KnownOptions block not found in \(file)"); exit(1)
    }
    return b.replacingOccurrences(of: "calendar_known_options(void)", with: "\(name)(void)")
        .replacingOccurrences(of: "known_options(void)", with: "\(name)(void)")
        .replacingOccurrences(of: "NSArray<NSString *> *\(name)(void)", with: "static NSArray<NSString *> *\(name)(void)")
        .replacingOccurrences(of: "static static", with: "static")
}

let harness = """
#import <Foundation/Foundation.h>
\(checker)
\(toolList("CalendarOffload.m", as: "calendar_list"))
\(toolList("ScheduledOffload.m", as: "scheduled_list"))
\(toolList("BrowserUseOffload.m", as: "browser_list"))
\(toolList("NLPOffload.m", as: "nlp_list"))
// "cmd args..." -> nil when accepted, else "bad|hint" (hint may be empty).
static NSString *chk(NSString *cmd, NSArray<NSString *> *args, NSArray<NSString *> *known) {
    int argc = (int)args.count + 1;
    char **argv = calloc(argc + 1, sizeof(char *));
    argv[0] = strdup(cmd.UTF8String);
    for (int i = 1; i < argc; i++) argv[i] = strdup(args[i - 1].UTF8String);
    NSString *hint = nil;
    NSString *bad = noff_check_known_options(argc, argv, known, &hint);
    for (int i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    return bad ? [NSString stringWithFormat:@"%@|%@", bad, hint ?: @""] : nil;
}
static void out(const char *name, NSString *s) { printf("%s=%s\\n", name, s ? s.UTF8String : "ok"); }
int main(void) {
    @autoreleasepool {
        NSArray *k = @[@"--start=", @"--end=", @"--title=", @"--all-day"];
        out("valid", chk(@"t", @[@"create", @"--title", @"Lunch", @"--start", @"2026-10-30T12:00", @"--all-day"], k));
        out("unknown", chk(@"t", @[@"create", @"--titel", @"Lunch"], k));
        out("repeated", chk(@"t", @[@"list", @"--start", @"-7d", @"--start", @"-1d"], k));
        out("keyEqValueKnown", chk(@"t", @[@"list", @"--start=-7d"], k));
        out("keyEqValueUnknown", chk(@"t", @[@"list", @"--foo=1"], k));
        out("shortQ", chk(@"t", @[@"list", @"-q"], k));
        out("shortH", chk(@"t", @[@"-h"], k));
        out("help", chk(@"t", @[@"list", @"--help"], k));
        out("json", chk(@"t", @[@"list", @"--json"], k));
        out("shortUnknown", chk(@"t", @[@"list", @"-x"], k));
        out("valueLooksLikeOption", chk(@"t", @[@"create", @"--title", @"--not-an-option"], k));
        out("valueNegative", chk(@"t", @[@"list", @"--start", @"-7d", @"--end", @"-1h"], k));
        out("missingValueAtEnd", chk(@"t", @[@"list", @"--start"], k));
        out("loneDash", chk(@"t", @[@"create", @"-"], k));
        out("negativeNumber", chk(@"t", @[@"seek", @"-10"], k));
        out("negativeDecimal", chk(@"t", @[@"seek", @"-33.8"], k));
        out("textWithSpace", chk(@"t", @[@"say", @"- a list item"], k));
        out("afterDoubleDash", chk(@"t", @[@"run", @"--", @"--anything", @"-x"], k));
        out("positionalOnly", chk(@"t", @[@"list", @"work"], k));
        out("noArgs", chk(@"t", @[], k));
        out("msg", noff_unknown_option_message(@"apple-calendar", @"--titel", nil, @[@"--start=", @"--title=", @"--all-day", @"--compact"]));
        out("msgHint", noff_unknown_option_message(@"apple-calendar", @"--start=-7d", @"write it as '--start -7d'", @[@"--start="]));
        out("msgEmpty", noff_unknown_option_message(@"apple-device", @"--foo", nil, @[]));
        // [2] real tools
        out("calRemind", chk(@"apple-reminders", @[@"create", @"--title", @"Pay rent", @"--due", @"2026-11-01", @"--list", @"Home", @"--priority", @"1", @"--notes", @"--see the lease"], calendar_list()));
        out("calEvents", chk(@"apple-calendar", @[@"events", @"--start", @"-7d", @"--end", @"+1d", @"--calendar", @"Work", @"--limit", @"5"], calendar_list()));
        out("calUnknown", chk(@"apple-calendar", @[@"events", @"--from", @"-7d"], calendar_list()));
        out("schedShort", chk(@"minis-scheduled", @[@"create", @"-p", @"Check mail", @"-l", @"Mail", @"-t", @"09:00", @"-r", @"daily", @"-m", @"gpt-5"], scheduled_list()));
        out("schedLong", chk(@"minis-scheduled", @[@"create", @"--prompt", @"x", @"--trigger", @"after", @"--after", @"10m", @"--shell", @"ls -la", @"--shell-timeout", @"30", @"--disabled"], scheduled_list()));
        out("schedUnknown", chk(@"minis-scheduled", @[@"create", @"--prompt", @"x", @"--every", @"5m"], scheduled_list()));
        out("browserInts", chk(@"minis-browser-use", @[@"click", @"--x", @"10", @"--y", @"20", @"--tab_id", @"2", @"--max-depth", @"3", @"--scroll_count", @"4"], browser_list()));
        out("browserJson", chk(@"minis-browser-use", @[@"run", @"--json", @"{\\"action\\":\\"snapshot\\"}", @"--full-page"], browser_list()));
        out("browserUnknown", chk(@"minis-browser-use", @[@"click", @"--xx", @"10"], browser_list()));
        out("nlpDashText", chk(@"apple-nlp", @[@"sentiment", @"--text", @"--hello", @"--per-sentence"], nlp_list()));
        out("nlpModel", chk(@"apple-nlp", @[@"embed", @"--text", @"hi", @"--model", @"default"], nlp_list()));
    }
    return 0;
}
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("knownopts-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.m")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation", "-Wall", "-Wno-unused-function", "-o", exe, file.path])
print("[1] the shared checker")
check("the shipped checker and four tools' lists compile into the harness", cc == 0, ccOut)
if cc != 0 { exit(1) }
var out: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
    if parts.count == 2 { out[parts[0]] = parts[1] }
}
func r(_ k: String) -> String { out[k] ?? "<missing>" }
check("known options with values and a flag: accepted", r("valid") == "ok", r("valid"))
check("an unknown option is returned as typed", r("unknown") == "--titel|", r("unknown"))
check("a repeated option is fine", r("repeated") == "ok", r("repeated"))
check("--key=value of a known value option: reported, with the 'write it as' hint", r("keyEqValueKnown") == "--start=-7d|write it as '--start -7d'", r("keyEqValueKnown"))
check("--key=value of an unknown option: reported, no hint", r("keyEqValueUnknown") == "--foo=1|", r("keyEqValueUnknown"))
check("-q, -h, --help, --json are accepted everywhere", r("shortQ") == "ok" && r("shortH") == "ok" && r("help") == "ok" && r("json") == "ok")
check("an unknown short option is reported", r("shortUnknown") == "-x|", r("shortUnknown"))
check("a value that looks like an option is a value (--title --not-an-option)", r("valueLooksLikeOption") == "ok", r("valueLooksLikeOption"))
check("relative dates as values (--start -7d --end -1h)", r("valueNegative") == "ok", r("valueNegative"))
check("a value option at the end with no value is not an unknown option", r("missingValueAtEnd") == "ok", r("missingValueAtEnd"))
check("a lone '-', negative numbers, text with spaces are not options",
      r("loneDash") == "ok" && r("negativeNumber") == "ok" && r("negativeDecimal") == "ok" && r("textWithSpace") == "ok")
check("nothing after '--' is an option", r("afterDoubleDash") == "ok", r("afterDoubleDash"))
check("positional only, and no arguments at all: accepted", r("positionalOnly") == "ok" && r("noArgs") == "ok")
check("message: 'unknown option: --titel. apple-calendar accepts --start, --title, --all-day' (no '=', no common options)",
      r("msg") == "unknown option: --titel. apple-calendar accepts --start, --title, --all-day", r("msg"))
check("message with the hint", r("msgHint") == "unknown option: --start=-7d (write it as '--start -7d'). apple-calendar accepts --start", r("msgHint"))
check("message for a tool with no options of its own", r("msgEmpty") == "unknown option: --foo. apple-device takes no options besides --compact / --quiet / --help.", r("msgEmpty"))

print("[2] real tools' lists")
check("apple-reminders create with --due/--list/--priority and notes starting with '--' (calendar helpers' list)", r("calRemind") == "ok", r("calRemind"))
check("apple-calendar events with relative dates", r("calEvents") == "ok", r("calEvents"))
check("apple-calendar: an unknown option is rejected", r("calUnknown") == "--from|", r("calUnknown"))
check("minis-scheduled: the short aliases of its arg() wrapper (-p -l -t -r -m)", r("schedShort") == "ok", r("schedShort"))
check("minis-scheduled: --trigger/--after/--shell/--shell-timeout/--disabled", r("schedLong") == "ok", r("schedLong"))
check("minis-scheduled: an unknown option is rejected", r("schedUnknown") == "--every|", r("schedUnknown"))
check("minis-browser-use: the intOpts table, hyphen and underscore spellings (--x --y --tab_id --max-depth --scroll_count)", r("browserInts") == "ok", r("browserInts"))
check("minis-browser-use: its own --json <payload> still takes a value", r("browserJson") == "ok", r("browserJson"))
check("minis-browser-use: an unknown option is rejected", r("browserUnknown") == "--xx|", r("browserUnknown"))
check("apple-nlp --text \"--hello\": the value is not checked", r("nlpDashText") == "ok", r("nlpDashText"))
check("apple-nlp --model (documented once, never read): rejected, and gone from the help", r("nlpModel") == "--model|"
      && !source("NativeOffloads/NLPOffload.m").contains("--model <name>"), r("nlpModel"))

print("[3] source guards")
let dirURL = iosRoot.appendingPathComponent("NativeOffloads")
let files = ((try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? []).filter { $0.hasSuffix(".m") }.sorted()
let passThrough: Set<String> = ["FFmpegOffload.m", "BonjourOffload.m", "NativeOffloadUtils.m"]
var unchecked: [String] = []
for f in files where !passThrough.contains(f) {
    let s = source("NativeOffloads/\(f)")
    guard s.contains("noff_ensure_guest_stub(\"/usr/local/bin/") else { continue }
    if !s.contains("noff_reject_unknown_options(argc, argv, TOOL_NAME") { unchecked.append(f) }
}
check("every registered offload's handler checks its options", unchecked.isEmpty, "\(unchecked)")
check("ffmpeg is a pass-through (ffmpeg rejects its own unknown flags): not checked",
      !source("NativeOffloads/FFmpegOffload.m").contains("noff_reject_unknown_options"))
check("minis-bonjour is parsed by PeerBridgeRules in Swift, which rejects unknown options itself",
      !source("NativeOffloads/BonjourOffload.m").contains("noff_reject_unknown_options")
      && source("NativeOffloads/PeerBridge.swift").contains("return .failure(invalid(\"Unknown option '\\(a)'. Use --help for details.\"))"))
check("minis-hangtest (DEBUG hang hook) reads no argv: not checked",
      (between(source("NativeOffloads/DebugOffload.m"), "static int hangtest_handler(", "#endif") ?? "").contains("(void)argc; (void)argv;"))
let hk = source("NativeOffloads/HealthKitOffload.m")
check("apple-healthkit: every subcommand but log is checked; log keeps hk_parse_log_args",
      hk.contains("if (![noff_get_subcommand(argc, argv) isEqualToString:@\"log\"]) {\n        int bad = noff_reject_unknown_options(")
      && hk.contains("static NSDictionary *_Nullable hk_parse_log_args("))
check("apple-reminders uses the calendar helpers' list",
      source("NativeOffloads/RemindersOffload.m").contains("calendar_known_options(), stdout_fd, compact, quiet);")
      && source("NativeOffloads/CalendarOffload.h").contains("NSArray<NSString *> *calendar_known_options(void);"))
check("the check runs after --help (help never errors) and before the subcommand runs",
      (between(source("NativeOffloads/AlarmOffload.m"), "static int alarm_handler(", "NSString *subcmd = noff_get_subcommand(argc, argv);") ?? "")
        .contains("noff_reject_unknown_options(") )
check("the spec aliases are read: maps/photos --lng, speak --lang",
      source("NativeOffloads/MapsOffload.m").contains("?: noff_find_arg(argc, argv, \"--lng\")")
      && source("NativeOffloads/PhotosOffload.m").contains("?: noff_find_arg(argc, argv, \"--lng\")")
      && source("NativeOffloads/SpeakOffload.m").contains("?: noff_find_arg(argc, argv, \"--lang\")"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
