//
//  SessionsOffload.m
//  MinisApp
//
//  Native offload handler for `minis-sessions-cli`.
//  Subcommands: list, search, messages, send, retry, status, open, update,
//  groups. `update` / `groups` follow the cross-platform contract in
//  src/shared/cli/sessions-update.md (FEAT-261018-08).
//

#import <Foundation/Foundation.h>
#import "NativeOffloadUtils.h"
#include "kernel/native_offload.h"
#include <unistd.h>

// Swift bridge — generated header
#if __has_include("Minis-Swift.h")
#import "Minis-Swift.h"
#else
@interface SessionsOffloadBridge : NSObject
+ (NSDictionary * _Nonnull)querySessionsWithSessionIds:(NSArray<NSString *> * _Nullable)sessionIds
                                              keywords:(NSArray<NSString *> * _Nullable)keywords
                                             startDate:(NSDate * _Nullable)startDate
                                               endDate:(NSDate * _Nullable)endDate
                                                 limit:(NSInteger)limit
                                             groupName:(NSString * _Nullable)groupName;
+ (NSDictionary * _Nonnull)searchMessagesWithSessionIds:(NSArray<NSString *> * _Nullable)sessionIds
                                               keywords:(NSArray<NSString *> * _Nonnull)keywords
                                              startDate:(NSDate * _Nullable)startDate
                                                endDate:(NSDate * _Nullable)endDate
                                                  limit:(NSInteger)limit;
+ (NSDictionary * _Nonnull)loadMessagesWithSessionId:(NSString * _Nonnull)sessionId
                                              offset:(NSInteger)offset
                                               limit:(NSInteger)limit
                                                full:(BOOL)full
                                               tools:(BOOL)tools
                                           startDate:(NSDate * _Nullable)startDate
                                             endDate:(NSDate * _Nullable)endDate;
+ (NSDictionary * _Nonnull)sendPromptWithSessionId:(NSString * _Nullable)sessionId
                                            prompt:(NSString * _Nonnull)prompt
                                   attachmentPaths:(NSArray<NSString *> * _Nonnull)attachmentPaths
                                      modelEntryId:(NSString * _Nullable)modelEntryId
                                            source:(NSString * _Nonnull)source;
+ (NSDictionary * _Nonnull)retryMessageWithSessionId:(NSString * _Nonnull)sessionId
                                           messageId:(NSString * _Nullable)messageId
                                     attachmentPaths:(NSArray<NSString *> * _Nonnull)attachmentPaths;
+ (NSDictionary * _Nonnull)getSessionStatusWithSessionId:(NSString * _Nonnull)sessionId;
+ (NSDictionary * _Nonnull)openSessionWithSessionId:(NSString * _Nonnull)sessionId;
+ (NSDictionary * _Nonnull)updateSessionWithSessionId:(NSString * _Nonnull)sessionId
                                                title:(NSString * _Nullable)title
                                            titleAuto:(BOOL)titleAuto
                                                group:(NSString * _Nullable)group
                                                 icon:(NSString * _Nullable)icon;
+ (NSDictionary * _Nonnull)listGroups;
+ (NSDictionary * _Nonnull)resolveSessionIdWithCommand:(NSString * _Nonnull)command
                                         explicitGiven:(BOOL)explicitGiven
                                              explicit:(NSString * _Nullable)explicit_
                                       callerFsContext:(uint64_t)callerFsContext;
@end
#endif

static NSString *const TOOL_NAME = @"minis-sessions-cli";

