@import Foundation;
#import <objc/runtime.h>
#import "bridge.h"
#import "MachPort.h"
#import "../LC32/host_selector_hooks.h"
#include "filesystem.h"
#include "../../GuestFrameworks/Foundation/LC32FoundationBridge.h"

#include <cstring>
#include <sys/stat.h>

namespace {

NSString *LC32HostPathForGuestFileManagerPath(NSString *path) {
    if(![path isKindOfClass:NSString.class] || path.length == 0 ||
            !sharedHandle.fs) {
        return path;
    }
    const char *raw = path.fileSystemRepresentation;
    if(!raw || !raw[0]) return path;
    char hostPath[PATH_MAX];
    bool usedExplicitMapping = false;
    if(!sharedHandle.fs->pathGuestToHost(raw, hostPath, &usedExplicitMapping) ||
            strcmp(raw, hostPath) == 0) {
        return path;
    }
    if(!usedExplicitMapping) {
        /* RootFS fallback: only redirect when the host path is missing and the
         * RootFS copy exists, so host iOS system resources remain visible. */
        struct stat st = {};
        if(lstat(raw, &st) == 0 || lstat(hostPath, &st) != 0) {
            return path;
        }
    }
    return [NSFileManager.defaultManager
        stringWithFileSystemRepresentation:hostPath length:strlen(hostPath)];
}

NSString *LC32GuestHomeDirectory() {
    const char *path = getenv("LC32_GUEST_HOME");
    if(path && path[0]) return [NSString stringWithUTF8String:path];
    return NSHomeDirectory();
}

NSArray<NSString *> *LC32UserSearchPaths(NSSearchPathDirectory directory,
                                         BOOL expandTilde) {
    NSArray<NSString *> *suffixes = nil;
    switch(directory) {
        case NSApplicationDirectory: suffixes = @[@"Applications"]; break;
        case NSDemoApplicationDirectory:
            suffixes = @[@"Applications/Demos"]; break;
        case NSDeveloperApplicationDirectory:
            suffixes = @[@"Developer/Applications"]; break;
        case NSAdminApplicationDirectory:
            suffixes = @[@"Applications/Utilities"]; break;
        case NSLibraryDirectory: suffixes = @[@"Library"]; break;
        case NSDeveloperDirectory: suffixes = @[@"Developer"]; break;
        case NSDocumentationDirectory:
            suffixes = @[@"Library/Documentation"]; break;
        case NSDocumentDirectory: suffixes = @[@"Documents"]; break;
        case NSCachesDirectory: suffixes = @[@"Library/Caches"]; break;
        case NSApplicationSupportDirectory:
            suffixes = @[@"Library/Application Support"]; break;
        case NSAutosavedInformationDirectory:
            suffixes = @[@"Library/Autosave Information"]; break;
        case NSDesktopDirectory: suffixes = @[@"Desktop"]; break;
        case NSDownloadsDirectory: suffixes = @[@"Downloads"]; break;
        case NSInputMethodsDirectory:
            suffixes = @[@"Library/Input Methods"]; break;
        case NSMoviesDirectory: suffixes = @[@"Movies"]; break;
        case NSMusicDirectory: suffixes = @[@"Music"]; break;
        case NSPicturesDirectory: suffixes = @[@"Pictures"]; break;
        case NSSharedPublicDirectory: suffixes = @[@"Public"]; break;
        case NSPreferencePanesDirectory:
            suffixes = @[@"Library/PreferencePanes"]; break;
        case static_cast<NSSearchPathDirectory>(23):
            suffixes = @[@"Library/Application Scripts"]; break;
        case NSAllApplicationsDirectory:
            suffixes = @[
                @"Applications",
                @"Applications/Utilities",
                @"Developer/Applications",
                @"Applications/Demos",
            ];
            break;
        case NSAllLibrariesDirectory:
            suffixes = @[@"Library", @"Developer"];
            break;
        default: break;
    }
    if(!suffixes) return nil;
    NSString *base = expandTilde ? LC32GuestHomeDirectory() : @"~";
    NSMutableArray<NSString *> *result =
        [NSMutableArray arrayWithCapacity:suffixes.count];
    for(NSString *suffix in suffixes) {
        [result addObject:[base stringByAppendingPathComponent:suffix]];
    }
    return result;
}

} // namespace

__BEGIN_DECLS

void LC32MountFoundationTemporaryDirectory() {
    // Foundation can cache a temp directory outside the selected guest home
    // (notably LiveContainer's own container on the simulator). POSIX users of
    // NSTemporaryDirectory must reach the same files as native Foundation.
    NSString *directory = [NSTemporaryDirectory() stringByStandardizingPath];
    const char *path = directory.fileSystemRepresentation;
    if(path && path[0] == '/') {
        sharedHandle.fs->addMountpoint(path, path);
    }
}

