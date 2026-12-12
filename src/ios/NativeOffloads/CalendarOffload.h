//
//  CalendarOffload.h
//  MinisApp
//
//  Native offload handler for `apple-calendar` — EventKit events & reminders.
//

#ifndef CalendarOffload_h
#define CalendarOffload_h

#import <Foundation/Foundation.h>

/// Register the apple-calendar native handler.
void calendar_offload_register(void);

/// Shared reminder subcommand handlers (used by apple-reminders offload).
/// [FEAT-261030-05] The options the calendar_cmd_* helpers read (apple-calendar
/// and apple-reminders check argv against it).
NSArray<NSString *> *calendar_known_options(void);
int calendar_cmd_reminders(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);
int calendar_cmd_remind(int argc, char **argv, int stdout_fd, int stderr_fd, BOOL compact, BOOL quiet);
int calendar_cmd_update_reminder(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);
int calendar_cmd_complete_reminder(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);
int calendar_cmd_delete_reminder(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);
int calendar_cmd_reminder_lists(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);   // [T-issue282-list-id]
int calendar_cmd_read_reminder(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet);    // [T-issue282-read-by-id]

/// [T-calendar-store-serial] Run one apple-calendar / apple-reminders command
/// while holding the lock that serializes all use of the shared EKEventStore.
/// Emits a `busy` JSON error and returns non-zero if the lock cannot be taken.
int calendar_store_serialized(NSString *tool, NSString *action, int stdout_fd,
                              BOOL compact, BOOL quiet, int (^body)(void));

#endif /* CalendarOffload_h */
