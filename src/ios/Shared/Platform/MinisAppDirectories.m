//
//  MinisAppDirectories.m
//
//  See MinisAppDirectories.h.
//

#import "MinisAppDirectories.h"

#if TARGET_OS_OSX
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#endif

static NSString *MinisSearchPath(NSSearchPathDirectory directory) {
    return NSSearchPathForDirectoriesInDomains(directory, NSUserDomainMask, YES).firstObject;
}

#if TARGET_OS_OSX
static NSString *MinisBundleFolderName(void) {
    return NSBundle.mainBundle.bundleIdentifier ?: @"com.openminis.mac";
}

/// Creates `path` (and parents) once per process; returns it.
static NSString *MinisEnsured(NSString *path) {
    static NSMutableSet<NSString *> *made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ made = [NSMutableSet set]; });
    @synchronized (made) {
        if (![made containsObject:path]) {
            [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES
                                                     attributes:nil error:NULL];
            [made addObject:path];
        }
    }
    return path;
}

static char *MinisFakeDataRootToRemove;

static void MinisRemoveFakeDataRoot(void) {
    if (MinisFakeDataRootToRemove) {
        [NSFileManager.defaultManager removeItemAtPath:@(MinisFakeDataRootToRemove) error:NULL];
    }
}

/// `--fake-data` (screenshots, demos): the whole data root - every store's
/// database, Documents (the iSH rootfs too), Library, Caches and the
/// AppGroup folder Swift derives from MinisHomeDirectory() - moves to
/// <tmp>/<bundle id>-fake/<pid>, so nothing reads the user's chats, usage or
/// providers. One directory per process, because several runs often take
/// screenshots at once; it is removed when the process exits, and at launch
/// the directories of processes that are gone (crashed runs) are removed.
/// Decided once per process.
///
/// Not isolated: UserDefaults and the keychain do not live under the data
/// root, so a --fake-data run still reads and writes the real ones; nor do
/// URLSession's own HTTP cache and cookie store (~/Library/Caches/<bundle
/// id>/Cache.db, ~/Library/HTTPStorages/<bundle id>), which the system
/// keeps.
/// With `--terminal-source ish` the shell boots for real: the rootfs is
/// unpacked into this temporary root on every run and removed with it.
///
/// nil without --fake-data.
static NSString *MinisFakeDataRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (![NSProcessInfo.processInfo.arguments containsObject:@"--fake-data"]) return;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *parent = [NSTemporaryDirectory() stringByAppendingPathComponent:
                            [MinisBundleFolderName() stringByAppendingString:@"-fake"]];
        for (NSString *name in [fm contentsOfDirectoryAtPath:parent error:NULL]) {
            pid_t pid = (pid_t)name.intValue;
            if (pid <= 0 || pid == getpid()) continue;
            // Only a process that no longer exists; a live one is another run.
            if (kill(pid, 0) == -1 && errno == ESRCH) {
                [fm removeItemAtPath:[parent stringByAppendingPathComponent:name] error:NULL];
            }
        }
        NSString *mine = [parent stringByAppendingPathComponent:@(getpid()).stringValue];
        // A reused pid's leftovers are not this run's.
        [fm removeItemAtPath:mine error:NULL];
        [fm createDirectoryAtPath:mine withIntermediateDirectories:YES attributes:nil error:NULL];
        MinisFakeDataRootToRemove = strdup(mine.fileSystemRepresentation);
        atexit(MinisRemoveFakeDataRoot);
        root = mine;
    });
    return root;
}

static NSString *MinisMacRoot(void) {
    NSString *fake = MinisFakeDataRoot();
    if (fake) return fake;
    return [MinisSearchPath(NSApplicationSupportDirectory) stringByAppendingPathComponent:MinisBundleFolderName()];
}
#endif

NSString *MinisHomeDirectory(void) {
#if TARGET_OS_OSX
    return MinisEnsured(MinisMacRoot());
#else
    return NSHomeDirectory();
#endif
}

NSString *MinisDocumentsDirectory(void) {
#if TARGET_OS_OSX
    return MinisEnsured([MinisMacRoot() stringByAppendingPathComponent:@"Documents"]);
#else
    return MinisSearchPath(NSDocumentDirectory);
#endif
}

NSString *MinisLibraryDirectory(void) {
#if TARGET_OS_OSX
    return MinisEnsured([MinisMacRoot() stringByAppendingPathComponent:@"Library"]);
#else
    return MinisSearchPath(NSLibraryDirectory);
#endif
}

NSString *MinisApplicationSupportDirectory(void) {
#if TARGET_OS_OSX
    return MinisEnsured([MinisMacRoot() stringByAppendingPathComponent:@"Library/Application Support"]);
#else
    return MinisSearchPath(NSApplicationSupportDirectory);
#endif
}

NSString *MinisCachesDirectory(void) {
#if TARGET_OS_OSX
    NSString *fake = MinisFakeDataRoot();
    if (fake) return MinisEnsured([fake stringByAppendingPathComponent:@"Library/Caches"]);
    return MinisEnsured([MinisSearchPath(NSCachesDirectory) stringByAppendingPathComponent:MinisBundleFolderName()]);
#else
    return MinisSearchPath(NSCachesDirectory);
#endif
}
