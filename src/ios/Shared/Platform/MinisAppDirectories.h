//
//  MinisAppDirectories.h
//
//  The app's data directories, for Swift (AppDirectories) and Objective-C.
//
//  iOS: exactly what NSSearchPathForDirectoriesInDomains returns for the app
//  sandbox (Documents, Library, Library/Application Support, Library/Caches)
//  and NSHomeDirectory().
//
//  macOS: the app is not sandboxed, so those APIs point at the user's own
//  ~/Documents and ~/Library. Everything goes under one root instead,
//  ~/Library/Application Support/<bundle id>/ (ROADMAP 4.4), with the same
//  layout as the iOS sandbox - Documents/, Library/, Library/Application
//  Support/ - so relative paths (backup, iCloud sync) match on both. Caches go
//  to ~/Library/Caches/<bundle id>/. A sandboxed build resolves the same
//  paths inside its container. Directories are created on first use.
//

#ifndef MinisAppDirectories_h
#define MinisAppDirectories_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// iOS: NSHomeDirectory(). macOS: the data root.
NSString *MinisHomeDirectory(void);
/// iOS: <sandbox>/Documents. macOS: <root>/Documents.
NSString *MinisDocumentsDirectory(void);
/// iOS: <sandbox>/Library. macOS: <root>/Library.
NSString *MinisLibraryDirectory(void);
/// iOS: <sandbox>/Library/Application Support. macOS: <root>/Library/Application Support.
NSString *MinisApplicationSupportDirectory(void);
/// iOS: <sandbox>/Library/Caches. macOS: ~/Library/Caches/<bundle id>.
NSString *MinisCachesDirectory(void);

NS_ASSUME_NONNULL_END

#endif /* MinisAppDirectories_h */