static NSString *const HELP_TEXT =
    @"minis-sessions-cli - Query and send Minis chat sessions\n"
     "\n"
     "USAGE:\n"
     "  minis-sessions-cli <command> [options]\n"
     "\n"
     "COMMANDS:\n"
     "  list      List recent sessions (default: 50, max: 100)\n"
     "  search    Search message content across sessions (requires --keywords)\n"
     "  messages  Read messages from a specific session (requires --id)\n"
     "  send      Send a prompt (new session or follow-up an existing one)\n"
     "  retry     Re-run from a specific user message\n"
     "  status    Get current status of a session (sub agents: termination_reason,\n"
     "            last_tool_status, last_tool_result, delivery_state, ...)\n"
     "  open      Navigate the app UI to a session (positional <session_id>;\n"
     "            inside a chat, omitted = that chat)\n"
     "  update    Change a session's title, group and/or icon (requires --id)\n"
     "  groups    List all groups with their session counts\n"
     "\n"
     "QUERY OPTIONS:\n"
     "  --keywords <words>    Space-separated keywords (AND logic, required for search)\n"
     "  --ids <id1,id2,...>   Filter by comma-separated session IDs (list/search)\n"
     "  --id <session_id>     Session ID to read messages from (messages/status).\n"
     "                        May be omitted when run from inside a chat: the\n"
     "                        command then acts on that chat (data.id_source =\n"
     "                        \"current_session\"; \"explicit\" when --id is given).\n"
     "  --offset <n>          Skip first n messages, 0-based (default: 0)\n"
     "  --start <YYYY-MM-DD>  Filter results after this date (inclusive)\n"
     "  --end <YYYY-MM-DD>    Filter results before this date (inclusive, end of day)\n"
     "  --limit <n>           Max results (default: 50, max: 100)\n"
     "  --group <name>        (list only) Only sessions in the group with exactly this\n"
     "                        name (case-sensitive); \"\" = only ungrouped sessions.\n"
     "  --full                (messages only) Return full message text up to 50000 chars\n"
     "                        per message instead of the 1000-char default.\n"
     "  --tools               (messages only) Also return each message's tool calls:\n"
     "                        tool_calls [{tool_use_id, name, input}] with the full\n"
     "                        input JSON (e.g. the exact shell command), and\n"
     "                        tool_results [{tool_use_id, success, status, output}].\n"
     "                        Same per-field cap as text (1000, or 50000 with --full).\n"
     "\n"
     "  NOTE: send and retry never default to the current chat: send without\n"
     "        --session starts a NEW session, retry needs --session.\n"
     "\n"
     "SEND OPTIONS:\n"
     "  --session <id>           Existing session to continue (omit for new session)\n"
     "  --attach <path>          File path to attach. Repeat for multiple attachments.\n"
     "  --model <entry_id>       Override model (default: follows Agent Loop default)\n"
     "  --source <tag>           Session source tag written to DB (default: \"cli\")\n"
     "  NOTE: Returns immediately with status \"Running\" once dispatched.\n"
     "        Poll with 'status --id <session_id>' to check for completion.\n"
     "\n"
     "RETRY OPTIONS:\n"
     "  --session <id>           Session to retry in (required)\n"
     "  --message <message_id>   Message ID to retry from (default: last user message)\n"
     "  --attach <path>          Replacement attachment(s). Omit to keep originals.\n"
     "  NOTE: Returns immediately with status \"Retrying\" once dispatched.\n"
     "        Poll with 'status --id <session_id>' to check for completion.\n"
     "\n"
     "STATUS OPTIONS:\n"
     "  --id <session_id>        Session ID to query (default inside a chat: that chat)\n"
     "\n"
     "UPDATE OPTIONS:\n"
     "  --id <session_id>        Session to change (default inside a chat: that chat;\n"
     "                           required in the terminal, Shortcuts and scripts)\n"
     "  --title <text>           New title (cannot be empty)\n"
     "  --title-auto             Regenerate the title automatically, like the app's\n"
     "                           \"Regenerate Title\" (may also set the icon). Not with --title.\n"
     "  --group <name>           Move into the group with exactly this name\n"
     "                           (case-sensitive); created if missing. \"\" = ungroup.\n"
     "  --icon <icon>            One of: code writing research analysis creative chat\n"
     "                           math translation health finance travel education\n"
     "                           design productivity support other. \"\" = default icon.\n"
     "  At least one of --title / --title-auto / --group / --icon is required;\n"
     "  fields not given are left unchanged. data.changed lists the fields whose\n"
     "  value actually changed.\n"
     "  Errors: invalid_arguments, invalid_icon, session_not_found,\n"
     "          not_allowed (sub agent sessions), title_auto_failed.\n"
     "\n"
     "GLOBAL OPTIONS:\n"
     "  --help, -h               Show this help message\n"
     "  --compact                Minimize JSON output\n"
     "  -q, --quiet              Output only data field\n"
     "\n"
     "EXAMPLES:\n"
     "  minis-sessions-cli list\n"
     "  minis-sessions-cli search --keywords \"API error\"\n"
     "  minis-sessions-cli messages --id <session_id> --full\n"
     "  minis-sessions-cli messages --id <session_id> --tools --full\n"
     "  minis-sessions-cli send \"分析我的睡眠数据\"\n"
     "  minis-sessions-cli send \"继续\" --session <session_id>\n"
     "  minis-sessions-cli send \"这张图是什么?\" --attach /tmp/photo.png\n"
     "  minis-sessions-cli retry --session <session_id>\n"
     "  minis-sessions-cli status --id <session_id>\n"
     "  minis-sessions-cli update --title \"New title\"     # inside a chat: renames that chat\n"
     "  minis-sessions-cli status                         # inside a chat: that chat's status\n"
     "  minis-sessions-cli open <session_id>\n"
     "  minis-sessions-cli update --id <session_id> --title \"新标题\" --group \"项目A\" --icon \"code\"\n"
     "  minis-sessions-cli update --id <session_id> --group \"\"\n"
     "  minis-sessions-cli list --group \"项目A\"\n"
     "  minis-sessions-cli groups\n";

