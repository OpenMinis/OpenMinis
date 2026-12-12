//
//  ScheduledOffload.m
//  MinisApp
//
//  Native offload handler for `minis-scheduled` (T-p2-minis-scheduled).
//  Contract mirrors Android's ScheduledTaskOffloadHandler (list / create /
//  delete / enable / disable / run, same flags) plus the iOS-side additions
//  --trigger / --after / --interval / --count / --of and the
//  child-of-current target. Argument strings are handed to the Swift bridge
//  untouched; all validation lives there.
//

#import <Foundation/Foundation.h>
#import "NativeOffloadUtils.h"
#include "kernel/native_offload.h"
#include <unistd.h>

#if __has_include("Minis-Swift.h")
#import "Minis-Swift.h"
#else
@interface ScheduledOffloadBridge : NSObject
+ (NSDictionary * _Nonnull)createWithArgs:(NSDictionary * _Nonnull)args;
+ (NSDictionary * _Nonnull)list;
+ (NSDictionary * _Nonnull)deleteWithId:(NSString * _Nonnull)id;
+ (NSDictionary * _Nonnull)setEnabledWithId:(NSString * _Nonnull)id enabled:(BOOL)enabled;
+ (NSDictionary * _Nonnull)runWithId:(NSString * _Nonnull)id;
@end
#endif

static NSString *const TOOL_NAME = @"minis-scheduled";

static NSString *const HELP_TEXT =
    @"minis-scheduled - Schedule prompts to run later in Minis (saved across app restarts)\n"
     "\n"
     "USAGE:\n"
     "  minis-scheduled list\n"
     "  minis-scheduled create --prompt \"...\" [--label L] [--target follow-up|new|rerun|child-of-current]\n"
     "                         [--trigger once|loop|cron|on-completion]\n"
     "                         [--after 30m]                          # once, relative\n"
     "                         [--interval 10m] [--count N]           # loop\n"
     "                         [--time HH:MM] [--repeat once|daily|weekdays|custom --days mon,tue,...]\n"
     "                         [--start YYYY-MM-DD] [--end YYYY-MM-DD] # cron window\n"
     "                         [--of <jobId>]                         # on-completion\n"
     "                         [--session <id>] [--message <id>] [--model entry:<id>|<entry_id>|<model_id>] [--disabled]\n"
     "                         # --model: --target new only; a bare model id only when one entry serves it\n"
     "                         [--thinking off|low|medium|high|xhigh]\n"
     "                         [--command \"<shell>\" [--command-timeout 2m]]  # prefilled first step\n"
     "                         [--tool shell_execute --tool-args '{\"command\":\"...\"}']\n"
     "  minis-scheduled delete  --id <jobId|label>\n"
     "  minis-scheduled enable  --id <jobId|label>\n"
     "  minis-scheduled disable --id <jobId|label>\n"
     "  minis-scheduled run     --id <jobId|label>     # fire now, off-schedule\n"
     "\n"
     "TRIGGER (inferred when --trigger is omitted: --after→once, --interval→loop, --time→cron, --of→on-completion):\n"
     "  once           fire once after --after <duration> (30m, 2h, 90s) or at the next --time HH:MM\n"
     "  loop           fire every --interval (>= 60s), --count N times (default: until deleted)\n"
     "  cron           fire at --time on --repeat daily (default) | weekdays | custom --days\n"
     "  on-completion  fire when job --of <jobId> finishes; {{result}} in --prompt is replaced by its result\n"
     "\n"
     "TARGET (default: follow-up when run inside a chat, new otherwise):\n"
     "  follow-up        each fire is a new turn IN THIS CHAT (or in --session <id>); the result\n"
     "                   comes back to the conversation that created the task\n"
     "  new              each fire opens a separate new chat \"Scheduled · <label>\"; the result does\n"
     "                   NOT appear in this conversation — only when the user asks for that\n"
     "  rerun            re-run --session from user message --message\n"
     "  child-of-current a hidden helper session under the current chat; its final answer is\n"
     "                   posted back into the current chat when it finishes\n"
     "\n"
     "PREFILLED TOOL CALL (--command, alias --shell):\n"
     "  The shell command runs as the FIRST step of every fire, before the model is asked anything;\n"
     "  the model then gets its real output (stdout/stderr/exit code) as a normal tool result and only\n"
     "  has to act on it — one model request per fire instead of two. Use it when the command is the\n"
     "  same every time (fetch a page, check a status, run a script). A failing command is still\n"
     "  handed to the model, which decides whether to retry. Not available with --target rerun.\n"
     "  --tool/--tool-args is the general form; only shell_execute is supported today.\n"
     "\n"
     "OUTPUT: `create` answers with a `delivery` line saying where every fire will land (this chat,\n"
     "another chat, a new chat, a rerun, a helper). Check it; if it is not what the user asked for,\n"
     "`delete --id` and create again with the right --target.\n"
     "\n"
     "IMPORTANT: tasks are saved. If Minis is killed, the next launch restores them; a run missed\n"
     "while the app was not running runs once then (a calendar time missed by more than 30 minutes\n"
     "is skipped), and a run that was in progress when the app stopped is not repeated. Nothing runs\n"
     "while the app is not running: the reminder notification registered at creation says the task\n"
     "was DUE, not that it ran. For an exact time with the app closed, use an Apple Shortcuts\n"
     "automation instead.\n"
     "\n"
     "EXAMPLES:\n"
     "  minis-scheduled create --prompt \"Check the build status\" --interval 10m --count 6 --label build-watch\n"
     "  minis-scheduled create --prompt \"Remind me to drink water\" --after 30m\n"
     "  minis-scheduled create --prompt \"Morning summary of my notes\" --time 09:00 --repeat weekdays --target new\n"
     "  minis-scheduled create --prompt \"Summarise today's weather in one line\" --time 08:00 --command \"curl -s 'wttr.in/Shanghai?format=3'\"\n"
     "  minis-scheduled list\n"
     "  minis-scheduled delete --id build-watch\n";

