#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <dlfcn.h>
#include "LC32FoundationBridgeABI.h"
#include "LC32ObjCBridgeABI.h"
#include "LC32UIKitCompatibilityConfig.h"
#include "32bit.h"
#include "dynarmic.h"

#define SEL_RETURN_STRUCT LC32_HOST_SELECTOR_RETURN_STRUCT
#define SEL_RETURN_GUEST_OBJECT LC32_HOST_SELECTOR_RETURN_GUEST_OBJECT
#define SEL_ALLOW_UNMAPPED_RECEIVER \
    LC32_HOST_SELECTOR_ALLOW_UNMAPPED_RECEIVER

__BEGIN_DECLS

typedef struct LC32_stret {
    char *stretAddr;
    u64 self; // or objc_super
} LC32_stret;

typedef struct LC32_SixDoubles {
    double value[6];
} TEMP_SixDoubles;

void LC32_objc_msgSend_stret(/* LC32_stret stret, SEL sel, ... */);
void LC32_objc_msgSendSuper_stret(/* LC32_stret stret, SEL sel, ... */);

extern int __CFConstantStringClassReference[];

@interface NSObject(LC32)
- (void)setGuestClass:(BOOL)value;
- (BOOL)isGuestClass;
- (void)setGuest_self:(u32)ptr;
- (u32)guest_selfOrNull;
- (u32)LC32_bindGuestSelfIfAbsent:(u32)ptr;
- (u32)guest_self;
- (NSMethodSignature *)LC32_nativeMethodSignatureForSelector:(SEL)selector
                                           instanceMethods:(BOOL)instanceMethods;
@end

u32 LC32HostToGuestCopyClassName(u32 guest_output, size_t length, u64 host_object);
// Copies a raw host C string into guest memory, returning the required byte
// count including the terminating NUL.
u32 LC32CopyHostCString(u64 host_cstring, u32 guest_output, size_t capacity);
u32 LC32CopyHostStringUTF8(u64 host_object, u32 guest_output, size_t capacity);
u32 LC32CopyHostStringBytes(u64 host_object, u32 encoding,
                            u32 guest_output, u32 capacity);
u32 LC32LoadNativeFramework(u32 guest_framework_name);
u64 LC32HostStringRangeOfString(
    const LC32FoundationStringRangeRequest *request);
u32 LC32CopyHostDataBytes(u64 host_object, u32 guest_output, u32 length,
                          u32 offset);
// Converts a native +1 result (Create/Copy/alloc rule) to its guest proxy.
// If the native object already has a proxy, this also creates the matching
// guest-only +1; the native +1 is released later by the guest's public release.
u32 LC32GuestObjectForOwnedHostObject(CFTypeRef object);
// Objective-C equivalent of LC32GuestObjectForOwnedHostObject. The caller
// transfers a +1 result from an alloc/new/copy/mutableCopy method family.
u32 LC32GuestObjectForOwnedHostObjectAddress(u64 object);
// Borrowed conversion; the native autorelease lifetime and reverse-mapping
// pin supply ownership, without adding a paired guest/native autorelease.
u32 LC32GuestObjectForBorrowedHostResult(id object);
// Borrowed conversion for a tagged-pointer member owned by a retaining host
// container/owner (NSDictionary/NSArray/NSSet/NSOrderedSet/NSBundle or
// retaining CF collection; callers verify retaining policy first). Keeps one
// durable +1 guest reference per distinct tagged value attached to hostOwner,
// released on mutation reconciliation or when hostOwner deallocates. Falls back
// to LC32GuestObjectForBorrowedHostResult for non-tagged values or invalid owners.
u32 LC32GuestObjectForBorrowedTaggedMember(id hostOwner, id object);
// If object is a tagged pointer that already has a live guest proxy, anchors
// one durable +1 guest reference to hostOwner without creating new proxies.
void LC32AnchorExistingTaggedMemberToOwner(id hostOwner, id object);
// Scans a retaining host collection and anchors any tagged members that
// already have a live guest proxy, without creating new proxies.
void LC32AnchorExistingTaggedMembersOfCollection(id hostCollection);
// Reconciles hostCollection's anchored tagged proxies against its current
// members (or clears all immediately when clearAll is true).
void LC32ReconcileTaggedCollectionOwnership(id hostCollection, bool clearAll);
// Records/queries whether a CF collection uses retaining callbacks so ObjC/CF
// borrowed conversions and scans skip weak or raw-pointer (NULL-callback) slots.
void LC32MarkHostCollectionRetainingPolicy(id hostCollection,
                                          bool retainsKeys,
                                          bool retainsValues);
void LC32CopyHostCollectionRetainingPolicy(id sourceCollection,
                                          id destinationCollection);
bool LC32HostCollectionRetainsKeys(id hostCollection);
bool LC32HostCollectionRetainsValues(id hostCollection);
// Ties a borrowed opaque CF guest proxy to a native Objective-C owner's
// lifetime via an associated anchor holding one paired native+guest reference,
// preventing autorelease-pool expiry for Get-rule CF objects (such as
// CFRunLoopRef owned by NSRunLoop).
u32 LC32GuestObjectForBorrowedOpaqueCFWithOwner(
    id hostOwner, const void *key, CFTypeRef object);