// ── Parse helpers ──

static NSArray<NSString *> *parse_ids(int argc, char **argv) {
    NSString *raw = noff_find_arg(argc, argv, "--ids");
    if (!raw || raw.length == 0) return nil;
    NSArray *parts = [raw componentsSeparatedByString:@","];
    NSMutableArray *trimmed = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *p in parts) {
        NSString *t = [p stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceCharacterSet]];
        if (t.length > 0) [trimmed addObject:t];
    }
    return trimmed.count > 0 ? trimmed : nil;
}

static NSArray<NSString *> *parse_keywords(int argc, char **argv) {
    NSString *raw = noff_find_arg(argc, argv, "--keywords");
    if (!raw || raw.length == 0) return nil;
    NSArray *parts = [raw componentsSeparatedByString:@" "];
    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *p in parts) {
        if (p.length > 0) [filtered addObject:p];
    }
    return filtered.count > 0 ? filtered : nil;
}

static NSDate *parse_date_arg(int argc, char **argv, const char *name) {
    NSString *raw = noff_find_arg(argc, argv, name);
    if (!raw) return nil;
    return noff_parse_date(raw);
}

static int parse_limit(int argc, char **argv) {
    NSString *raw = noff_find_arg(argc, argv, "--limit");
    if (!raw) return 50;
    int val = [raw intValue];
    if (val < 1) return 50;
    if (val > 100) return 100;
    return val;
}

// ── Multi-value & positional helpers (used by send/retry) ──

/// Collect every occurrence of `--<name> <value>` (repeated flag style).
/// Returns an empty array when no occurrence is found.
static NSArray<NSString *> *parse_attachments(int argc, char **argv) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (int i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], "--attach") == 0) {
            NSString *v = [NSString stringWithUTF8String:argv[i + 1]];
            if (v.length > 0) [out addObject:v];
            i++; // consume value
        }
    }
    return out;
}

/// First positional arg after the subcommand (for `send "<prompt>"`).
static NSString *first_positional(int argc, char **argv) {
    NSArray<NSString *> *positional = noff_positional_args(argc, argv);
    return positional.firstObject;
}

// ── Default session ──  [FEAT-261018-11]