static NSString *arg(int argc, char **argv, const char *name) {
    NSString *v = noff_find_arg(argc, argv, name);
    return (v && v.length > 0) ? v : nil;
}

static void put(NSMutableDictionary *d, NSString *key, NSString *v) {
    if (v) d[key] = v;
}

static int cmd_create(int argc, char **argv, int stdout_fd, int stderr_fd, BOOL compact, BOOL quiet) {
    NSMutableDictionary *args = [NSMutableDictionary dictionary];
    put(args, @"prompt",   arg(argc, argv, "--prompt")   ?: arg(argc, argv, "-p"));
    put(args, @"label",    arg(argc, argv, "--label")    ?: arg(argc, argv, "-l"));
    put(args, @"trigger",  arg(argc, argv, "--trigger"));
    put(args, @"after",    arg(argc, argv, "--after"));
    put(args, @"interval", arg(argc, argv, "--interval"));
    put(args, @"count",    arg(argc, argv, "--count"));
    put(args, @"time",     arg(argc, argv, "--time")     ?: arg(argc, argv, "-t"));
    put(args, @"repeat",   arg(argc, argv, "--repeat")   ?: arg(argc, argv, "-r"));
    put(args, @"days",     arg(argc, argv, "--days"));
    put(args, @"start",    arg(argc, argv, "--start"));
    put(args, @"end",      arg(argc, argv, "--end"));
    put(args, @"of",       arg(argc, argv, "--of"));
    put(args, @"target",   arg(argc, argv, "--target"));
    put(args, @"session",  arg(argc, argv, "--session"));
    put(args, @"message",  arg(argc, argv, "--message"));
    put(args, @"model",    arg(argc, argv, "--model")    ?: arg(argc, argv, "-m"));
    // [T-scheduled-thinking-level] Optional; absent leaves the level alone.
    put(args, @"thinking", arg(argc, argv, "--thinking"));
    // [T-scheduled-preset-tool] Optional preset first step; validated in Swift.
    // --command / --tool / --tool-args are the names shared with Android's
    // ScheduledTaskOffloadHandler; --shell / --shell-timeout stay accepted as
    // aliases (Android's earlier spelling).
    put(args, @"command",         arg(argc, argv, "--command") ?: arg(argc, argv, "--shell"));
    put(args, @"command_timeout", arg(argc, argv, "--command-timeout") ?: arg(argc, argv, "--shell-timeout"));
    put(args, @"tool",            arg(argc, argv, "--tool"));
    put(args, @"tool_args",       arg(argc, argv, "--tool-args"));
    args[@"disabled"] = @(noff_has_flag(argc, argv, "--disabled"));
    // [T-offload-caller-session] The chat that ran this command, read on this
    // guest thread (its task group's fs_context) — see BrowserUseOffload.m.
    args[@"caller_fs_context"] = @(noff_current_fs_context());

    NSDictionary *data = [ScheduledOffloadBridge createWithArgs:args];
    if ([data[@"ok"] isKindOfClass:[NSNumber class]] && ![data[@"ok"] boolValue]) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"create", NOFF_ERR_INVALID_ARGS,
                                             data[@"message"] ?: @"invalid arguments");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @"create", data), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_with_id(NSString *action, int argc, char **argv, int stdout_fd, int stderr_fd,
                       BOOL compact, BOOL quiet) {
    NSString *jobId = arg(argc, argv, "--id") ?: arg(argc, argv, "--label");
    if (!jobId) {
        NSArray *pos = noff_positional_args(argc, argv);
        if (pos.count >= 2) jobId = pos[1];   // `minis-scheduled delete <id>`
    }
    if (!jobId) {
        NSDictionary *err = noff_json_error(TOOL_NAME, action, NOFF_ERR_INVALID_ARGS, @"--id <jobId|label> required");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    NSDictionary *data;
    if ([action isEqualToString:@"delete"])       data = [ScheduledOffloadBridge deleteWithId:jobId];
    else if ([action isEqualToString:@"enable"])  data = [ScheduledOffloadBridge setEnabledWithId:jobId enabled:YES];
    else if ([action isEqualToString:@"disable"]) data = [ScheduledOffloadBridge setEnabledWithId:jobId enabled:NO];
    else                                          data = [ScheduledOffloadBridge runWithId:jobId];
    if ([data[@"ok"] isKindOfClass:[NSNumber class]] && ![data[@"ok"] boolValue]) {
        NSDictionary *err = noff_json_error(TOOL_NAME, action, NOFF_ERR_INVALID_ARGS,
                                             data[@"message"] ?: @"failed");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, action, data), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// BEGIN KnownOptions
/// [FEAT-261030-05] Every option this tool reads, from its noff_find_arg /
/// noff_has_flag call sites (helper wrappers and option tables included); "="
/// marks one that takes a value. The handler rejects anything else
/// (noff_reject_unknown_options): add an option here when the tool starts
/// reading one.
static NSArray<NSString *> *known_options(void) {
    return @[@"--after=", @"--command=", @"--command-timeout=", @"--count=", @"--days=", @"--end=",
        @"--id=", @"--interval=", @"--label=", @"--message=", @"--model=", @"--of=",
        @"--prompt=", @"--repeat=", @"--session=", @"--shell=", @"--shell-timeout=", @"--start=",
        @"--target=", @"--thinking=", @"--time=", @"--tool=", @"--tool-args=", @"--trigger=",
        @"-l=", @"-m=", @"-p=", @"-r=", @"-t=", @"--disabled"];
}
// END KnownOptions

static int scheduled_handler(int argc, char **argv, int stdin_fd, int stdout_fd, int stderr_fd) {
    if (noff_has_flag(argc, argv, "--help") || noff_has_flag(argc, argv, "-h")) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        return NOFF_EXIT_SUCCESS;
    }
    BOOL compact = noff_has_flag(argc, argv, "--compact");
    BOOL quiet = noff_has_flag(argc, argv, "-q") || noff_has_flag(argc, argv, "--quiet");
    // [FEAT-261030-05] An option this tool does not read is an error, not ignored.
    {
        int bad = noff_reject_unknown_options(argc, argv, TOOL_NAME, noff_get_subcommand(argc, argv) ?: @"unknown",
                                              known_options(), stdout_fd, compact, quiet);
        if (bad >= 0) return bad;
    }
    NSString *sub = noff_get_subcommand(argc, argv) ?: @"list";

    if ([sub isEqualToString:@"list"]) {
        noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @"list", [ScheduledOffloadBridge list]), compact, quiet);
        return NOFF_EXIT_SUCCESS;
    }
    if ([sub isEqualToString:@"create"] || [sub isEqualToString:@"add"]) {
        return cmd_create(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    }
    if ([sub isEqualToString:@"delete"] || [sub isEqualToString:@"remove"] || [sub isEqualToString:@"rm"] || [sub isEqualToString:@"cancel"]) {
        return cmd_with_id(@"delete", argc, argv, stdout_fd, stderr_fd, compact, quiet);
    }
    if ([sub isEqualToString:@"enable"])  return cmd_with_id(@"enable", argc, argv, stdout_fd, stderr_fd, compact, quiet);
    if ([sub isEqualToString:@"disable"]) return cmd_with_id(@"disable", argc, argv, stdout_fd, stderr_fd, compact, quiet);
    if ([sub isEqualToString:@"run"])     return cmd_with_id(@"run", argc, argv, stdout_fd, stderr_fd, compact, quiet);

    noff_emit_help(stderr_fd, HELP_TEXT);
    NSDictionary *err = noff_json_error(TOOL_NAME, sub, NOFF_ERR_INVALID_ARGS,
                                         [NSString stringWithFormat:@"Unknown command '%@'. Valid: list, create, delete, enable, disable, run.", sub]);
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_INVALID_ARGS;
}

void scheduled_offload_register(void) {
    int err = native_offload_add_handler("minis-scheduled", scheduled_handler);
    if (err == 0) {
        noff_ensure_guest_stub("/usr/local/bin/minis-scheduled");
        NSLog(@"NativeOffloads: minis-scheduled handler registered");
    } else {
        NSLog(@"NativeOffloads: failed to register minis-scheduled handler (err=%d)", err);
    }
}