u32 LC32_Foundation_AllocateMachPortPeer(void) {
    return LC32GuestObjectForOwnedHostObject((CFTypeRef)LC32AllocateMachPortPeer());
}

u32 LC32_Foundation_NSTemporaryDirectory() {
    return NSTemporaryDirectory().guest_self;
}

u32 LC32_Foundation_NSHomeDirectory() {
    return LC32GuestHomeDirectory().guest_self;
}

u32 LC32_Foundation_NSClassFromString(u32 low, u32 high, u32) {
    NSString *name = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(low | (static_cast<u64>(high) << 32)));
    return name ? guest_objc_getClass(name.UTF8String) : 0;
}

u32 LC32_Foundation_NSSelectorFromString(u32 low, u32 high, u32) {
    NSString *name = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(low | (static_cast<u64>(high) << 32)));
    return name ? guest_sel_registerName(name.UTF8String) : 0;
}

u32 LC32_Foundation_NSSearchPathForDirectoriesInDomains(
        u32 directoryValue, u32 domainMaskValue, u32 stack) {
    const BOOL expandTilde =
        Dynarmic_current_user_callbacks()->MemoryRead32(stack) != 0;
    const NSSearchPathDirectory directory =
        static_cast<NSSearchPathDirectory>(directoryValue);
    const NSSearchPathDomainMask domainMask =
        static_cast<NSSearchPathDomainMask>(domainMaskValue);

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if(domainMask & NSUserDomainMask) {
        NSArray<NSString *> *userPaths =
            LC32UserSearchPaths(directory, expandTilde);
        if(userPaths) [paths addObjectsFromArray:userPaths];
    }
    const NSSearchPathDomainMask remaining =
        domainMask & ~NSUserDomainMask;
    if(remaining) {
        [paths addObjectsFromArray:
            NSSearchPathForDirectoriesInDomains(
                directory, remaining, expandTilde)];
    }
    if(paths.count == 0 && (domainMask & NSUserDomainMask)) {
        [paths addObjectsFromArray:
            NSSearchPathForDirectoriesInDomains(
                directory, NSUserDomainMask, expandTilde)];
    }
    return paths.guest_self;
}

u32 LC32_Foundation_CreateDelayedTimer(u32 guestCall, u32, u32) {
    LC32FoundationDelayedTimerCall call = {};
    if(!guestCall ||
       Dynarmic_mem_1read(guestCall, sizeof(call),
           reinterpret_cast<char *>(&call)) != 0 ||
       call.version != LC32FoundationDelayedTimerABIVersion ||
       call.slotCount != LC32FoundationDelayedTimerSlotCount) {
        return 0;
    }

    id target = reinterpret_cast<id>(static_cast<uintptr_t>(
        call.slots[LC32FoundationDelayedTimerTargetSlot]));
    SEL selector = reinterpret_cast<SEL>(static_cast<uintptr_t>(
        call.slots[LC32FoundationDelayedTimerSelectorSlot]));
    NSTimeInterval interval;
    static_assert(sizeof(interval) == sizeof(uint64_t));
    memcpy(&interval,
        &call.slots[LC32FoundationDelayedTimerIntervalSlot],
        sizeof(interval));
    if(!target || !selector) return 0;

    NSTimer *timer = [NSTimer timerWithTimeInterval:interval
        target:target selector:selector userInfo:nil repeats:NO];
    return timer.guest_self;
}

__END_DECLS

@implementation NSFileManager (LC32GuestPathTranslation)

- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfFileSystemForPath:(NSString *)path
                                                                       error:(NSError **)error {
    SEL sel = @selector(attributesOfFileSystemForPath:error:);
    using Fn = NSDictionary *(*)(id, SEL, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), error);
}