/// The session a command acts on. With the id option on the command line
/// (with or without a value) the command behaves exactly as before; without
/// it, `update` / `status` / `messages` / `open` fall back to the chat that ran
/// the command — only when its fs_context names that chat for certain (never
/// "the most recently mounted session"). Returns the id, or nil with
/// `*message` set; `*idSource` is "explicit" or "current_session".
static NSString *resolve_session(NSString *command, BOOL explicitGiven, NSString *explicit_,
                                 NSString **idSource, NSString **message) {
    NSDictionary *r = [SessionsOffloadBridge resolveSessionIdWithCommand:command
                                                           explicitGiven:explicitGiven
                                                                explicit:explicit_
                                                         callerFsContext:noff_current_fs_context()];
    if ([r[@"ok"] boolValue]) {
        *idSource = r[@"id_source"];
        return r[@"id"];
    }
    *message = r[@"message"] ?: @"--id <session_id> is required.";
    return nil;
}

/// `dict` with `id_source` added — at the top, or inside its "data" object
/// when `nested` (status keeps its session fields one level down).
static NSDictionary *with_id_source(NSDictionary *dict, NSString *idSource, BOOL nested) {
    if (!idSource || ![dict isKindOfClass:[NSDictionary class]]) return dict;
    NSMutableDictionary *out = [dict mutableCopy];
    if (!nested) {
        out[@"id_source"] = idSource;
        return out;
    }
    NSDictionary *inner = out[@"data"];
    if (![inner isKindOfClass:[NSDictionary class]]) return dict;
    NSMutableDictionary *innerOut = [inner mutableCopy];
    innerOut[@"id_source"] = idSource;
    out[@"data"] = innerOut;
    return out;
}

// ── Subcommand: send ──

static int cmd_send(int argc, char **argv, int stdout_fd, int stderr_fd,
                    BOOL compact, BOOL quiet) {
    NSString *prompt = first_positional(argc, argv);
    if (!prompt || prompt.length == 0) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"send",
                                             NOFF_ERR_INVALID_ARGS,
                                             @"send requires a prompt argument. "
                                              "Example: minis-sessions-cli send \"hello\"");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    NSString *sessionId = noff_find_arg(argc, argv, "--session");
    NSString *modelEntryId = noff_find_arg(argc, argv, "--model");
    NSString *sourceTag = noff_find_arg(argc, argv, "--source");
    if (!sourceTag || sourceTag.length == 0) sourceTag = @"cli";
    NSArray<NSString *> *attachments = parse_attachments(argc, argv);

    NSDictionary *data = [SessionsOffloadBridge sendPromptWithSessionId:sessionId
                                                                  prompt:prompt
                                                         attachmentPaths:attachments
                                                            modelEntryId:modelEntryId
                                                                  source:sourceTag];

    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"send", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: retry ──

static int cmd_retry(int argc, char **argv, int stdout_fd, int stderr_fd,
                     BOOL compact, BOOL quiet) {
    NSString *sessionId = noff_find_arg(argc, argv, "--session");
    if (!sessionId || sessionId.length == 0) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"retry",
                                             NOFF_ERR_INVALID_ARGS,
                                             @"--session <id> is required for retry. "
                                              "Use 'list' first to find a session ID.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    NSString *messageId = noff_find_arg(argc, argv, "--message");
    NSArray<NSString *> *attachments = parse_attachments(argc, argv);

    NSDictionary *data = [SessionsOffloadBridge retryMessageWithSessionId:sessionId
                                                                messageId:messageId
                                                          attachmentPaths:attachments];

    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"retry", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: status ──

static int cmd_status(int argc, char **argv, int stdout_fd, int stderr_fd,
                      BOOL compact, BOOL quiet) {
    NSString *idSource = nil, *missing = nil;
    BOOL explicitGiven = noff_has_flag(argc, argv, "--id");
    NSString *sessionId = resolve_session(@"status", explicitGiven,
                                          noff_find_arg(argc, argv, "--id"), &idSource, &missing);
    if (!sessionId) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"status", NOFF_ERR_INVALID_ARGS,
                                             explicitGiven ? @"--id <session_id> is required for status." : missing);
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    NSDictionary *data = with_id_source([SessionsOffloadBridge getSessionStatusWithSessionId:sessionId],
                                        idSource, YES);
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"status", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: open ──

static int cmd_open(int argc, char **argv, int stdout_fd, int stderr_fd,
                    BOOL compact, BOOL quiet) {
    // Accept either a positional `<session_id>` (preferred, matches the
    // spec command shape `minis-sessions-cli open <session_id>`) or an
    // explicit `--id <session_id>` for symmetry with `messages`/`status`.
    NSString *positional = first_positional(argc, argv);
    NSString *given = positional.length > 0 ? positional : noff_find_arg(argc, argv, "--id");
    BOOL explicitGiven = positional.length > 0 || noff_has_flag(argc, argv, "--id");
    NSString *idSource = nil, *missing = nil;
    NSString *sessionId = resolve_session(@"open", explicitGiven, given, &idSource, &missing);
    if (!sessionId) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"open",
                                             NOFF_ERR_INVALID_ARGS,
                                             explicitGiven
                                                 ? @"open requires a session id. "
                                                    "Example: minis-sessions-cli open <session_id>"
                                                 : missing);
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    NSDictionary *data = with_id_source([SessionsOffloadBridge openSessionWithSessionId:sessionId],
                                        idSource, NO);
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"open", data);
    noff_emit_json(stdout_fd, result, compact, quiet);

    // Surface session_not_found as a non-zero exit so shell pipelines can
    // detect the failure without parsing JSON.
    NSNumber *ok = data[@"ok"];
    if (ok && ![ok boolValue]) return NOFF_EXIT_INVALID_ARGS;
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: update ──  [FEAT-261018-08]