// SVC 1019 host half. A non-sentinel result is an opaque pending-retain token.
LC32HostWeakRetainResult LC32TryRetainHostWeakReference(u32 guest_object);
// SVC 1021 commits or rolls back the token's exact native +1.
u32 LC32FinishHostWeakRetain(u32 token, u32 guest_object, u32 commit);
// Native authoritative guest-to-host mapping used instead of guest libobjc's
// associated-object table. Lookup returns a borrowed raw host address.
u64 LC32LookupHostMapping(u32 guest_object);
u32 LC32UpdateHostMapping(u32 guest_object,
                          LC32HostMappingOperation operation,
                          u64 host_object);
//u64 LC32Dlsym(u32 guest_name);
u64 LC32GetHostObject(u32 guest_self, u32 guest_class, bool returnClass);
u64 LC32GetHostSelector(u32 guest_selector);
u64 LC32InvokeHostSelector(u64 host_self, u64 host_cmd, u64 va_args);
u64 LC32InvokeHostNSStringFormat(u64 host_self,
                                 u64 host_selector,
                                 u64 host_format,
                                 u64 host_locale,
                                 u32 guest_arguments,
                                 u32 options);
void LC32SetInvokeGuestFuncPtr(u32 dlsymFunc, u32 invokeFunc);
u64 LC32InvokeGuestC(u32 pc, bool ret64, int argc, u32 *args);
// Current host-to-guest callback nesting, including a callback parked in a
// native nested run loop. Used to recognize the outer UIKit startup boundary.
u32 LC32GuestCallbackDepth(void);
// Guest blocks use the Blocks runtime rather than NSObject retain/release.
// Copying turns a stack block into stable guest storage; release is deferred
// when a native block dies on a thread which is not registered with the JIT.
u32 LC32CopyGuestBlock(u32 guest_block);
void LC32ReleaseGuestBlock(u32 guest_block);
u64 LC32CreateHostBlock(u32 guest_block);
u32 LC32HostToGuestArgument(char *type, u64 value);
u64 LC32GuestToHostReturnType(char *type, u64 value);
u64 LC32InvokeGuestSelector(id self, SEL _cmd, u64 arg2, u64 arg3, u64 arg4, u64 arg5, u64 arg6, u64 arg7, ...);
// Typed void(id) callback; retains receiver/argument across the synchronous
// executor when called from a native thread without a guest JIT.
void LC32InvokeGuestObjectCallback(id receiver, SEL selector, id argument);
u32 guest_dlsym(const char *host_name);
u32 guest_free(u32 guest_ptr);
u32 guest_class_copyIvarList(u32 guest_cls, unsigned int *outCount);
u32 guest_class_copyMethodList(u32 guest_cls, unsigned int *outCount);
u32 guest_class_copyProtocolList(u32 guest_cls, unsigned int *outCount);
u32 guest_class_createInstance(u32 guest_cls, u32 extraBytes);
u32 guest_class_getClassMethod(u32 guest_cls, u32 guest_sel);
u32 guest_class_getInstanceMethod(u32 guest_cls, u32 guest_sel);
u32 guest_class_getName(u32 guest_cls);
u32 guest_class_getSuperclass(u32 guest_cls);
u32 guest_ivar_getName(u32 guest_ivar);
u32 guest_ivar_getTypeEncoding(u32 guest_ivar);
u32 guest_object_getClass(u32 guest_obj);
u32 guest_object_setInstanceVariableWithStrongDefault(
    u32 guest_obj, const char *host_name, u32 newValue);
u32 guest_object_getInstanceVariable(u32 guest_obj, const char *host_name, u32 *outValue);
u32 guest_protocol_getName(u32 guest_ivar);
u32 guest_sel_registerName(const char *host_name);
u32 guest_objc_getClass(const char *name);
Class guest_objc_getClass_retHostClass(const char *name);
NSString *LC32HostClassNameForGuestClassName(NSString *name);
u64 guest_objc_msgSend(int argc, u32 *args);
BOOL host_hook_getClass(const char *name, Class *outClass);
// Shared host/guest policy: native pre-iOS-8 processes use UIKit's compositor.
// LC32_DISABLE_UIKIT_COMPATIBILITY=1 disables geometry adapters at runtime;
// LC32_UIKIT_COMPATIBILITY=0 compiles out optional UIKit policy hooks in both halves.
u32 LC32UIKitLegacyCompatibilityEnabled(void);
// iPad-on-phone canvas virtualization is independent of the process SDK's
// rotation policy. Native iPadOS windows do not use this adapter.
u32 LC32UIKitLegacyIPadCanvasEnabled(void);
// The fixed 320x480 phone canvas when native pre-iOS-8 UIKit owns rotation.
u32 LC32UIKitNativeFixedPhoneCanvasEnabled(void);
// Lets framework bridges add native compatibility entry points after all
// guest methods have been mirrored but before the class is registered.
void LC32UIKitPrepareGuestClass(Class cls);
bool LC32UIKitGetViewDuringGuestLoad(id controller, id *view);
void LC32UIKitScheduleLegacyOverlayLayout(id object, id addedSubview);
void LC32UIKitDidSetGuestTransform(id view);
void LC32UIKitDidSetGuestAutoresizingMask(id object);

__END_DECLS