- (NSDictionary *)lc32_fileSystemAttributesAtPath:(NSString *)path {
    SEL sel = @selector(fileSystemAttributesAtPath:);
    using Fn = NSDictionary *(*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfItemAtPath:(NSString *)path
                                                                error:(NSError **)error {
    SEL sel = @selector(attributesOfItemAtPath:error:);
    using Fn = NSDictionary *(*)(id, SEL, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), error);
}

- (BOOL)lc32_fileExistsAtPath:(NSString *)path {
    SEL sel = @selector(fileExistsAtPath:);
    using Fn = BOOL (*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (BOOL)lc32_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    SEL sel = @selector(fileExistsAtPath:isDirectory:);
    using Fn = BOOL (*)(id, SEL, NSString *, BOOL *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), isDirectory);
}

- (BOOL)lc32_isReadableFileAtPath:(NSString *)path {
    SEL sel = @selector(isReadableFileAtPath:);
    using Fn = BOOL (*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (BOOL)lc32_isWritableFileAtPath:(NSString *)path {
    SEL sel = @selector(isWritableFileAtPath:);
    using Fn = BOOL (*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (BOOL)lc32_isExecutableFileAtPath:(NSString *)path {
    SEL sel = @selector(isExecutableFileAtPath:);
    using Fn = BOOL (*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (BOOL)lc32_isDeletableFileAtPath:(NSString *)path {
    SEL sel = @selector(isDeletableFileAtPath:);
    using Fn = BOOL (*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (NSArray<NSString *> *)lc32_contentsOfDirectoryAtPath:(NSString *)path
                                                  error:(NSError **)error {
    SEL sel = @selector(contentsOfDirectoryAtPath:error:);
    using Fn = NSArray *(*)(id, SEL, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createDirectoryAtPath:(NSString *)path
       withIntermediateDirectories:(BOOL)createIntermediates
                        attributes:(NSDictionary *)attributes
                             error:(NSError **)error {
    SEL sel = @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:);
    using Fn = BOOL (*)(id, SEL, NSString *, BOOL, NSDictionary *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path),
        createIntermediates, attributes, error);
}

- (BOOL)lc32_removeItemAtPath:(NSString *)path error:(NSError **)error {
    SEL sel = @selector(removeItemAtPath:error:);
    using Fn = BOOL (*)(id, SEL, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), error);
}

- (NSData *)lc32_contentsAtPath:(NSString *)path {
    SEL sel = @selector(contentsAtPath:);
    using Fn = NSData *(*)(id, SEL, NSString *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path));
}

- (BOOL)lc32_createFileAtPath:(NSString *)path
                     contents:(NSData *)data
                   attributes:(NSDictionary *)attr {
    SEL sel = @selector(createFileAtPath:contents:attributes:);
    using Fn = BOOL (*)(id, SEL, NSString *, NSData *, NSDictionary *);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(path), data, attr);
}

- (BOOL)lc32_copyItemAtPath:(NSString *)srcPath
                     toPath:(NSString *)dstPath
                      error:(NSError **)error {
    SEL sel = @selector(copyItemAtPath:toPath:error:);
    using Fn = BOOL (*)(id, SEL, NSString *, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(srcPath),
        LC32HostPathForGuestFileManagerPath(dstPath), error);
}

- (BOOL)lc32_moveItemAtPath:(NSString *)srcPath
                     toPath:(NSString *)dstPath
                      error:(NSError **)error {
    SEL sel = @selector(moveItemAtPath:toPath:error:);
    using Fn = BOOL (*)(id, SEL, NSString *, NSString *, NSError **);
    return ((Fn)LC32NativeHostMethod(self, sel))(
        self, sel, LC32HostPathForGuestFileManagerPath(srcPath),
        LC32HostPathForGuestFileManagerPath(dstPath), error);
}

@end

@interface LC32LegacyFileManagerHooks : NSObject
@end

@implementation LC32LegacyFileManagerHooks
+ (void)load {
    Class fm = objc_getClass("NSFileManager");
    if(!fm) return;
    struct HookEntry {
        SEL original;
        SEL replacement;
    };
    const HookEntry entries[] = {
        {@selector(attributesOfFileSystemForPath:error:),
         @selector(lc32_attributesOfFileSystemForPath:error:)},
        {@selector(fileSystemAttributesAtPath:),
         @selector(lc32_fileSystemAttributesAtPath:)},
        {@selector(attributesOfItemAtPath:error:),
         @selector(lc32_attributesOfItemAtPath:error:)},
        {@selector(fileExistsAtPath:),
         @selector(lc32_fileExistsAtPath:)},
        {@selector(fileExistsAtPath:isDirectory:),
         @selector(lc32_fileExistsAtPath:isDirectory:)},
        {@selector(isReadableFileAtPath:),
         @selector(lc32_isReadableFileAtPath:)},
        {@selector(isWritableFileAtPath:),
         @selector(lc32_isWritableFileAtPath:)},
        {@selector(isExecutableFileAtPath:),
         @selector(lc32_isExecutableFileAtPath:)},
        {@selector(isDeletableFileAtPath:),
         @selector(lc32_isDeletableFileAtPath:)},
        {@selector(contentsOfDirectoryAtPath:error:),
         @selector(lc32_contentsOfDirectoryAtPath:error:)},
        {@selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:),
         @selector(lc32_createDirectoryAtPath:withIntermediateDirectories:attributes:error:)},
        {@selector(removeItemAtPath:error:),
         @selector(lc32_removeItemAtPath:error:)},
        {@selector(contentsAtPath:),
         @selector(lc32_contentsAtPath:)},
        {@selector(createFileAtPath:contents:attributes:),
         @selector(lc32_createFileAtPath:contents:attributes:)},
        {@selector(copyItemAtPath:toPath:error:),
         @selector(lc32_copyItemAtPath:toPath:error:)},
        {@selector(moveItemAtPath:toPath:error:),
         @selector(lc32_moveItemAtPath:toPath:error:)},
    };
    for(const HookEntry &entry : entries) {
        LC32RegisterHostSelectorHook(fm, entry.original,
            {entry.replacement, nullptr});
    }
}
@end