/// YES when `name` is given without a value: as the last argument (which
/// noff_find_arg reports as "absent", silently dropping a field the user meant
/// to set), or followed directly by another option of this command (which
/// noff_find_arg would take as the value, e.g. a title of "--group").
static BOOL option_missing_value(int argc, char **argv, const char *name) {
    static const char *options[] = {"--id", "--title", "--title-auto", "--group", "--icon",
                                    "--compact", "-q", "--quiet", "--help", "-h"};
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], name) != 0) continue;
        if (i == argc - 1) return YES;
        for (size_t k = 0; k < sizeof(options) / sizeof(options[0]); k++) {
            if (strcmp(argv[i + 1], options[k]) == 0) return YES;
        }
        return NO;
    }
    return NO;
}

static int emit_update_error(int stdout_fd, NSString *action, NSString *code,
                             NSString *message, BOOL compact, BOOL quiet) {
    NSDictionary *err = noff_json_error(TOOL_NAME, action, code, message);
    noff_emit_json(stdout_fd, err, compact, quiet);
    // Argument errors exit 2 like every other usage error of this tool;
    // errors about the session itself exit 1.
    BOOL usage = [code isEqualToString:@"invalid_arguments"] || [code isEqualToString:@"invalid_icon"];
    return usage ? NOFF_EXIT_INVALID_ARGS : NOFF_EXIT_ERROR;
}

static int cmd_update(int argc, char **argv, int stdout_fd, int stderr_fd,
                      BOOL compact, BOOL quiet) {
    static const char *valueOptions[] = {"--id", "--title", "--group", "--icon"};
    for (size_t i = 0; i < sizeof(valueOptions) / sizeof(valueOptions[0]); i++) {
        if (option_missing_value(argc, argv, valueOptions[i])) {
            return emit_update_error(stdout_fd, @"update", @"invalid_arguments",
                                     [NSString stringWithFormat:@"%s needs a value.", valueOptions[i]],
                                     compact, quiet);
        }
    }

    NSString *idSource = nil, *missing = nil;
    BOOL explicitGiven = noff_has_flag(argc, argv, "--id");
    NSString *sessionId = resolve_session(@"update", explicitGiven,
                                          noff_find_arg(argc, argv, "--id"), &idSource, &missing);
    if (!sessionId) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        return emit_update_error(stdout_fd, @"update", @"invalid_arguments",
                                 explicitGiven
                                     ? @"--id <session_id> is required for update. "
                                        "Use 'list' first to find a session ID."
                                     : missing,
                                 compact, quiet);
    }

    // nil = option not given (field unchanged); @"" = given empty, which the
    // bridge treats per field (empty title rejected, "" group / icon clear).
    NSString *title = noff_find_arg(argc, argv, "--title");
    NSString *group = noff_find_arg(argc, argv, "--group");
    NSString *icon = noff_find_arg(argc, argv, "--icon");
    BOOL titleAuto = noff_has_flag(argc, argv, "--title-auto");

    NSDictionary *res = [SessionsOffloadBridge updateSessionWithSessionId:sessionId
                                                                    title:title
                                                                titleAuto:titleAuto
                                                                    group:group
                                                                     icon:icon];
    if (![res[@"ok"] boolValue]) {
        return emit_update_error(stdout_fd, @"update",
                                 res[@"code"] ?: NOFF_ERR_INTERNAL_ERROR,
                                 res[@"message"] ?: @"update failed",
                                 compact, quiet);
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"update", with_id_source(res[@"data"], idSource, NO));
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: groups ──  [FEAT-261018-08]

