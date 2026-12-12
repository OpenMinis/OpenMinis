//
//  BonjourOffload.m
//  MinisApp
//
//  Native offload handler for `minis-bonjour`.
//  Subcommands: browse, advertise, connect, resolve, list, stop, types
//
//  [FEAT-261018-12] Guest programs only have BSD sockets, which iOS keeps off
//  multicast (no multicast entitlement) and off AWDL. This handler forwards
//  to PeerBridge (Swift, Network.framework with includePeerToPeer), which
//  does the Bonjour work in the app and exposes services to the guest as
//  plain TCP on 127.0.0.1. Arguments are parsed in Swift
//  (PeerBridgeRules.parse) so the rules have one home and a host-side test.
//

#import <Foundation/Foundation.h>
#import "NativeOffloadUtils.h"
#import "Minis-Swift.h"
#include "kernel/native_offload.h"
#include <unistd.h>

static NSString *const TOOL_NAME = @"minis-bonjour";

static NSString *const HELP_TEXT =
    @"minis-bonjour - Find, publish and reach Bonjour services, including AWDL peers\n"
     "\n"
     "Programs in this shell cannot use multicast or AWDL on iOS. Minis does the\n"
     "Bonjour work in the app (Network.framework, peer-to-peer enabled) and hands\n"
     "you plain TCP on 127.0.0.1.\n"
     "\n"
     "USAGE:\n"
     "  minis-bonjour <command> [options]\n"
     "\n"
     "COMMANDS:\n"
     "  types [--category <c>]              Service types Minis may use (an allow-list on\n"
     "                                      iOS), with a category and description each\n"
     "  browse <type>                       Services of <type> nearby (Wi-Fi and AWDL)\n"
     "  advertise <type> <name> <port> [key=value ...]\n"
     "                                      Publish the server listening on 127.0.0.1:<port>\n"
     "                                      in this shell; returns an id\n"
     "  connect <name> [--type <type>]      Open 127.0.0.1:<port> that reaches the service;\n"
     "  connect --host <addr> --port <n>    returns the address and an id\n"
     "  resolve <name> [--type <type>]      Connect once and report the path taken\n"
     "                                      (remote address, interface: awdl0, en0, ...)\n"
     "  list                                Open advertisements and forwards (default)\n"
     "  stop <id> | --all                   Close an advertisement or forward\n"
     "\n"
     "OPTIONS:\n"
     "  --help, -h          Show this help message\n"
     "  --compact           Minimize JSON output\n"
     "  -q, --quiet         Output only data field\n"
     "  --timeout <s>       browse: how long to look (default 3); resolve: how long to\n"
     "                      wait for the connection (default 5); at most 60\n"
     "  --domain <d>        Bonjour domain (default local.)\n"
     "  --p2p-only          Use peer-to-peer links (AWDL) only, never Wi-Fi or cellular\n"
     "  --category <c>      types: only one category (smart-home, media, printing,\n"
     "                      file-sharing, general, remote-control, apple-devices, other)\n"
     "\n"
     "NOTES:\n"
     "  iOS only allows the types listed in Minis's Info.plist (NSBonjourServices);\n"
     "  others fail with code not_declared. Run `minis-bonjour types` for the list;\n"
     "  its \"restricted\": true means exactly that.\n"
     "  The user can turn this off in Settings > Network > Local Discovery; browse,\n"
     "  advertise, connect and resolve then fail with code disabled (types, list and\n"
     "  stop still work).\n"
     "  advertise, connect and resolve are TCP only. The first use may show the iOS\n"
     "  Local Network prompt; if it is denied, commands fail with authorization_denied.\n"
     "  While iOS suspends Minis nothing is served, and advertisements are\n"
     "  withdrawn; they are published again when Minis returns to the foreground.\n"
     "  Forwards keep their 127.0.0.1 port (restarted on the same port if needed).\n"
     "  An interface named awdl* in the output means the AWDL peer-to-peer link.\n"
     "\n"
     "EXAMPLES:\n"
     "  minis-bonjour types --category printing -q\n"
     "  minis-bonjour browse _ictrl._tcp --timeout 5\n"
     "  minis-bonjour advertise _ictrl._tcp \"My Shell\" 8080 version=1\n"
     "  minis-bonjour connect \"My iPad\" --type _ictrl._tcp -q\n"
     "  minis-bonjour resolve \"My iPad\" --type _ictrl._tcp --p2p-only\n"
     "  minis-bonjour stop fwd-2\n";

static int bonjour_handler(int argc, char **argv,
                           int stdin_fd, int stdout_fd, int stderr_fd) {
    if (noff_has_flag(argc, argv, "--help") || noff_has_flag(argc, argv, "-h")) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        return NOFF_EXIT_SUCCESS;
    }

    BOOL compact = noff_has_flag(argc, argv, "--compact");
    BOOL quiet = noff_has_flag(argc, argv, "-q") || noff_has_flag(argc, argv, "--quiet");

    NSMutableArray<NSString *> *args = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        NSString *a = [NSString stringWithUTF8String:argv[i]];
        if (a) [args addObject:a];
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *reply = nil;
    [PeerBridgeOffloadBridge runWithArgs:args completion:^(NSDictionary *result) {
        reply = result;
        dispatch_semaphore_signal(sem);
    }];
    // browse/resolve cap their own wait at 60 s and advertise answers within
    // 8 s; this only guards against a bridge that never answers.
    long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 75 * NSEC_PER_SEC));

    NSString *action = reply[@"action"] ?: (noff_get_subcommand(argc, argv) ?: @"list");
    if (timedOut || !reply) {
        noff_emit_json(stdout_fd, noff_json_error(TOOL_NAME, action, NOFF_ERR_INTERNAL_ERROR,
                                                   @"The Bonjour bridge did not answer."), compact, quiet);
        return NOFF_EXIT_ERROR;
    }

    if (![reply[@"ok"] boolValue]) {
        NSString *code = reply[@"code"] ?: NOFF_ERR_INTERNAL_ERROR;
        if ([code isEqualToString:NOFF_ERR_INVALID_ARGS]) noff_emit_help(stderr_fd, HELP_TEXT);
        noff_emit_json(stdout_fd, noff_json_error(TOOL_NAME, action, code, reply[@"message"] ?: @"failed"),
                       compact, quiet);
        return [reply[@"exit"] intValue] ?: NOFF_EXIT_ERROR;
    }

    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, action, reply[@"data"] ?: @{}), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

void bonjour_offload_register(void) {
    int err = native_offload_add_handler("minis-bonjour", bonjour_handler);
    if (err == 0) {
        noff_ensure_guest_stub("/usr/local/bin/minis-bonjour");
        NSLog(@"NativeOffloads: minis-bonjour handler registered");
    } else {
        NSLog(@"NativeOffloads: failed to register minis-bonjour handler (err=%d)", err);
    }
}