static int cmd_groups(int argc, char **argv, int stdout_fd,
                      BOOL compact, BOOL quiet) {
    NSDictionary *data = [SessionsOffloadBridge listGroups];
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"groups", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: list ──

static int cmd_list(int argc, char **argv, int stdout_fd,
                    BOOL compact, BOOL quiet) {
    NSArray *ids = parse_ids(argc, argv);
    NSArray *keywords = parse_keywords(argc, argv);
    NSDate *startDate = parse_date_arg(argc, argv, "--start");
    NSDate *endDate = parse_date_arg(argc, argv, "--end");
    // For --end, adjust to end of day
    if (endDate) {
        NSCalendar *cal = [NSCalendar currentCalendar];
        endDate = [[cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:endDate options:0]
                   dateByAddingTimeInterval:-1];
    }
    int limit = parse_limit(argc, argv);
    // [FEAT-261018-08] nil = no filter; "" = only ungrouped sessions.
    NSString *groupName = noff_find_arg(argc, argv, "--group");

    // Call bridge directly from guest thread (bridge handles actor isolation internally)
    NSDictionary *data = [SessionsOffloadBridge querySessionsWithSessionIds:ids
                                                                  keywords:keywords
                                                                 startDate:startDate
                                                                   endDate:endDate
                                                                     limit:limit
                                                                 groupName:groupName];

    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"list", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: search ──

static int cmd_search(int argc, char **argv, int stdout_fd, int stderr_fd,
                      BOOL compact, BOOL quiet) {
    NSArray *keywords = parse_keywords(argc, argv);
    if (!keywords || keywords.count == 0) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"search",
                                             NOFF_ERR_INVALID_ARGS,
                                             @"--keywords is required for search. "
                                              "Example: minis-sessions-cli search --keywords \"API error\"");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    NSArray *ids = parse_ids(argc, argv);
    NSDate *startDate = parse_date_arg(argc, argv, "--start");
    NSDate *endDate = parse_date_arg(argc, argv, "--end");
    if (endDate) {
        NSCalendar *cal = [NSCalendar currentCalendar];
        endDate = [[cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:endDate options:0]
                   dateByAddingTimeInterval:-1];
    }
    int limit = parse_limit(argc, argv);

    NSDictionary *data = [SessionsOffloadBridge searchMessagesWithSessionIds:ids
                                                                    keywords:keywords
                                                                   startDate:startDate
                                                                     endDate:endDate
                                                                       limit:limit];

    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"search", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Subcommand: messages ──

static int cmd_messages(int argc, char **argv, int stdout_fd, int stderr_fd,
                        BOOL compact, BOOL quiet) {
    NSString *idSource = nil, *missing = nil;
    BOOL explicitGiven = noff_has_flag(argc, argv, "--id");
    NSString *sessionId = resolve_session(@"messages", explicitGiven,
                                          noff_find_arg(argc, argv, "--id"), &idSource, &missing);
    if (!sessionId) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"messages",
                                             NOFF_ERR_INVALID_ARGS,
                                             explicitGiven
                                                 ? @"--id <session_id> is required. "
                                                    "Use 'list' first to find session IDs."
                                                 : missing);
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    int limit = parse_limit(argc, argv);
    NSString *offsetRaw = noff_find_arg(argc, argv, "--offset");
    int offset = offsetRaw ? [offsetRaw intValue] : 0;
    if (offset < 0) offset = 0;
    BOOL full = noff_has_flag(argc, argv, "--full");
    // [T-sessions-cli-tool-calls] Opt-in so the default output is unchanged.
    BOOL tools = noff_has_flag(argc, argv, "--tools");

    // [T-sessions-cli-messages-date-filter] (GH#200) HELP_TEXT documents
    // --start/--end as "(messages only)", but this command never parsed them:
    // they were accepted, ignored, and the full session came back from offset
    // 0. Parsed here exactly as cmd_list/cmd_search do, including the
    // end-of-day adjustment that makes --end inclusive of its whole day.
    NSDate *startDate = parse_date_arg(argc, argv, "--start");
    NSDate *endDate = parse_date_arg(argc, argv, "--end");
    if (endDate) {
        NSCalendar *cal = [NSCalendar currentCalendar];
        endDate = [[cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:endDate options:0]
                   dateByAddingTimeInterval:-1];
    }

    NSDictionary *data = with_id_source([SessionsOffloadBridge loadMessagesWithSessionId:sessionId
                                                                                 offset:offset
                                                                                  limit:limit
                                                                                   full:full
                                                                                  tools:tools
                                                                              startDate:startDate
                                                                                endDate:endDate],
                                        idSource, NO);

    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"messages", data);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// ── Main handler ──

// BEGIN KnownOptions
/// [FEAT-261030-05] Every option this tool reads, from its noff_find_arg /
/// noff_has_flag call sites (helper wrappers and option tables included); "="
/// marks one that takes a value. The handler rejects anything else
/// (noff_reject_unknown_options): add an option here when the tool starts
/// reading one.
static NSArray<NSString *> *known_options(void) {
    return @[@"--attach=", @"--end=", @"--group=", @"--icon=", @"--id=", @"--ids=",
        @"--keywords=", @"--limit=", @"--message=", @"--model=", @"--offset=", @"--session=",
        @"--source=", @"--start=", @"--title=", @"--full", @"--title-auto", @"--tools"];
}
// END KnownOptions

static int sessions_handler(int argc, char **argv,
                             int stdin_fd, int stdout_fd, int stderr_fd) {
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

    NSString *subcmd = noff_get_subcommand(argc, argv);
    if (!subcmd) {
        // Default to list
        return cmd_list(argc, argv, stdout_fd, compact, quiet);
    }

    if ([subcmd isEqualToString:@"list"]) {
        return cmd_list(argc, argv, stdout_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"search"]) {
        return cmd_search(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"messages"]) {
        return cmd_messages(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"send"]) {
        return cmd_send(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"retry"]) {
        return cmd_retry(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"status"]) {
        return cmd_status(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"open"]) {
        return cmd_open(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"update"]) {
        return cmd_update(argc, argv, stdout_fd, stderr_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"groups"]) {
        return cmd_groups(argc, argv, stdout_fd, compact, quiet);
    }

    noff_emit_help(stderr_fd, HELP_TEXT);
    NSDictionary *err = noff_json_error(TOOL_NAME, subcmd,
                                         NOFF_ERR_INVALID_ARGS,
                                         [NSString stringWithFormat:
                                          @"Unknown command '%@'. Valid commands: list, search, messages, send, retry, status, open, update, groups. "
                                           "Use --help for details.", subcmd]);
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_INVALID_ARGS;
}

// ── Registration ──

void sessions_offload_register(void) {
    int err = native_offload_add_handler("minis-sessions-cli", sessions_handler);
    if (err == 0) {
        noff_ensure_guest_stub("/usr/local/bin/minis-sessions-cli");
        NSLog(@"NativeOffloads: minis-sessions-cli handler registered");
    } else {
        NSLog(@"NativeOffloads: failed to register minis-sessions-cli handler (err=%d)", err);
    }
}
