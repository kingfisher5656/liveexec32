#import "bridge.h"
#include "dynarmic_internal.h"
#include "crash_exception.h"
#include "guest_dispatch.h"
#include "LC32ObjCBridgeABI.h"
#include "LC32PODType.h"
#include "LC32DebugLog.h"
#import "host_selector_hooks.h"

#import <dispatch/dispatch.h>
#import <mach/mach_init.h>
#import <mach/vm_map.h>
#import <objc/message.h>

#include <atomic>
#include <array>
#include <cerrno>
#include <cstddef>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <new>
#include <optional>
#include <pthread.h>
#include <stdio.h>
#include <stdarg.h>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// These Objective-C runtime entry points let the host manipulate ownership
// explicitly. bridge.mm is normally built with manual reference counting,
// while keeping the weak-slot declarations valid if ARC is enabled later.
extern "C" id objc_autorelease(id object);
extern "C" void objc_release(id object);
extern "C" id objc_retain(id object);
extern "C" id _objc_rootRetain(id object);
extern "C" void _objc_rootRelease(id object);
extern "C" bool _objc_rootTryRetain(id object);
extern "C" bool _objc_rootIsDeallocating(id object);
extern "C" uintptr_t _objc_rootRetainCount(id object);
#if __has_feature(objc_arc)
typedef __weak id LC32NativeWeakSlot;
#else
typedef id LC32NativeWeakSlot;
#endif
extern "C" void objc_destroyWeak(LC32NativeWeakSlot *location);
extern "C" id objc_initWeakOrNil(LC32NativeWeakSlot *location, id object);
extern "C" id objc_loadWeakRetained(LC32NativeWeakSlot *location);
extern "C" id objc_storeWeakOrNil(LC32NativeWeakSlot *location, id object);

struct LC32HostMessageTwoDoubles {
    double d0, d1;
};

struct LC32HostMessageTwoU64 {
    u64 x0, x1;
};

struct LC32HostMessageFourDoubles {
    double d0, d1, d2, d3;
};

struct alignas(16) LC32HostMessageInvocation {
    u64 invokeSuper;
    u64 target;
    u64 selector;
    u64 integerArguments[9];
    u64 floatingArguments[8];
};

static_assert(offsetof(LC32HostMessageInvocation, invokeSuper) == 0);
static_assert(offsetof(LC32HostMessageInvocation, target) == 8);
static_assert(offsetof(LC32HostMessageInvocation, selector) == 16);
static_assert(offsetof(LC32HostMessageInvocation, integerArguments) == 24);
static_assert(offsetof(LC32HostMessageInvocation, floatingArguments) == 96);
static_assert(sizeof(LC32HostMessageInvocation) == 160);

extern "C" u64 LC32InvokeHostMessageInteger(
    const LC32HostMessageInvocation *invocation);
extern "C" float LC32InvokeHostMessageFloat(
    const LC32HostMessageInvocation *invocation);
extern "C" double LC32InvokeHostMessageDouble(
    const LC32HostMessageInvocation *invocation);
extern "C" LC32HostMessageTwoDoubles LC32InvokeHostMessageTwoDoubles(
    const LC32HostMessageInvocation *invocation);
extern "C" LC32HostMessageTwoU64 LC32InvokeHostMessageTwoU64(
    const LC32HostMessageInvocation *invocation);
extern "C" LC32HostMessageFourDoubles LC32InvokeHostMessageFourDoubles(
    const LC32HostMessageInvocation *invocation);
extern "C" LC32_SixDoubles LC32InvokeHostMessageSixDoubles(
    const LC32HostMessageInvocation *invocation);
extern "C" void LC32InvokeHostMessageIndirect(
    const LC32HostMessageInvocation *invocation, void *result);

static id LC32RetainOwnedHostObject(id object);

class LC32GuestHostCallQuiescence {
public:
    LC32GuestHostCallQuiescence()
        : active(Dynarmic_guest_host_call_quiescence_begin()) {}

    ~LC32GuestHostCallQuiescence() {
        finish();
    }

    void finish() {
        if (!active) {
            return;
        }
        active = false;
        Dynarmic_guest_host_call_quiescence_end();
    }

    LC32GuestHostCallQuiescence(
        const LC32GuestHostCallQuiescence &) = delete;
    LC32GuestHostCallQuiescence &operator=(
        const LC32GuestHostCallQuiescence &) = delete;

private:
    bool active;
};

#if __has_feature(objc_arc)
static void LC32ObjCAutoreleaseWithoutARC(id object) {
    (void)objc_autorelease(object);
}
#endif

static void LC32ObjCRetainWithoutARC(id object) {
    (void)LC32RetainOwnedHostObject(object);
}

@interface LC32ObjCMethodResolver : NSObject
+ (void)registerClass:(Class)cls
           guestClass:(u32)guestClass
       guestMetaClass:(u32)guestMetaClass;
@end

static bool LC32HostObjectIsTaggedPointer(id object) {
#if defined(__arm64__)
    // ARM64 Darwin marks Objective-C tagged pointers in bit 63 (_OBJC_TAG_MASK).
    return (reinterpret_cast<uintptr_t>(object) & (uintptr_t(1) << 63)) != 0;
#elif defined(__x86_64__)
    return (reinterpret_cast<uintptr_t>(object) & uintptr_t(1)) != 0;
#else
    (void)object;
    return false;
#endif
}

static void LC32PinGuestObjectToHost(id hostObject, u32 guestObject,
                                     bool retainGuestObject);
static void LC32DrainDeferredGuestPinReleases();
static void LC32InstallGuestMirrorReferenceCounting(Class cls);
static id LC32GuestMirrorRetain(id self, SEL selector);
static void LC32GuestMirrorRelease(id self, SEL selector);
static void LC32GuestMirrorReleaseImplementation(
    id self, unsigned ownedReferenceCount = 1);
static std::mutex& LC32GuestMirrorReleaseMutex();
static void LC32RetireGuestMirrorWithTransferredReference(id hostObject);
static void LC32ClearGuestSelfIfEqualWhileSynchronized(
    id hostObject, u32 expectedGuestObject);
static void LC32ClearGuestSelfIfEqual(id hostObject,
                                      u32 expectedGuestObject);
static u32 LC32ReleaseNativeProxyOwnership(
    u32 guestObject, u64 hostAddress, bool releaseHostOwnership);
static void LC32AssociateEnumeratorOwner(
    id enumerator, id owner, bool forKeys);
static id LC32RetainEnumeratorOwner(id enumerator, bool *outForKeys);
static void LC32AssociateCollectionViewOwner(id view, id owner);
static id LC32RetainCollectionViewOwner(id view);

/*
 * Some native initializers consume the allocation's original +1 even when
 * they return the same object. A guest mirror needs an invocation-only +1 so
 * that such an initializer cannot destroy its receiver while it is running;
 * if the native call consumes the original ownership, that surviving guard
 * becomes the initializer result's +1 instead of being released afterwards.
 *
 * Keep this state thread-local and nestable. A native initializer can call
 * guest code, which can synchronously make another host call before the outer
 * invocation returns.
 */
class LC32HostInitializerInvocationScope {
public:
    explicit LC32HostInitializerInvocationScope(id candidate)
        : receiver(candidate), previous(activeScope) {
        /* Every native dispatch is a boundary, including non-initializers.
         * A synchronous nested bridge call must hide an outer initializer so
         * native releases performed by the nested call are not attributed to
         * the outer method's ownership contract. */
        activeScope = this;
    }

    ~LC32HostInitializerInvocationScope() {
        assert(activeScope == this);
        activeScope = previous;
    }

    int ownershipDelta() const {
        return nativeReceiverOwnershipDelta;
    }

    static void observeNativeRetain(id retainedObject) {
        if(!retainedObject) return;
        if(activeScope && activeScope->receiver == retainedObject) {
            activeScope->nativeReceiverOwnershipDelta++;
        }
    }

    static void observeNativeRelease(id releasedObject) {
        if(!releasedObject) return;
        if(activeScope && activeScope->receiver == releasedObject) {
            activeScope->nativeReceiverOwnershipDelta--;
        }
    }

    LC32HostInitializerInvocationScope(
        const LC32HostInitializerInvocationScope &) = delete;
    LC32HostInitializerInvocationScope &operator=(
        const LC32HostInitializerInvocationScope &) = delete;

private:
    id __unsafe_unretained receiver = nil;
    LC32HostInitializerInvocationScope *previous = nullptr;
    int nativeReceiverOwnershipDelta = 0;
    static thread_local LC32HostInitializerInvocationScope *activeScope;
};

thread_local LC32HostInitializerInvocationScope *
    LC32HostInitializerInvocationScope::activeScope = nullptr;

enum class LC32HostOwnershipOperation {
    Retain,
    WeakRetain,
};

class LC32HostOwnershipObservationSuppression {
public:
    LC32HostOwnershipObservationSuppression(
            id target, LC32HostOwnershipOperation operation)
        : target(target), operation(operation), previous(activeScope) {
        activeScope = this;
    }

    ~LC32HostOwnershipObservationSuppression() {
        assert(activeScope == this);
        activeScope = previous;
    }

    static bool consumeIfMatching(
            id object, LC32HostOwnershipOperation operation) {
        if(!activeScope || activeScope->consumed ||
           activeScope->target != object ||
           activeScope->operation != operation) {
            return false;
        }
        activeScope->consumed = true;
        return true;
    }

    LC32HostOwnershipObservationSuppression(
        const LC32HostOwnershipObservationSuppression &) = delete;
    LC32HostOwnershipObservationSuppression &operator=(
        const LC32HostOwnershipObservationSuppression &) = delete;

private:
    id __unsafe_unretained target;
    LC32HostOwnershipOperation operation;
    LC32HostOwnershipObservationSuppression *previous = nullptr;
    bool consumed = false;
    static thread_local LC32HostOwnershipObservationSuppression *activeScope;
};

thread_local LC32HostOwnershipObservationSuppression *
    LC32HostOwnershipObservationSuppression::activeScope = nullptr;

static id LC32RetainOwnedHostObject(id object) {
    if(!object) return nil;
    /* Do not inspect an explicitly-owned raw result before retaining it: it
     * may not have a registry entry yet. The custom retain IMP consults this
     * suppression state if the object turns out to be a guest mirror. */
    LC32HostOwnershipObservationSuppression suppression(
        object, LC32HostOwnershipOperation::Retain);
    return objc_retain(object);
}

extern "C" uint64_t LC32MetalBufferMappingSeq(id object);
extern "C" void LC32MetalRetireBufferGuestMappingIfSeqMatches(
    id object, uint64_t expectedSeq);

static void LC32ReleaseOwnedHostObject(id object) {
    if(!object) return;
    Method releaseMethod = class_getInstanceMethod(
        object_getClass(object), @selector(release));
    if(releaseMethod && method_getImplementation(releaseMethod) ==
            (IMP)&LC32GuestMirrorRelease) {
        LC32GuestMirrorReleaseImplementation(object);
    } else {
        objc_release(object);
    }
}

static id LC32LoadWeakRetainedHostObject(
        LC32NativeWeakSlot *location, id expectedObject) {
    LC32HostOwnershipObservationSuppression suppression(
        expectedObject, LC32HostOwnershipOperation::WeakRetain);
    return objc_loadWeakRetained(location);
}

class LC32HostInvocationReceiverGuard {
public:
    LC32HostInvocationReceiverGuard() = default;

    bool adoptRetained(id candidate) {
        if(!candidate || object) return false;
        object = candidate;
        return true;
    }

    bool acquireUnmapped(id candidate) {
        if(!candidate) return true;
        return adoptRetained(LC32RetainOwnedHostObject(candidate));
    }

    bool ownsReference() const {
        return object != nil;
    }

    bool relinquishIfEqual(id candidate) {
        if(!object || object != candidate) return false;
        object = nil;
        return true;
    }

    void releaseNow() {
        if(!object) return;

        id __unsafe_unretained ownedObject = object;
        object = nil;

        /* Releasing the invocation-only +1 may be the operation which begins
         * native teardown and calls back into guest code. Keep the emulated
         * register state quiescent for that entire transition too, not only
         * for the objc_msgSend which preceded it. */
        LC32GuestHostCallQuiescence quiescence;

        /*
         * A synthesized mirror coordinates its final native release with the
         * guest lifetime pin. Call that implementation directly when the
         * object kept its guest class, instead of relying on objc_release's
         * cached custom-RR decision. An initializer is allowed to replace or
         * change the allocated object, so fall back to normal dynamic release
         * when the current class no longer carries our override.
         */
        LC32ReleaseOwnedHostObject(ownedObject);
        quiescence.finish();
    }

    ~LC32HostInvocationReceiverGuard() {
        releaseNow();
    }

    LC32HostInvocationReceiverGuard(
        const LC32HostInvocationReceiverGuard &) = delete;
    LC32HostInvocationReceiverGuard &operator=(
        const LC32HostInvocationReceiverGuard &) = delete;

private:
    id __unsafe_unretained object = nil;
};

static const void *LC32GuestLifetimePinKey =
    &LC32GuestLifetimePinKey;
static const void *kGuestClass = &kGuestClass;
static const void *kGuestSelf = &kGuestSelf;

/*
 * NSOperation ownership diagnostics are intentionally runtime-gated because
 * retain/release traffic is both frequent and timing-sensitive.  Keep a raw
 * address registry so a final setCompletionBlock: sent through a stale guest
 * proxy can be diagnosed without messaging (and crashing on) the freed native
 * receiver.  Enable with LC32_OPERATION_TRACE=1.
 */
struct LC32OperationTraceRecord {
    u32 guestObject;
    bool alive;
    std::array<char, 96> className;
};

static pthread_once_t LC32OperationTraceOnce = PTHREAD_ONCE_INIT;
static bool LC32OperationTraceIsEnabled;
static std::atomic<u64> LC32OperationTraceSequence{0};

static pthread_once_t LC32NetworkTraceOnce = PTHREAD_ONCE_INIT;
static bool LC32NetworkTraceIsEnabled;
static pthread_once_t LC32GuestCallbackTraceOnce = PTHREAD_ONCE_INIT;
static bool LC32GuestCallbackTraceIsEnabled;
static pthread_once_t LC32BlockArgumentTraceOnce = PTHREAD_ONCE_INIT;
static bool LC32BlockArgumentTraceIsEnabled;

static void LC32InitializeNetworkTrace() {
    const char *value = getenv("LC32_NETWORK_TRACE");
    LC32NetworkTraceIsEnabled =
        value && value[0] && strcmp(value, "0") != 0;
}

static bool LC32NetworkTraceEnabled() {
    pthread_once(&LC32NetworkTraceOnce, LC32InitializeNetworkTrace);
    return LC32NetworkTraceIsEnabled;
}

static void LC32InitializeGuestCallbackTrace() {
    const char *value = getenv("LC32_CALLBACK_TRACE");
    LC32GuestCallbackTraceIsEnabled =
        value && value[0] && strcmp(value, "0") != 0;
}

static bool LC32GuestCallbackTraceEnabled() {
    pthread_once(&LC32GuestCallbackTraceOnce,
                 LC32InitializeGuestCallbackTrace);
    return LC32GuestCallbackTraceIsEnabled;
}

static void LC32InitializeBlockArgumentTrace() {
    const char *value = getenv("LC32_BLOCK_TRACE");
    LC32BlockArgumentTraceIsEnabled =
        value && value[0] && strcmp(value, "0") != 0;
}

static bool LC32BlockArgumentTraceEnabled() {
    pthread_once(&LC32BlockArgumentTraceOnce,
                 LC32InitializeBlockArgumentTrace);
    return LC32BlockArgumentTraceIsEnabled;
}

static void LC32TraceGuestMethodCallback(id receiver, SEL selector) {
    if(!LC32GuestCallbackTraceEnabled()) return;
    NSOperationQueue *operationQueue = NSOperationQueue.currentQueue;
    const char *queueLabel = dispatch_queue_get_label(
        DISPATCH_CURRENT_QUEUE_LABEL);
    fprintf(stderr,
        "LC32 callback: %c[%s %s] registered=%d "
        "hostThread=%p main=%d dispatch=%s operationQueue=%p "
        "operationMain=%d\n",
        object_isClass(receiver) ? '+' : '-',
        receiver ? class_getName(object_getClass(receiver)) : "(null)",
        selector ? sel_getName(selector) : "(null)",
        Dynarmic_guest_thread_is_registered(),
        (void *)pthread_self(), pthread_main_np(), queueLabel ?: "",
        operationQueue, operationQueue != nil &&
            operationQueue == NSOperationQueue.mainQueue);
    fflush(stderr);
}

static void LC32TraceNativeNetworkObject(const char *direction,
                                          SEL selector,
                                          unsigned int argumentIndex,
                                          id object) {
    if(!LC32NetworkTraceEnabled() || !object) return;

    @autoreleasepool {
        @try {
            if([object isKindOfClass:NSURLRequest.class]) {
                NSURLRequest *request = (NSURLRequest *)object;
                fprintf(stderr,
                    "LC32 network %s %s arg=%u request=%s %s headers=%s\n",
                    direction, sel_getName(selector), argumentIndex,
                    request.HTTPMethod.UTF8String ?: "?",
                    request.URL.absoluteString.UTF8String ?: "?",
                    request.allHTTPHeaderFields.description.UTF8String ?: "{}");
            } else if([object isKindOfClass:NSHTTPURLResponse.class]) {
                NSHTTPURLResponse *response = (NSHTTPURLResponse *)object;
                fprintf(stderr,
                    "LC32 network %s %s arg=%u response=%ld %s headers=%s\n",
                    direction, sel_getName(selector), argumentIndex,
                    (long)response.statusCode,
                    response.URL.absoluteString.UTF8String ?: "?",
                    response.allHeaderFields.description.UTF8String ?: "{}");
            } else if([object isKindOfClass:NSError.class]) {
                NSError *error = (NSError *)object;
                fprintf(stderr,
                    "LC32 network %s %s arg=%u error=%s\n",
                    direction, sel_getName(selector), argumentIndex,
                    error.description.UTF8String ?: "?");
            }
        } @catch(NSException *exception) {
            if (LC32IsGuestCrashException(exception)) {
                @throw;
            }
            fprintf(stderr,
                "LC32 network trace failed for %s arg=%u: %s\n",
                sel_getName(selector), argumentIndex,
                exception.description.UTF8String ?: "?");
        }
    }
}

static void LC32InitializeOperationTrace() {
    const char *value = getenv("LC32_OPERATION_TRACE");
    LC32OperationTraceIsEnabled =
        value && value[0] && strcmp(value, "0") != 0;
}

static bool LC32OperationTraceEnabled() {
    pthread_once(&LC32OperationTraceOnce, LC32InitializeOperationTrace);
    return LC32OperationTraceIsEnabled;
}

static std::mutex& LC32OperationTraceMutex() {
    static std::mutex *mutex = new std::mutex;
    return *mutex;
}

static std::unordered_map<u64, LC32OperationTraceRecord>&
LC32OperationTraceRecords() {
    static auto *records =
        new std::unordered_map<u64, LC32OperationTraceRecord>;
    return *records;
}

static void LC32OperationTraceGuestContext(u32 *pc, u32 *lr) {
    *pc = 0;
    *lr = 0;
    if(!threadHandle.jit) return;
    const auto &registers = threadHandle.jit->Regs();
    *pc = registers[Reg::PC];
    *lr = registers[Reg::LR];
}

static bool LC32HostObjectIsOperation(id object) {
    if(!object) return false;
    Class operationClass = objc_getClass("NSOperation");
    return operationClass && [object isKindOfClass:operationClass];
}

static void LC32OperationTraceRemember(id object, u32 guestObject,
                                       bool alive) {
    if(!LC32OperationTraceEnabled() || !object) return;

    const u64 address = (u64)object;
    LC32OperationTraceRecord record = {};
    record.guestObject = guestObject;
    record.alive = alive;
    const char *name = class_getName(object_getClass(object));
    if(name) {
        snprintf(record.className.data(), record.className.size(), "%s", name);
    }
    std::lock_guard<std::mutex> lock(LC32OperationTraceMutex());
    LC32OperationTraceRecords()[address] = record;
}

static bool LC32OperationTraceLookup(
        u64 address, LC32OperationTraceRecord *record) {
    if(!LC32OperationTraceEnabled()) return false;
    std::lock_guard<std::mutex> lock(LC32OperationTraceMutex());
    auto iterator = LC32OperationTraceRecords().find(address);
    if(iterator == LC32OperationTraceRecords().end()) return false;
    *record = iterator->second;
    return true;
}

static void LC32OperationTracePrint(const char *event, u64 hostObject,
                                    const LC32OperationTraceRecord &record,
                                    long nativeRetainCount,
                                    u64 detail = 0) {
    u32 pc, lr;
    LC32OperationTraceGuestContext(&pc, &lr);
    const u64 sequence = LC32OperationTraceSequence.fetch_add(
        1, std::memory_order_relaxed) + 1;
    fprintf(stderr,
        "LC32 operation trace #%llu %s host=0x%llx guest=0x%x "
        "class=%s alive=%d nativeRC=%ld detail=0x%llx pc=0x%x "
        "lr=0x%x thread=%p\n",
        sequence, event, hostObject, record.guestObject,
        record.className[0] ? record.className.data() : "?",
        record.alive, nativeRetainCount, detail, pc, lr,
        (void *)pthread_self());
}

static void LC32OperationTraceLiveObject(const char *event, id object,
                                         u32 guestObject, u64 detail = 0) {
    if(!LC32OperationTraceEnabled() ||
       !LC32HostObjectIsOperation(object)) return;

    LC32OperationTraceRemember(object, guestObject, true);
    LC32OperationTraceRecord record = {};
    if(!LC32OperationTraceLookup((u64)object, &record)) return;
    LC32OperationTracePrint(event, (u64)object, record,
        (long)CFGetRetainCount((CFTypeRef)object), detail);
}

static void LC32OperationTraceRawSelector(id receiver, SEL selector,
                                          u64 firstArgument) {
    if(!LC32OperationTraceEnabled()) return;
    const char *selectorName = sel_getName(selector);
    const bool completion = selectorName &&
        strcmp(selectorName, "setCompletionBlock:") == 0;
    const bool ownership = selectorName &&
        (!strcmp(selectorName, "retain") ||
         !strcmp(selectorName, "release") ||
         !strcmp(selectorName, "retainCount"));
    if(!completion && !ownership) return;

    LC32OperationTraceRecord record = {};
    if(!LC32OperationTraceLookup((u64)receiver, &record)) return;
    const long nativeRetainCount = record.alive
        ? (long)CFGetRetainCount((CFTypeRef)receiver)
        : -1;
    LC32OperationTracePrint(selectorName, (u64)receiver, record,
                            nativeRetainCount,
                            completion ? firstArgument : 0);
}

static void LC32OperationTraceDeallocated(u64 hostObject, u32 guestObject,
                                          const char *className) {
    if(!LC32OperationTraceEnabled()) return;

    LC32OperationTraceRecord record = {};
    record.guestObject = guestObject;
    record.alive = false;
    if(className) {
        snprintf(record.className.data(), record.className.size(), "%s",
                 className);
    }
    {
        std::lock_guard<std::mutex> lock(LC32OperationTraceMutex());
        LC32OperationTraceRecords()[hostObject] = record;
    }
    LC32OperationTracePrint("native-dealloc", hostObject, record, 0);
}

/*
 * Guest objc_loadWeakRetained holds the ARM32 runtime's weak side-table lock
 * while it asks an object with custom RR to retain itself.  Looking up the
 * native peer through a guest associated object from that callback can retain
 * the associated value and recursively acquire the same striped lock.
 *
 * Keep the authoritative host identity in native weak storage instead.  A
 * generation makes retirement conditional so a delayed pin belonging to an
 * old object can never erase a new mapping which reuses the same ARM address.
 */
enum class LC32HostWeakMappingState : uint8_t {
    Live,
    Retiring,
    Superseded,
};

enum class LC32HostMappingLifetime : uint8_t {
    Provisional,
    Pinned,
    Permanent,
};

enum class LC32HostMappingRetirementProvenance : uint8_t {
    None,
    /* Guest -dealloc is running while its paired native +1 is still owned. */
    GuestTeardownWithNativeOwnership,
    /* Guest -dealloc is running after the native peer already disappeared. */
    GuestTeardownWithoutNativePeer,
    /* A synthesized mirror's final native +1 was transferred to retirement. */
    GuestMirrorWithTransferredReference,
    /* The lifetime pin is being destroyed by native object deallocation. */
    NativePeerDeallocating,
    /* The paired native +1 is being consumed by the finish-and-release path. */
    FinalHostRelease,
};

static bool LC32RetirementAllowsCurrentThreadInvocation(
        LC32HostMappingRetirementProvenance provenance) {
    return provenance ==
               LC32HostMappingRetirementProvenance::
                   GuestTeardownWithNativeOwnership ||
           provenance ==
               LC32HostMappingRetirementProvenance::
                   GuestMirrorWithTransferredReference;
}

static bool LC32HostObjectIsAutoreleasePool(id hostObject) {
    if(!hostObject) return false;
    Class autoreleasePoolClass = objc_getClass("NSAutoreleasePool");
    for(Class cls = object_getClass(hostObject); cls;
            cls = class_getSuperclass(cls)) {
        if(cls == autoreleasePoolClass) return true;
    }
    return false;
}

static bool LC32HostObjectIsSharedURLPlaceholder(id hostObject) {
    Class urlClass = objc_getClass("NSURL");
    if(!urlClass || object_getClass(hostObject) != urlClass) return false;

    /* NSURL's native allocation placeholder rejects weak references, even
     * though +alloc returns a shared process-lifetime object. Verify that
     * identity instead of exempting arbitrary weak-incompatible NSURLs.
     * Keep one allocation's ownership for the lifetime of the process. A
     * platform with ordinary per-allocation NSURL objects gets no exemption.
     * This runs while publishing a known-live object, outside registry locks.
     */
    static id placeholder = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id first = [urlClass alloc];
        id second = [urlClass alloc];
        if(first && first == second) {
            placeholder = first;
        } else {
            objc_release(first);
        }
        objc_release(second);
    });
    return hostObject == placeholder;
}

struct LC32HostWeakMappingEntry {
    u32 guestObject;
    u64 generation;
    u64 expectedHostAddress;
    LC32HostWeakMappingState state;
    LC32HostMappingLifetime lifetime;
    u64 retiringOwnerThreadToken;
    LC32HostMappingRetirementProvenance retirementProvenance;
    /* The thread whose root -dealloc is about to free the guest allocation, or
     * has done so, while this entry stays for the rest of its teardown. */
    u64 guestFreedByThreadToken = 0;
    LC32NativeWeakSlot weakHostObject;
    bool weakCompatible;
    bool invocationRetainCompatible;
    bool immortalOpaqueCF;
    /* Diagnostics only: the native class name at publication. LiveExec32
     * never disposes classes, so the runtime's string outlives the entry. */
    const char *hostClassName;
    /* Only ordinary/logical guest decrements acquire this private gate.
     * Native weak RR and guest weak-retain callbacks never take it. */
    std::mutex nativeProxyReleaseMutex;

    LC32HostWeakMappingEntry(id hostObject, u32 guest, u64 serial,
                             LC32HostMappingLifetime mappingLifetime,
                             bool isImmortalOpaqueCF = false)
        : guestObject(guest), generation(serial),
          expectedHostAddress((u64)hostObject),
          state(LC32HostWeakMappingState::Live),
          lifetime(mappingLifetime), retiringOwnerThreadToken(0),
          retirementProvenance(
              LC32HostMappingRetirementProvenance::None),
          weakHostObject(nil), weakCompatible(false),
          invocationRetainCompatible(true),
          immortalOpaqueCF(isImmortalOpaqueCF),
          hostClassName(class_getName(object_getClass(hostObject))) {
        /* NSAutoreleasePool uses its object as a one-shot pool token. A
         * balanced retain/release around -init or -drain can pop that token
         * early on modern Foundation, so its guest owner remains the call
         * lifetime instead of adding an invocation-only native reference.
         * The verified shared URL placeholder likewise needs no invocation
         * lease: our cached allocation keeps its exact address alive. */
        invocationRetainCompatible =
            !LC32HostObjectIsAutoreleasePool(hostObject) &&
            !LC32HostObjectIsSharedURLPlaceholder(hostObject);
        /* Weak-host-incompatible objects become a live entry containing nil;
         * a guest weak load then fails safely instead of raising here. */
#if __has_feature(objc_arc)
        weakCompatible =
            objc_storeWeakOrNil(&weakHostObject, hostObject) == hostObject;
#else
        weakCompatible =
            objc_initWeakOrNil(&weakHostObject, hostObject) == hostObject;
#endif
    }

    ~LC32HostWeakMappingEntry() {
#if !__has_feature(objc_arc)
        objc_destroyWeak(&weakHostObject);
#endif
    }
};

struct LC32HostWeakRegistry {
    std::mutex mutex;
    std::unordered_map<u32,
        std::shared_ptr<LC32HostWeakMappingEntry>> entries;
    /* A native class-cluster allocation placeholder can be shared by more
     * than one guest allocation, so the reverse index is intentionally not a
     * one-to-one map. The guest-keyed entries above remain authoritative. */
    std::unordered_multimap<u64, u32> guestObjectsByHostAddress;
    /* Guest root -dealloc detaches a dead peer before freeing its allocation.
     * Keep native addresses noncallable until lifetime-pin cleanup, without
     * reserving ARM32 addresses which can already be reused. */
    std::unordered_map<u64,
        std::shared_ptr<LC32HostWeakMappingEntry>> retiringEntries;
    bool hostAddressIndexUsable = true;
    std::atomic<size_t> liveTaggedProxyCount{0};
    std::atomic<u64> nextGeneration{1};
    dispatch_queue_t deferredReleaseQueue;

    LC32HostWeakRegistry()
        : deferredReleaseQueue(dispatch_queue_create(
              "org.liveexec32.host-weak-release", DISPATCH_QUEUE_SERIAL)) {}
};

static LC32HostWeakRegistry& LC32HostWeakMappings() {
    /* Host weak slots and their synchronization intentionally survive process
     * teardown; Objective-C framework destruction order is not deterministic. */
    static LC32HostWeakRegistry *registry = new LC32HostWeakRegistry;
    return *registry;
}

static void LC32DisableHostAddressIndexLocked(
        LC32HostWeakRegistry &registry) {
    registry.hostAddressIndexUsable = false;
    registry.guestObjectsByHostAddress.clear();
}

static void LC32IndexHostMappingLocked(
        LC32HostWeakRegistry &registry,
        const std::shared_ptr<LC32HostWeakMappingEntry>& entry) {
    if(!entry) return;
    if(LC32HostObjectIsTaggedPointer(
            (id)(uintptr_t)entry->expectedHostAddress)) {
        registry.liveTaggedProxyCount.fetch_add(1, std::memory_order_release);
    }
    if(!registry.hostAddressIndexUsable) return;
    try {
        registry.guestObjectsByHostAddress.emplace(
            entry->expectedHostAddress, entry->guestObject);
    } catch(const std::bad_alloc &) {
        /* Correctness does not depend on this acceleration structure. A
         * failed insertion permanently selects the authoritative linear scan
         * rather than leaving a partially indexed registry. */
        LC32DisableHostAddressIndexLocked(registry);
    }
}

static void LC32UnindexHostMappingLocked(
        LC32HostWeakRegistry &registry,
        const std::shared_ptr<LC32HostWeakMappingEntry>& entry) {
    if(!entry) return;
    if(LC32HostObjectIsTaggedPointer(
            (id)(uintptr_t)entry->expectedHostAddress)) {
        size_t previous =
            registry.liveTaggedProxyCount.load(std::memory_order_relaxed);
        while(previous > 0 &&
              !registry.liveTaggedProxyCount.compare_exchange_weak(
                  previous, previous - 1, std::memory_order_acq_rel,
                  std::memory_order_relaxed)) {
        }
    }
    if(!registry.hostAddressIndexUsable) return;
    auto range = registry.guestObjectsByHostAddress.equal_range(
        entry->expectedHostAddress);
    for(auto iterator = range.first; iterator != range.second;) {
        if(iterator->second == entry->guestObject) {
            iterator = registry.guestObjectsByHostAddress.erase(iterator);
        } else {
            ++iterator;
        }
    }
}

static void LC32DeferHostWeakEntryRelease(
        std::shared_ptr<LC32HostWeakMappingEntry> entry) {
    if(!entry) return;
    /* The SVC path runs inside guest objc_loadWeakRetained while its weak
     * SideTable stripe is locked.  Keep the final native weak-slot teardown
     * off that thread even if registry retirement races this lookup. */
    dispatch_async(LC32HostWeakMappings().deferredReleaseQueue, ^{
        (void)entry->generation;
    });
}

static u64 LC32NextHostWeakGeneration() {
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    u64 generation = registry.nextGeneration.fetch_add(
        1, std::memory_order_relaxed);
    if(generation) return generation;
    /* A wrap is practically unreachable, but zero is reserved for "none". */
    do {
        generation = registry.nextGeneration.fetch_add(
            1, std::memory_order_relaxed);
    } while(!generation);
    return generation;
}

static u64 LC32CurrentHostMappingThreadToken() {
    static std::atomic<u64> nextToken{1};
    static thread_local const u64 token = [] {
        u64 value = nextToken.fetch_add(1, std::memory_order_relaxed);
        if(value) return value;
        do {
            value = nextToken.fetch_add(1, std::memory_order_relaxed);
        } while(!value);
        return value;
    }();
    return token;
}

static u64 LC32PublishHostMapping(
        id hostObject, u32 guestObject,
        LC32HostMappingLifetime requestedLifetime,
        bool isImmortalOpaqueCF = false) {
    if(!hostObject || !guestObject) return 0;

    const u64 generation = LC32NextHostWeakGeneration();
    std::shared_ptr<LC32HostWeakMappingEntry> entry;
    try {
        /* Initializing native weak storage may acquire libobjc's SideTable.
         * It must remain outside the registry mutex. */
        entry = std::make_shared<LC32HostWeakMappingEntry>(
            hostObject, guestObject, generation, requestedLifetime,
            isImmortalOpaqueCF);
    } catch(const std::bad_alloc &) {
        return 0;
    }

    std::shared_ptr<LC32HostWeakMappingEntry> replaced;
    std::shared_ptr<LC32HostWeakMappingEntry> unused;
    u64 publishedGeneration = generation;
    bool rejectedStableReplacement = false;
    u64 rejectedHostAddress = 0;
    const char *rejectedHostClassName = nullptr;
    LC32HostMappingLifetime rejectedLifetime =
        LC32HostMappingLifetime::Provisional;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end()) {
            try {
                registry.entries.emplace(guestObject, entry);
                LC32IndexHostMappingLocked(registry, entry);
            } catch(const std::bad_alloc &) {
                publishedGeneration = 0;
                unused = std::move(entry);
            }
        } else if(iterator->second->state ==
                      LC32HostWeakMappingState::Live &&
                  iterator->second->expectedHostAddress ==
                      (u64)hostObject) {
            /* A host lifetime pin promotes the provisional publication which
             * preceded it.  Reuse the exact generation stored by that pin so
             * its delayed retirement remains conditional.  Later guest-side
             * publications of the same pair must never demote it. */
            if(requestedLifetime == LC32HostMappingLifetime::Pinned &&
                    iterator->second->lifetime ==
                        LC32HostMappingLifetime::Provisional) {
                iterator->second->lifetime =
                    LC32HostMappingLifetime::Pinned;
            } else if(requestedLifetime ==
                          LC32HostMappingLifetime::Permanent &&
                      iterator->second->lifetime ==
                          LC32HostMappingLifetime::Provisional) {
                iterator->second->lifetime =
                    LC32HostMappingLifetime::Permanent;
            }
            if(isImmortalOpaqueCF &&
                    iterator->second->lifetime ==
                        LC32HostMappingLifetime::Permanent) {
                iterator->second->immortalOpaqueCF = true;
            }
            publishedGeneration = iterator->second->generation;
            unused = std::move(entry);
        } else if(iterator->second->state ==
                      LC32HostWeakMappingState::Live &&
                  iterator->second->lifetime !=
                      LC32HostMappingLifetime::Provisional) {
            /* Pinned and permanent pairs are immutable.  A Retiring entry is
             * deliberately excluded: a newly allocated pair may reuse both
             * raw addresses and still requires a fresh generation. */
            rejectedStableReplacement = true;
            rejectedHostAddress =
                iterator->second->expectedHostAddress;
            rejectedHostClassName = iterator->second->hostClassName;
            rejectedLifetime = iterator->second->lifetime;
            publishedGeneration = 0;
            unused = std::move(entry);
        } else {
            iterator->second->state =
                LC32HostWeakMappingState::Superseded;
            LC32UnindexHostMappingLocked(registry, iterator->second);
            replaced = std::move(iterator->second);
            iterator->second = entry;
            LC32IndexHostMappingLocked(registry, entry);
        }
    }

    if(rejectedStableReplacement) {
        fprintf(stderr,
            "LC32: refusing to replace %s host mapping for guest 0x%x "
            "(old host 0x%llx %s, new host 0x%llx %s)\n",
            rejectedLifetime == LC32HostMappingLifetime::Pinned
                ? "pinned" : "permanent",
            guestObject,
            (unsigned long long)rejectedHostAddress,
            rejectedHostClassName ?: "?",
            (unsigned long long)(u64)hostObject,
            class_getName(object_getClass(hostObject)));
    }
    LC32DeferHostWeakEntryRelease(std::move(unused));
    LC32DeferHostWeakEntryRelease(std::move(replaced));
    return publishedGeneration;
}

static u64 LC32RegisterHostWeakMapping(id hostObject, u32 guestObject) {
    return LC32PublishHostMapping(
        hostObject, guestObject, LC32HostMappingLifetime::Pinned);
}

/*
 * The entry is left over from an object whose guest allocation is gone: to
 * every other thread the address can only name a new object that has no
 * mapping yet. (BioShock: a worker freed a string, the main thread got the
 * same address for a UILabel, and -addObject: received nil.) The freeing
 * thread still needs the old mapping until its -dealloc has returned, which
 * is before FinalHostRelease. Call with the registry locked.
 */
static bool LC32MappingIsOfFreedGuestLocked(
        const LC32HostWeakMappingEntry &entry, u64 currentThreadToken) {
    return entry.state == LC32HostWeakMappingState::Retiring &&
        entry.guestFreedByThreadToken != 0 &&
        (entry.guestFreedByThreadToken != currentThreadToken ||
         entry.retirementProvenance ==
             LC32HostMappingRetirementProvenance::FinalHostRelease);
}

extern "C" u64 LC32LookupHostMapping(u32 guestObject) {
    if(!guestObject) return 0;

    const u64 currentThreadToken = LC32CurrentHostMappingThreadToken();
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator == registry.entries.end()) {
        return 0;
    }
    if(iterator->second->state == LC32HostWeakMappingState::Live) {
        return iterator->second->expectedHostAddress;
    }
    if(LC32MappingIsOfFreedGuestLocked(
            *iterator->second, currentThreadToken)) return 0;
    /* Only retirement paths which explicitly own a native lifetime lease may
     * keep resolving the raw address. LC32GuestLifetimePin can also publish a
     * Retiring entry while its native peer is already deallocating; thread
     * identity alone must never make that dead address callable. */
    if(iterator->second->state != LC32HostWeakMappingState::Retiring ||
            !LC32RetirementAllowsCurrentThreadInvocation(
                iterator->second->retirementProvenance) ||
            iterator->second->retiringOwnerThreadToken !=
                currentThreadToken) {
        return LC32_HOST_MAPPING_DEAD;
    }
    return iterator->second->expectedHostAddress;
}

enum class LC32HostInvocationMappingKind : uint8_t {
    Unmapped,
    Live,
    Permanent,
    RetiringOnCurrentThread,
    MappedDead,
};

struct LC32HostInvocationMappingSnapshot {
    LC32HostInvocationMappingKind kind;
    std::shared_ptr<LC32HostWeakMappingEntry> entry;
};

static LC32HostInvocationMappingSnapshot
LC32SnapshotHostInvocationMapping(u64 hostAddress) {
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    const u64 currentThreadToken = LC32CurrentHostMappingThreadToken();
    std::shared_ptr<LC32HostWeakMappingEntry> liveEntry;
    std::shared_ptr<LC32HostWeakMappingEntry> retiringEntry;
    bool foundAddress = false;

    std::lock_guard<std::mutex> lock(registry.mutex);
    const auto consider = [&](u32 guestObject) {
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end()) return;
        const std::shared_ptr<LC32HostWeakMappingEntry>& entry =
            iterator->second;
        if(entry->expectedHostAddress != hostAddress) return;
        foundAddress = true;
        if(entry->state == LC32HostWeakMappingState::Live) {
            const bool entryIsPermanent = entry->lifetime ==
                LC32HostMappingLifetime::Permanent;
            const bool selectedIsPermanent = liveEntry &&
                liveEntry->lifetime == LC32HostMappingLifetime::Permanent;
            if(!liveEntry || (entryIsPermanent && !selectedIsPermanent) ||
               (entryIsPermanent == selectedIsPermanent &&
                entry->generation > liveEntry->generation)) {
                liveEntry = entry;
            }
        } else if(!retiringEntry &&
                  entry->state == LC32HostWeakMappingState::Retiring &&
                  LC32RetirementAllowsCurrentThreadInvocation(
                      entry->retirementProvenance) &&
                  entry->retiringOwnerThreadToken == currentThreadToken) {
            retiringEntry = entry;
        }
    };

    if(registry.hostAddressIndexUsable) {
        auto range = registry.guestObjectsByHostAddress.equal_range(
            hostAddress);
        for(auto iterator = range.first; iterator != range.second;
                ++iterator) {
            consider(iterator->second);
        }
    } else {
        for(const auto &mapping : registry.entries) {
            consider(mapping.first);
        }
    }

    if(liveEntry) {
        return {
            liveEntry->lifetime == LC32HostMappingLifetime::Permanent
                ? LC32HostInvocationMappingKind::Permanent
                : LC32HostInvocationMappingKind::Live,
            std::move(liveEntry),
        };
    }
    if(retiringEntry) {
        return {
            LC32HostInvocationMappingKind::RetiringOnCurrentThread,
            std::move(retiringEntry),
        };
    }
    if(!foundAddress) {
        for(const auto &retiring : registry.retiringEntries) {
            if(retiring.second->expectedHostAddress == hostAddress) {
                foundAddress = true;
                break;
            }
        }
    }
    return {
        foundAddress ? LC32HostInvocationMappingKind::MappedDead
                     : LC32HostInvocationMappingKind::Unmapped,
        nullptr,
    };
}

static bool LC32HostInvocationMappingIsCurrent(
        const std::shared_ptr<LC32HostWeakMappingEntry>& entry) {
    if(!entry) return false;
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    const auto isCurrentLiveMapping = [&](u32 guestObject) {
        auto iterator = registry.entries.find(guestObject);
        return iterator != registry.entries.end() &&
            iterator->second->expectedHostAddress ==
                entry->expectedHostAddress &&
            iterator->second->state == LC32HostWeakMappingState::Live;
    };

    /* Prefer the exact generation selected before the weak load. A shared
     * class-cluster placeholder may legitimately lose that guest mapping while
     * another Live mapping to the same retained native object remains. */
    auto exact = registry.entries.find(entry->guestObject);
    if(exact != registry.entries.end() &&
       exact->second.get() == entry.get() &&
       exact->second->generation == entry->generation &&
       exact->second->state == LC32HostWeakMappingState::Live) {
        return true;
    }

    if(registry.hostAddressIndexUsable) {
        auto range = registry.guestObjectsByHostAddress.equal_range(
            entry->expectedHostAddress);
        for(auto iterator = range.first; iterator != range.second;
                ++iterator) {
            if(isCurrentLiveMapping(iterator->second)) return true;
        }
    } else {
        for(const auto &mapping : registry.entries) {
            if(isCurrentLiveMapping(mapping.first)) return true;
        }
    }
    return false;
}

static bool LC32AcquireHostInvocationReceiver(
        u64 hostAddress, LC32HostInvocationReceiverGuard &guard,
        id *receiver, bool allowUnmappedReceiver) {
    if(!receiver) return false;
    *receiver = (id)(uintptr_t)hostAddress;
    if(!hostAddress) return true;
    if(LC32HostObjectIsTaggedPointer(*receiver)) {
        /* Tagged pointers are value-encoded and immortal in libobjc; they can
         * never be freed or recycled as another object, even if a provisional
         * guest proxy for the same value is retiring concurrently. */
        return true;
    }

    const auto acquireExplicitlyOwnedRawReceiver = [&]() {
        if(!allowUnmappedReceiver ||
                !guard.acquireUnmapped(*receiver)) {
            return false;
        }
        return true;
    };

    LC32HostInvocationMappingSnapshot snapshot =
        LC32SnapshotHostInvocationMapping(hostAddress);
    switch(snapshot.kind) {
        case LC32HostInvocationMappingKind::Permanent:
        case LC32HostInvocationMappingKind::RetiringOnCurrentThread:
            /* Classes/process-lifetime constants cannot disappear. During
             * same-thread retirement, the teardown path already owns the
             * transferred root guard which keeps a guest mirror valid. */
            return true;
        case LC32HostInvocationMappingKind::MappedDead:
            /* A raw-result caller may independently own a newly allocated
             * object which reused an address still quarantined by an older
             * mapping generation. Its explicit lifetime guarantee is the only
             * case where registry evidence may be bypassed. */
            return acquireExplicitlyOwnedRawReceiver();
        case LC32HostInvocationMappingKind::Unmapped:
            /* Some valid raw results are intentionally messaged before they
             * acquire a guest mapping (notably class-cluster init results).
             * There is no weak slot with which to promote those atomically;
             * use normal Objective-C ownership for that narrow fallback.
             * Never inspect the object's class first: an erased stale mapping
             * is indistinguishable from this case until it is retained. */
            return acquireExplicitlyOwnedRawReceiver();
        case LC32HostInvocationMappingKind::Live:
            break;
    }

    if(!snapshot.entry->invocationRetainCompatible) {
        return LC32HostInvocationMappingIsCurrent(snapshot.entry);
    }

    id retainedReceiver = nil;
    if(snapshot.entry->weakCompatible) {
        /* The captured shared_ptr keeps the weak slot allocated. Never perform
         * this load under the registry mutex: custom weak RR runs while
         * libobjc holds its SideTable lock and may reenter the bridge. */
        retainedReceiver = LC32LoadWeakRetainedHostObject(
            &snapshot.entry->weakHostObject,
            (id)(uintptr_t)snapshot.entry->expectedHostAddress);
        if(!retainedReceiver) {
            return acquireExplicitlyOwnedRawReceiver();
        }
        if(!guard.adoptRetained(retainedReceiver)) {
            LC32GuestHostCallQuiescence quiescence;
            LC32ReleaseOwnedHostObject(retainedReceiver);
            quiescence.finish();
            return false;
        }
        if((u64)retainedReceiver != hostAddress) return false;
    } else {
        /* There is no atomic way to retain a weak-incompatible mapped object
         * from its raw address. Permanent objects and NSAutoreleasePool were
         * handled above; reject every other case instead of racing dealloc in
         * objc_retain. */
        return acquireExplicitlyOwnedRawReceiver();
    }

    return LC32HostInvocationMappingIsCurrent(snapshot.entry);
}

static u32 LC32ClearHostMappingIfEqual(
        u32 guestObject, u64 expectedHostAddress) {
    if(!guestObject || !expectedHostAddress) return 0;

    id expectedHostObject = (id)(uintptr_t)expectedHostAddress;
    std::shared_ptr<LC32HostWeakMappingEntry> removed;
    const auto eraseLocked = [&]() -> u32 {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end()) {
            return 1;
        }
        if(iterator->second->expectedHostAddress != expectedHostAddress) {
            /* The old guest object may already have completed -dealloc and
             * its ARM address may now name a new pair.  A conditional clear
             * which loses that ABA race has still succeeded: preserving the
             * newer entry is exactly its contract. */
            return 1;
        }
        iterator->second->state = LC32HostWeakMappingState::Superseded;
        LC32UnindexHostMappingLocked(registry, iterator->second);
        removed = std::move(iterator->second);
        registry.entries.erase(iterator);
        return 1;
    };
    u32 result = 0;
    if(LC32HostObjectIsTaggedPointer(expectedHostObject)) {
        // Tagged pointers are looked up in the registry under @synchronized(host)
        // before guest _objc_rootTryRetain; keep erase serialized with that path.
        @synchronized(expectedHostObject) {
            result = eraseLocked();
        }
    } else {
        result = eraseLocked();
    }
    LC32DeferHostWeakEntryRelease(std::move(removed));
    return result;
}

struct LC32PendingGuestMappingTeardown {
    u32 guestObject;
    u64 generation;
    u64 expectedHostAddress;
    u64 retainedHostObject;
    LC32HostMappingRetirementProvenance provenance;
    std::shared_ptr<LC32HostWeakMappingEntry> entry;
};

static std::mutex& LC32PendingGuestMappingTeardownMutex() {
    static std::mutex *mutex = new std::mutex;
    return *mutex;
}

static std::unordered_map<u32, LC32PendingGuestMappingTeardown>&
LC32PendingGuestMappingTeardowns() {
    static auto *teardowns =
        new std::unordered_map<u32, LC32PendingGuestMappingTeardown>;
    return *teardowns;
}

static u32 LC32CreatePendingGuestMappingTeardown(
        const std::shared_ptr<LC32HostWeakMappingEntry>& entry,
        LC32HostMappingRetirementProvenance provenance,
        id retainedHostObject) {
    if(!entry) return 0;
    static u32 nextToken = 1;
    std::lock_guard<std::mutex> lock(
        LC32PendingGuestMappingTeardownMutex());
    auto &teardowns = LC32PendingGuestMappingTeardowns();
    for(;;) {
        const u32 token = nextToken++;
        if(!nextToken) nextToken = 1;
        if(!token || teardowns.count(token)) continue;
        try {
            teardowns.emplace(token, LC32PendingGuestMappingTeardown{
                entry->guestObject, entry->generation,
                entry->expectedHostAddress, (u64)retainedHostObject,
                provenance, entry,
            });
        } catch(const std::bad_alloc &) {
            return 0;
        }
        return token;
    }
}

static bool LC32TakePendingGuestMappingTeardown(
        u32 token, u32 guestObject,
        LC32PendingGuestMappingTeardown *result) {
    if(!token || !guestObject || !result) return false;
    std::lock_guard<std::mutex> lock(
        LC32PendingGuestMappingTeardownMutex());
    auto &teardowns = LC32PendingGuestMappingTeardowns();
    auto iterator = teardowns.find(token);
    if(iterator == teardowns.end() ||
            iterator->second.guestObject != guestObject) {
        return false;
    }
    *result = std::move(iterator->second);
    teardowns.erase(iterator);
    return true;
}

static u32 LC32BeginGuestMappingTeardown(
        u32 guestObject, u64 expectedHostAddress) {
    if(!guestObject) return 0;

    /* A native lifetime pin may already have entered deallocation and zeroed
     * its weak slot. The last remaining guest owner still needs an exact token
     * with which to remove that tombstone, but must never synchronize on or
     * otherwise dereference the former native address. */
    if(!expectedHostAddress) {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end() ||
           iterator->second->state !=
               LC32HostWeakMappingState::Retiring ||
           iterator->second->retirementProvenance !=
               LC32HostMappingRetirementProvenance::
                   NativePeerDeallocating) {
            return 0;
        }
        const u32 token = LC32CreatePendingGuestMappingTeardown(
            iterator->second,
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer,
            nil);
        if(!token) return 0;
        iterator->second->retiringOwnerThreadToken = 0;
        iterator->second->retirementProvenance =
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer;
        return token;
    }

    std::shared_ptr<LC32HostWeakMappingEntry> entry;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end() ||
           iterator->second->state != LC32HostWeakMappingState::Live ||
           iterator->second->lifetime !=
               LC32HostMappingLifetime::Provisional ||
           iterator->second->expectedHostAddress != expectedHostAddress) {
            return 0;
        }
        entry = iterator->second;
    }

    id retainedHostObject = nil;
    bool nativePeerIsLive = true;
    if(entry->weakCompatible && entry->invocationRetainCompatible) {
        retainedHostObject = LC32LoadWeakRetainedHostObject(
            &entry->weakHostObject,
            (id)(uintptr_t)entry->expectedHostAddress);
        nativePeerIsLive = retainedHostObject &&
            (u64)retainedHostObject == expectedHostAddress;
        if(retainedHostObject && !nativePeerIsLive) {
            LC32HostInvocationReceiverGuard rollback;
            if(!rollback.adoptRetained(retainedHostObject)) abort();
            rollback.releaseNow();
            retainedHostObject = nil;
        }
    }

    if(!nativePeerIsLive) {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end() ||
           iterator->second.get() != entry.get() ||
           iterator->second->generation != entry->generation ||
           iterator->second->expectedHostAddress != expectedHostAddress ||
           !((iterator->second->state ==
                  LC32HostWeakMappingState::Live &&
              iterator->second->lifetime ==
                  LC32HostMappingLifetime::Provisional) ||
             (iterator->second->state ==
                  LC32HostWeakMappingState::Retiring &&
              iterator->second->retirementProvenance ==
                  LC32HostMappingRetirementProvenance::
                      NativePeerDeallocating))) {
            return 0;
        }
        const u32 token = LC32CreatePendingGuestMappingTeardown(
            iterator->second,
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer,
            nil);
        if(!token) return 0;
        iterator->second->state = LC32HostWeakMappingState::Retiring;
        iterator->second->retiringOwnerThreadToken = 0;
        iterator->second->retirementProvenance =
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer;
        return token;
    }

    id hostObject = retainedHostObject ?: (id)(uintptr_t)expectedHostAddress;
    u32 token = 0;
    /* Publish retirement under the same host->registry lock order used by
     * host-to-guest conversion. The promoted native +1 remains owned by the
     * pending token until Finish, so every host monitor access below is safe. */
    @synchronized(hostObject) {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator != registry.entries.end() &&
           iterator->second.get() == entry.get() &&
           iterator->second->generation == entry->generation &&
           iterator->second->state == LC32HostWeakMappingState::Live &&
           iterator->second->lifetime ==
               LC32HostMappingLifetime::Provisional &&
           iterator->second->expectedHostAddress == expectedHostAddress) {
            token = LC32CreatePendingGuestMappingTeardown(
                iterator->second,
                LC32HostMappingRetirementProvenance::
                    GuestTeardownWithNativeOwnership,
                retainedHostObject);
            if(token) {
                iterator->second->state =
                    LC32HostWeakMappingState::Retiring;
                iterator->second->retiringOwnerThreadToken =
                    LC32CurrentHostMappingThreadToken();
                iterator->second->retirementProvenance =
                    LC32HostMappingRetirementProvenance::
                        GuestTeardownWithNativeOwnership;
                retainedHostObject = nil;
            }
        }
    }
    if(retainedHostObject) {
        LC32HostInvocationReceiverGuard rollback;
        if(!rollback.adoptRetained(retainedHostObject)) abort();
        rollback.releaseNow();
    }
    return token;
}

static u32 LC32FinishGuestMappingTeardown(
        u32 guestObject, u32 token, bool releaseHostOwnership) {
    LC32PendingGuestMappingTeardown pending = {};
    if(!LC32TakePendingGuestMappingTeardown(
            token, guestObject, &pending)) return 0;

    auto releaseRetainedHostObject = [&] {
        if(!pending.retainedHostObject) return;
        LC32HostInvocationReceiverGuard guard;
        if(!guard.adoptRetained(
                (id)(uintptr_t)pending.retainedHostObject)) abort();
        pending.retainedHostObject = 0;
        guard.releaseNow();
    };

    if(pending.provenance ==
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer) {
        std::shared_ptr<LC32HostWeakMappingEntry> removed;
        bool invalidCurrentGeneration = false;
        {
            LC32HostWeakRegistry &registry = LC32HostWeakMappings();
            std::lock_guard<std::mutex> lock(registry.mutex);
            auto iterator = registry.entries.find(guestObject);
            if(iterator != registry.entries.end() &&
               iterator->second.get() == pending.entry.get() &&
               iterator->second->generation == pending.generation) {
                if(iterator->second->state !=
                       LC32HostWeakMappingState::Retiring ||
                   iterator->second->expectedHostAddress !=
                       pending.expectedHostAddress ||
                   iterator->second->retirementProvenance !=
                       pending.provenance) {
                    invalidCurrentGeneration = true;
                } else {
                    iterator->second->state =
                        LC32HostWeakMappingState::Superseded;
                    LC32UnindexHostMappingLocked(
                        registry, iterator->second);
                    removed = std::move(iterator->second);
                    registry.entries.erase(iterator);
                }
            }
        }
        LC32DeferHostWeakEntryRelease(std::move(removed));
        LC32DeferHostWeakEntryRelease(std::move(pending.entry));
        return invalidCurrentGeneration ? 0 : 1;
    }

    if(pending.provenance !=
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithNativeOwnership) {
        releaseRetainedHostObject();
        LC32DeferHostWeakEntryRelease(std::move(pending.entry));
        return 0;
    }

    id hostObject = (id)(uintptr_t)pending.expectedHostAddress;
    std::shared_ptr<LC32HostWeakMappingEntry> removedCurrent;
    bool clearOldReverseMapping = false;
    bool invalidCurrentGeneration = false;
    @synchronized(hostObject) {
        {
            LC32HostWeakRegistry &registry = LC32HostWeakMappings();
            std::lock_guard<std::mutex> lock(registry.mutex);
            auto iterator = registry.entries.find(guestObject);
            if(iterator == registry.entries.end()) {
                clearOldReverseMapping = true;
            } else if(iterator->second->generation == pending.generation) {
                if(iterator->second->state !=
                        LC32HostWeakMappingState::Retiring ||
                        iterator->second->expectedHostAddress !=
                            pending.expectedHostAddress ||
                        iterator->second->retirementProvenance !=
                            pending.provenance) {
                    invalidCurrentGeneration = true;
                } else if(releaseHostOwnership) {
                    /* Keep this exact generation indexed while its paired
                     * native +1 is consumed below. It is no longer callable:
                     * native -release may begin deallocation and reenter the
                     * bridge before the entry is finally removed. */
                    iterator->second->retirementProvenance =
                        LC32HostMappingRetirementProvenance::
                            FinalHostRelease;
                    clearOldReverseMapping = true;
                } else {
                    iterator->second->state =
                        LC32HostWeakMappingState::Superseded;
                    LC32UnindexHostMappingLocked(
                        registry, iterator->second);
                    removedCurrent = std::move(iterator->second);
                    registry.entries.erase(iterator);
                    clearOldReverseMapping = true;
                }
            } else {
                /* Same-host reuse owns the same numeric reverse pointer and
                 * must preserve it. A different host leaves the old reverse
                 * mapping stale and safe to clear under this monitor. */
                clearOldReverseMapping =
                    iterator->second->expectedHostAddress !=
                        pending.expectedHostAddress;
            }
            /* Keep the forward-map decision and reverse-map clear atomic
             * with respect to publishers. They use this same host->registry
             * lock order, so a newer same-host generation cannot appear in
             * the gap and have its reverse mapping cleared by old teardown. */
            if(!invalidCurrentGeneration && clearOldReverseMapping) {
                LC32ClearGuestSelfIfEqualWhileSynchronized(
                    hostObject, guestObject);
            }
        }
    }
    if(invalidCurrentGeneration) {
        releaseRetainedHostObject();
        LC32DeferHostWeakEntryRelease(std::move(pending.entry));
        return 0;
    }

    if(!releaseHostOwnership) {
        releaseRetainedHostObject();
        LC32DeferHostWeakEntryRelease(std::move(removedCurrent));
        LC32DeferHostWeakEntryRelease(std::move(pending.entry));
        return 1;
    }

    /* The Begin token proves that the guest still owns this exact native +1.
     * Consume it directly instead of erasing the generation and then making a
     * second raw-address SVC. The pending weak promotion keeps ordinary peers
     * alive through this operation; NSAutoreleasePool deliberately relies on
     * its paired ownership and has no extra promotion. */
    const uint64_t metalMappingSeq = pending.retainedHostObject != 0
        ? LC32MetalBufferMappingSeq(hostObject) : 0;
    {
        LC32GuestHostCallQuiescence quiescence;
        LC32ReleaseOwnedHostObject(hostObject);
        quiescence.finish();
    }
    /* Only retire a Metal buffer's guest mapping if releasing the guest's +1
     * left pending.retainedHostObject as the final reference; if a native
     * container still retains the buffer, keep its guest pages mapped. */
    if(metalMappingSeq != 0 && CFGetRetainCount((CFTypeRef)hostObject) == 1) {
        LC32MetalRetireBufferGuestMappingIfSeqMatches(
            hostObject, metalMappingSeq);
    }
    /* If the paired release left only the promotion token, dropping it may run
     * native teardown and guest callbacks. FinalHostRelease remains indexed
     * and noncallable until that complete transition returns. */
    releaseRetainedHostObject();

    /* The releases may run arbitrary teardown and allow a recycled guest
     * address to publish a newer generation. Remove only the exact entry
     * represented by the Begin token. */
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator != registry.entries.end() &&
       iterator->second.get() == pending.entry.get() &&
       iterator->second->generation == pending.generation &&
       iterator->second->expectedHostAddress ==
           pending.expectedHostAddress &&
       iterator->second->state ==
           LC32HostWeakMappingState::Retiring &&
       iterator->second->retirementProvenance ==
           LC32HostMappingRetirementProvenance::FinalHostRelease) {
        iterator->second->state =
            LC32HostWeakMappingState::Superseded;
        LC32UnindexHostMappingLocked(registry, iterator->second);
        removedCurrent = std::move(iterator->second);
        registry.entries.erase(iterator);
    }

    LC32DeferHostWeakEntryRelease(std::move(removedCurrent));
    LC32DeferHostWeakEntryRelease(std::move(pending.entry));
    return 1;
}

static bool LC32DetachRetiringGuestKey(u32 guestObject) {
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator != registry.entries.end() &&
       iterator->second->state == LC32HostWeakMappingState::Retiring &&
       !iterator->second->guestFreedByThreadToken &&
       (iterator->second->retirementProvenance ==
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithNativeOwnership ||
        iterator->second->retirementProvenance ==
            LC32HostMappingRetirementProvenance::
                GuestTeardownWithoutNativePeer)) {
        /* An ordinary final release. Its Finish step removes this entry, but
         * runs only after the allocation has been freed. */
        iterator->second->guestFreedByThreadToken =
            LC32CurrentHostMappingThreadToken();
        return true;
    }
    if(iterator == registry.entries.end() ||
       iterator->second->state != LC32HostWeakMappingState::Retiring ||
       (iterator->second->retirementProvenance !=
            LC32HostMappingRetirementProvenance::NativePeerDeallocating &&
        iterator->second->retirementProvenance !=
            LC32HostMappingRetirementProvenance::GuestMirrorWithTransferredReference)) {
        return true;
    }
    /* Both pin-driven teardown paths can free the guest allocation before
     * their native cleanup returns. Detach its key now: another guest thread
     * may reuse that address immediately, before generation-based finalization.
     * Keep the native-address tombstone until the old teardown finishes. */
    try {
        registry.retiringEntries.emplace(
            iterator->second->generation, iterator->second);
    } catch(const std::bad_alloc &) {
        /* The guest must not free its allocation while its old registry key
         * remains visible. Report failure before root -dealloc disposes it. */
        return false;
    }
    LC32UnindexHostMappingLocked(registry, iterator->second);
    registry.entries.erase(iterator);
    return true;
}

static void LC32ForgetDirectlyDeallocatedGuest(u32 guestObject);

extern "C" u32 LC32UpdateHostMapping(
        u32 guestObject, LC32HostMappingOperation operation,
        u64 hostObject) {
    static_assert(sizeof(LC32HostMappingOperation) == sizeof(u32));
    switch(operation) {
        case LC32HostMappingPublishProvisional:
            return LC32PublishHostMapping(
                (id)(uintptr_t)hostObject, guestObject,
                LC32HostMappingLifetime::Provisional) != 0;
        case LC32HostMappingPublishPermanent:
            return LC32PublishHostMapping(
                (id)(uintptr_t)hostObject, guestObject,
                LC32HostMappingLifetime::Permanent) != 0;
        case LC32HostMappingClearIfEqual:
            return LC32ClearHostMappingIfEqual(
                guestObject, hostObject);
        case LC32HostMappingBeginGuestTeardown:
            return LC32BeginGuestMappingTeardown(
                guestObject, hostObject);
        case LC32HostMappingFinishGuestTeardown:
            return LC32FinishGuestMappingTeardown(
                guestObject, static_cast<u32>(hostObject), false);
        case LC32HostMappingFinishGuestTeardownAndReleaseHost:
            return LC32FinishGuestMappingTeardown(
                guestObject, static_cast<u32>(hostObject), true);
        case LC32HostMappingGuestRootDealloc:
            LC32ForgetDirectlyDeallocatedGuest(guestObject);
            return LC32DetachRetiringGuestKey(guestObject);
        case LC32HostMappingReleaseNativeProxy:
            return LC32ReleaseNativeProxyOwnership(
                guestObject, hostObject, true);
        case LC32HostMappingReleaseNativeProxyLogicalOwnership:
            return LC32ReleaseNativeProxyOwnership(
                guestObject, hostObject, false);
    }
    return 0;
}

static void LC32MarkHostWeakMappingRetiring(
        u32 guestObject, u64 generation,
        LC32HostMappingRetirementProvenance provenance) {
    if(!guestObject || !generation) return;
    assert(provenance != LC32HostMappingRetirementProvenance::None);
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator != registry.entries.end() &&
       iterator->second->generation == generation) {
        iterator->second->state = LC32HostWeakMappingState::Retiring;
        iterator->second->retiringOwnerThreadToken =
            LC32CurrentHostMappingThreadToken();
        iterator->second->retirementProvenance = provenance;
    }
}

static void LC32RefreshHostWeakMappingRetiringOwner(
        u32 guestObject, u64 generation) {
    if(!guestObject || !generation) return;
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator != registry.entries.end() &&
       iterator->second->generation == generation &&
       iterator->second->state == LC32HostWeakMappingState::Retiring &&
       LC32RetirementAllowsCurrentThreadInvocation(
           iterator->second->retirementProvenance)) {
        iterator->second->retiringOwnerThreadToken =
            LC32CurrentHostMappingThreadToken();
    }
}

static void LC32RestoreHostWeakMappingLive(
        u32 guestObject, u64 generation) {
    if(!guestObject || !generation) return;
    LC32HostWeakRegistry &registry = LC32HostWeakMappings();
    std::lock_guard<std::mutex> lock(registry.mutex);
    auto iterator = registry.entries.find(guestObject);
    if(iterator != registry.entries.end() &&
       iterator->second->generation == generation &&
       iterator->second->state == LC32HostWeakMappingState::Retiring &&
       iterator->second->retirementProvenance ==
           LC32HostMappingRetirementProvenance::
               GuestMirrorWithTransferredReference) {
        iterator->second->state = LC32HostWeakMappingState::Live;
        iterator->second->retiringOwnerThreadToken = 0;
        iterator->second->retirementProvenance =
            LC32HostMappingRetirementProvenance::None;
    }
}

static void LC32FinalizeHostWeakMappingRetirement(
        u32 guestObject, u64 generation) {
    if(!guestObject || !generation) return;
    std::shared_ptr<LC32HostWeakMappingEntry> retired;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator != registry.entries.end() &&
           iterator->second->generation == generation) {
            LC32UnindexHostMappingLocked(registry, iterator->second);
            retired = std::move(iterator->second);
            registry.entries.erase(iterator);
        } else {
            auto detached = registry.retiringEntries.find(generation);
            if(detached == registry.retiringEntries.end() ||
                    detached->second->guestObject != guestObject) return;
            retired = std::move(detached->second);
            registry.retiringEntries.erase(detached);
        }
    }
    /* Destroying the native weak slot may acquire its SideTable stripe.  The
     * shared_ptr deliberately leaves the registry lock first and is then
     * destroyed on the host release queue. */
    LC32DeferHostWeakEntryRelease(std::move(retired));
}

static void LC32DeferHostWeakMappingRetirementFinalization(
        u32 guestObject, u64 generation) {
    if(!guestObject || !generation) return;
    /* Guest root -dealloc has already detached its ARM32 key before freeing
     * the allocation. Only the native-address tombstone and weak slot remain;
     * their destruction must stay outside the native deallocation stack. */
    dispatch_async(LC32HostWeakMappings().deferredReleaseQueue, ^{
        LC32FinalizeHostWeakMappingRetirement(guestObject, generation);
    });
}

static void LC32DeferOwnedHostRelease(void *ownedHostObject) {
    if(!ownedHostObject) return;
    dispatch_async(LC32HostWeakMappings().deferredReleaseQueue, ^{
        LC32ReleaseOwnedHostObject((__bridge id)ownedHostObject);
    });
}

struct LC32PendingHostWeakRetain {
    void *ownedHostObject;
    u32 guestObject;
    u64 weakRegistryGeneration;
};

static std::mutex& LC32PendingHostWeakRetainMutex() {
    static std::mutex *mutex = new std::mutex;
    return *mutex;
}

static std::unordered_map<u32, LC32PendingHostWeakRetain>&
LC32PendingHostWeakRetains() {
    static auto *retains =
        new std::unordered_map<u32, LC32PendingHostWeakRetain>;
    return *retains;
}

static u32 LC32CreatePendingHostWeakRetain(
        void *ownedHostObject, u32 guestObject, u64 generation) {
    if(!ownedHostObject || !guestObject || !generation) return 0;

    static u32 nextToken = LC32HostWeakRetainFirstToken;
    std::lock_guard<std::mutex> lock(LC32PendingHostWeakRetainMutex());
    auto &retains = LC32PendingHostWeakRetains();
    for(;;) {
        u32 token = nextToken++;
        if(nextToken < LC32HostWeakRetainFirstToken) {
            nextToken = LC32HostWeakRetainFirstToken;
        }
        if(token < LC32HostWeakRetainFirstToken || retains.count(token)) {
            continue;
        }
        try {
            retains.emplace(token, LC32PendingHostWeakRetain{
                ownedHostObject, guestObject, generation,
            });
        } catch(const std::bad_alloc &) {
            return 0;
        }
        return token;
    }
}

extern "C" u32 LC32FinishHostWeakRetain(
        u32 token, u32 guestObject, u32 commit) {
    if(token < LC32HostWeakRetainFirstToken || !guestObject || commit > 1) {
        return 0;
    }

    LC32PendingHostWeakRetain pending = {};
    {
        std::lock_guard<std::mutex> lock(
            LC32PendingHostWeakRetainMutex());
        auto &retains = LC32PendingHostWeakRetains();
        auto iterator = retains.find(token);
        if(iterator == retains.end() ||
           iterator->second.guestObject != guestObject) {
            return 0;
        }
        pending = iterator->second;
        retains.erase(iterator);
    }

    if(!commit) {
        /* Never release inline: SVC 1021 is called from the guest runtime's
         * retainWeakReference hook while its SideTable stripe is locked. */
        LC32DeferOwnedHostRelease(pending.ownedHostObject);
    }
    return 1;
}

extern "C" LC32HostWeakRetainResult
LC32TryRetainHostWeakReference(u32 guestObject) {
    std::shared_ptr<LC32HostWeakMappingEntry> entry;
    bool mappingWasLive = false;
    bool mappingWasPermanent = false;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end() ||
           LC32MappingIsOfFreedGuestLocked(*iterator->second,
               LC32CurrentHostMappingThreadToken())) {
            return LC32HostWeakRetainNoMapping;
        }
        entry = iterator->second;
        mappingWasLive =
            entry->state == LC32HostWeakMappingState::Live;
        mappingWasPermanent = mappingWasLive &&
            entry->lifetime == LC32HostMappingLifetime::Permanent;
    }
    /* A class or process-lifetime constant needs no paired native +1.  Let
     * guest libobjc perform its ordinary local weak try-retain; in particular,
     * a native tagged singleton may not support a weak slot at all. */
    if(mappingWasPermanent) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return LC32HostWeakRetainNoMapping;
    }
    if(!mappingWasLive) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return LC32HostWeakRetainMappedDead;
    }

    id retainedHostObject = LC32LoadWeakRetainedHostObject(
        &entry->weakHostObject,
        (id)(uintptr_t)entry->expectedHostAddress);
    if(!retainedHostObject) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return LC32HostWeakRetainMappedDead;
    }

    bool mappingIsCurrent = false;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        mappingIsCurrent = iterator != registry.entries.end() &&
            iterator->second.get() == entry.get() &&
            iterator->second->generation == entry->generation &&
            iterator->second->state == LC32HostWeakMappingState::Live;
    }

#if __has_feature(objc_arc)
    /* Move the load's +1 out of ARC.  On success it belongs to the matching
     * guest try-retain.  A superseded load must be released away from this
     * guest thread: inline deallocation could run the lifetime pin and reenter
     * the guest SideTable stripe which objc_loadWeakRetained still holds. */
    void *ownedHostObject = (__bridge_retained void *)retainedHostObject;
    retainedHostObject = nil;
#else
    void *ownedHostObject = retainedHostObject;
#endif
    if(mappingIsCurrent) {
        const u64 generation = entry->generation;
        LC32DeferHostWeakEntryRelease(std::move(entry));
        const u32 token = LC32CreatePendingHostWeakRetain(
            ownedHostObject, guestObject, generation);
        if(token) return token;
        LC32DeferOwnedHostRelease(ownedHostObject);
        return LC32HostWeakRetainMappedDead;
    }

    LC32DeferOwnedHostRelease(ownedHostObject);
    LC32DeferHostWeakEntryRelease(std::move(entry));
    return LC32HostWeakRetainMappedDead;
}

static int LC32UniqueSelectorArgumentIndexNamed(SEL selector,
                                                 const char *expectedName) {
    const char *component = sel_getName(selector);
    const size_t expectedLength = strlen(expectedName);
    int matchingIndex = -1;
    unsigned int argumentIndex = 0;
    while(component) {
        const char *colon = strchr(component, ':');
        if(!colon) break;
        if((size_t)(colon - component) == expectedLength &&
           memcmp(component, expectedName, expectedLength) == 0) {
            if(matchingIndex >= 0) return -1;
            matchingIndex = (int)argumentIndex;
        }
        component = colon + 1;
        argumentIndex++;
    }
    return matchingIndex;
}


#pragma mark Guest -> Host functions

u32 LC32HostToGuestCopyClassName(u32 guest_output, size_t length, u64 host_object) {
    const char *input = class_getName([(id)host_object class]);
    length = MIN(strlen(input), length);
    // write null terminator aswell
    Dynarmic_mem_1write(guest_output, length+1, (char *)input);
    return length;
}

u32 LC32CopyHostCString(u64 host_cstring, u32 guest_output,
                        size_t capacity) {
    if(!host_cstring) return 0;
    /*
     * This SVC receives a native pointer from guest state.  Do not dereference
     * it with strlen: a stale or malformed value would turn a guest failure
     * into a host EXC_BAD_ACCESS, and a missing terminator would scan without a
     * bound.  Reading our own task through Mach gives invalid addresses a
     * recoverable error and keeps Objective-C type encodings reasonably
     * bounded.
     */
    constexpr size_t maximumByteCount = 4096;
    std::array<char, maximumByteCount> bytes = {};
    size_t byteCount = 0;
    while(byteCount < bytes.size()) {
        if(host_cstring > UINT64_MAX - byteCount) return 0;
        const vm_address_t address = (vm_address_t)(host_cstring + byteCount);
        const size_t pageOffset = address & (vm_page_size - 1);
        const size_t pageRemaining = vm_page_size - pageOffset;
        const size_t requested = MIN(
            pageRemaining, bytes.size() - byteCount);
        vm_size_t copied = 0;
        const kern_return_t result = vm_read_overwrite(
            mach_task_self(), address, requested,
            reinterpret_cast<vm_address_t>(bytes.data() + byteCount),
            &copied);
        if(result != KERN_SUCCESS || copied == 0 || copied > requested) {
            return 0;
        }
        const void *terminator = memchr(
            bytes.data() + byteCount, '\0', (size_t)copied);
        if(terminator) {
            byteCount = static_cast<const char *>(terminator) -
                bytes.data() + 1;
            break;
        }
        byteCount += (size_t)copied;
        if(copied != requested) return 0;
    }
    if(byteCount == bytes.size() && bytes.back() != '\0') return 0;
    if(guest_output && capacity) {
        const size_t copyCount = MIN(byteCount, capacity);
        if(Dynarmic_mem_1write(
                guest_output, copyCount, bytes.data()) != 0) {
            return 0;
        }
        if(copyCount < byteCount) {
            const char terminator = '\0';
            if(Dynarmic_mem_1write(guest_output + copyCount - 1, 1,
                                   (char *)&terminator) != 0) {
                return 0;
            }
        }
    }
    return (u32)byteCount;
}

u32 LC32CopyHostStringUTF8(u64 host_object, u32 guest_output,
                           size_t capacity) {
    const char *bytes = [(NSString *)(id)host_object UTF8String];
    if(!bytes) return 0;

    const size_t byteCount = strlen(bytes) + 1;
    if(byteCount > UINT32_MAX) return 0;
    if(guest_output && capacity) {
        const size_t copyCount = MIN(byteCount, capacity);
        if(Dynarmic_mem_1write(guest_output, copyCount, (char *)bytes) != 0) {
            return 0;
        }
        if(copyCount < byteCount) {
            const char terminator = '\0';
            if(Dynarmic_mem_1write(guest_output + copyCount - 1, 1,
                                   (char *)&terminator) != 0) {
                return 0;
            }
        }
    }
    return (u32)byteCount;
}

static size_t LC32HostStringTerminatorSize(NSStringEncoding encoding) {
    switch(encoding) {
        case NSUTF16StringEncoding:
        case NSUTF16BigEndianStringEncoding:
        case NSUTF16LittleEndianStringEncoding:
            return sizeof(uint16_t);
        case NSUTF32StringEncoding:
        case NSUTF32BigEndianStringEncoding:
        case NSUTF32LittleEndianStringEncoding:
            return sizeof(uint32_t);
        default:
            return sizeof(char);
    }
}

u32 LC32CopyHostStringBytes(u64 host_object, u32 encoding,
                            u32 guest_output, u32 capacity) {
    NSString *string = (NSString *)(id)host_object;
    const NSStringEncoding nativeEncoding = (NSStringEncoding)encoding;
    const NSUInteger payloadCount =
        [string lengthOfBytesUsingEncoding:nativeEncoding];
    const size_t terminatorSize =
        LC32HostStringTerminatorSize(nativeEncoding);
    /* Some legacy clients pass UTF-16 C strings to a four-byte wchar_t
     * scanner. Keep the requested UTF-16 payload, but pad through the next
     * aligned wide NUL so single-character input and deletion do not scan
     * stale guest-buffer bytes. This tolerates that historical misuse; it
     * does not reinterpret multi-character UTF-16 strings as UTF-32. */
    const size_t widePadding = terminatorSize == sizeof(uint16_t)
        ? sizeof(uint32_t) +
            (sizeof(uint32_t) - payloadCount % sizeof(uint32_t)) % sizeof(uint32_t)
        : terminatorSize;
    if(payloadCount > UINT32_MAX - widePadding) return 0;

    const u32 byteCount = (u32)(payloadCount + widePadding);
    char *bytes = (char *)malloc(byteCount);
    if(!bytes) return 0;
    if(![string getCString:bytes maxLength:byteCount
                  encoding:nativeEncoding]) {
        free(bytes);
        return 0;
    }
    /* Foundation terminates -getCString: with one zero byte even for its
     * fixed-width UTF-16/UTF-32 encodings.  C callers consume a complete
     * encoded NUL code unit, so make the remaining bytes deterministic. */
    memset(bytes + payloadCount, 0, widePadding);

    if(guest_output && capacity >= byteCount &&
            Dynarmic_mem_1write(guest_output, byteCount, bytes) != 0) {
        free(bytes);
        return 0;
    }
    free(bytes);
    return byteCount;
}

u64 LC32HostStringRangeOfString(
        const LC32FoundationStringRangeRequest *request) {
    const u64 hostString = (u64)request->hostStringLow |
        ((u64)request->hostStringHigh << 32);
    const u64 hostNeedle = (u64)request->hostNeedleLow |
        ((u64)request->hostNeedleHigh << 32);
    const u64 hostLocale = (u64)request->hostLocaleLow |
        ((u64)request->hostLocaleHigh << 32);
    NSString *source = (NSString *)(id)hostString;
    NSString *needle = (NSString *)(id)hostNeedle;
    NSRange range;
    switch(request->variant) {
        case LC32FoundationStringRangePlain:
            range = [source rangeOfString:needle];
            break;
        case LC32FoundationStringRangeWithOptions:
            range = [source rangeOfString:needle
                                  options:(NSStringCompareOptions)
                                              request->options];
            break;
        case LC32FoundationStringRangeWithRange:
            range = [source rangeOfString:needle
                                  options:(NSStringCompareOptions)
                                              request->options
                                    range:NSMakeRange(request->rangeLocation,
                                                      request->rangeLength)];
            break;
        case LC32FoundationStringRangeWithLocale:
            range = [source rangeOfString:needle
                                  options:(NSStringCompareOptions)
                                              request->options
                                    range:NSMakeRange(request->rangeLocation,
                                                      request->rangeLength)
                                   locale:(NSLocale *)(id)hostLocale];
            break;
        default:
            return (u64)INT32_MAX;
    }

    /* NSNotFound is NSIntegerMax in each process, so it must be translated
     * rather than merely truncating the ARM64 value to its low word. */
    const u32 location = range.location == NSNotFound
        ? (u32)INT32_MAX : (u32)range.location;
    const u32 length = (u32)range.length;
    return (u64)location | ((u64)length << 32);
}

static bool LC32HostObjectIsDispatchData(id object) {
    for(Class cls = object_getClass(object); cls;
            cls = class_getSuperclass(cls)) {
        const char *name = class_getName(cls);
        if(name && (!strcmp(name, "OS_dispatch_data") ||
                    !strcmp(name, "OS_dispatch_data_empty"))) {
            return true;
        }
    }
    return false;
}

u32 LC32CopyHostDataBytes(u64 host_object, u32 guest_output, u32 length,
                          u32 offset) {
    id object = (id)host_object;
    const void *bytes = nullptr;
    size_t dataLength = 0;
    dispatch_data_t mappedData = nullptr;

    if(LC32HostObjectIsDispatchData(object)) {
        dispatch_data_t data = (dispatch_data_t)object;
        dataLength = dispatch_data_get_size(data);
        if(offset > dataLength || length > dataLength - offset) {
            return UINT32_MAX;
        }
        if(!length) return 0;

        size_t mappedLength = 0;
        mappedData = dispatch_data_create_map(data, &bytes, &mappedLength);
        if(!mappedData || mappedLength < dataLength) {
            return UINT32_MAX;
        }
    } else {
        NSData *data = (NSData *)object;
        dataLength = data.length;
        if(offset > dataLength || length > dataLength - offset) {
            return UINT32_MAX;
        }
        if(!length) return 0;
        bytes = data.bytes;
    }

    if(!bytes || !guest_output || Dynarmic_mem_1write(
            guest_output, length,
            (char *)bytes + offset) != 0) {
        return UINT32_MAX;
    }
    return length;
}

static id LC32CoreDataMergePolicyForSymbol(const char *symbolName) {
    struct MergePolicySymbol {
        const char *symbol;
        const char *getter;
    };
    static constexpr MergePolicySymbol symbols[] = {
        { "NSErrorMergePolicy", "errorMergePolicy" },
        { "NSMergeByPropertyStoreTrumpMergePolicy",
          "mergeByPropertyStoreTrumpMergePolicy" },
        { "NSMergeByPropertyObjectTrumpMergePolicy",
          "mergeByPropertyObjectTrumpMergePolicy" },
        { "NSOverwriteMergePolicy", "overwriteMergePolicy" },
        { "NSRollbackMergePolicy", "rollbackMergePolicy" },
    };

    const char *getter = nullptr;
    for(const MergePolicySymbol &candidate : symbols) {
        if(!strcmp(symbolName, candidate.symbol)) {
            getter = candidate.getter;
            break;
        }
    }
    if(!getter) return nil;

    /*
     * On current Core Data, dlopen exposes the legacy data symbols but leaves
     * them nil until +[NSMergePolicy initialize]. Some releases may omit the
     * exports entirely. The replacement class properties preserve the same
     * immortal singleton identities in either case, without asking the host
     * object to enter guest code while guest dyld is running constructors.
     */
    Class mergePolicyClass = objc_getClass("NSMergePolicy");
    SEL selector = sel_registerName(getter);
    if(!mergePolicyClass ||
       !class_respondsToSelector(object_getClass(mergePolicyClass), selector)) {
        return nil;
    }
    using Getter = id (*)(id, SEL);
    return reinterpret_cast<Getter>(objc_msgSend)(mergePolicyClass, selector);
}

static std::atomic<void *> gLastLoadedNativeFrameworkHandle{nullptr};

u64 LC32Dlsym(u32 guest_name, bool isFunction) {
    DynarmicHostString host_name(guest_name);

    u64 r = 0;
    if(!isFunction) {
        if(void *lastHandle = gLastLoadedNativeFrameworkHandle.load(
                std::memory_order_acquire)) {
            r = (u64)dlsym(lastHandle, host_name.hostPtr);
        }
    }
    if(!r) {
        r = (u64)dlsym(RTLD_DEFAULT, host_name.hostPtr);
    }
    if(r && !isFunction) r = *(u64*)r;
    if(!r && !isFunction) {
        r = (u64)LC32CoreDataMergePolicyForSymbol(host_name.hostPtr);
    }
    if(!r) {
        printf("LC32: dlsym %s = 0x%llx\n", host_name.hostPtr, r);
    } else {
        LC32_DEBUG_PRINTF("LC32: dlsym %s = 0x%llx\n", host_name.hostPtr, r);
    }
    return r;
}

// ../CloudKit/CloudKit.mm
extern "C" void LC32CloudKitInstallGuestHooks(void);

extern "C" u32 LC32LoadNativeFramework(u32 guestFrameworkName) {
    DynarmicHostString frameworkName(guestFrameworkName);
    if(!frameworkName.hostPtr || !frameworkName.hostPtr[0]) {
        fprintf(stderr, "LC32: refusing an empty native framework name\n");
        return 0;
    }

    const char *cursor = frameworkName.hostPtr;
    size_t length = 0;
    for(; *cursor; cursor++, length++) {
        const unsigned char character = (unsigned char)*cursor;
        const bool valid =
            (character >= 'a' && character <= 'z') ||
            (character >= 'A' && character <= 'Z') ||
            (character >= '0' && character <= '9') ||
            character == '_' || character == '-';
        if(!valid || length >= 127) {
            fprintf(stderr,
                "LC32: refusing invalid native framework name: %s\n",
                frameworkName.hostPtr);
            return 0;
        }
    }

    static std::mutex cacheMutex;
    static std::unordered_map<std::string, void *> cache;
    const std::string name(frameworkName.hostPtr, length);
    {
        const std::lock_guard<std::mutex> lock(cacheMutex);
        const auto cached = cache.find(name);
        if(cached != cache.end()) {
            if(cached->second) {
                gLastLoadedNativeFrameworkHandle.store(
                    cached->second, std::memory_order_release);
            }
            return cached->second != nullptr;
        }
    }

    /*
     * LiveExec32's Catalyst build is produced by rewriting the iOS build
     * version, so TARGET_OS_MACCATALYST cannot distinguish it here.  Check
     * once at runtime whether /System/iOSSupport exists (Catalyst) so real iOS
     * devices skip the guaranteed-to-fail iOSSupport dlopen probe.
     */
    static const bool hasIOSSupport = (access("/System/iOSSupport", F_OK) == 0);
    void *handle = nullptr;
    std::string catalystError;
    if(hasIOSSupport) {
        const std::string catalystPath =
            "/System/iOSSupport/System/Library/Frameworks/" + name +
            ".framework/" + name;
        handle = dlopen(catalystPath.c_str(), RTLD_LAZY | RTLD_GLOBAL);
        if(!handle) {
            const char *error = dlerror();
            if(error) catalystError = error;
        }
    }
    if(!handle) {
        const std::string systemPath = "/System/Library/Frameworks/" + name +
            ".framework/" + name;
        handle = dlopen(systemPath.c_str(), RTLD_LAZY | RTLD_GLOBAL);
    }
    // Before the cache entry below lets another thread use the framework.
    if(handle && name == "CloudKit") LC32CloudKitInstallGuestHooks();

    {
        /*
         * Do not hold cacheMutex while dlopen runs framework initializers:
         * one of them may synchronously enter another guest framework shim.
         * Concurrent loads are harmless because native image handles remain
         * open for the process lifetime.
         */
        const std::lock_guard<std::mutex> lock(cacheMutex);
        const auto inserted = cache.emplace(name, handle);
        if(!inserted.second) {
            /* If two first-time loads raced, retain a successful result. */
            if(!inserted.first->second && handle) {
                inserted.first->second = handle;
            }
            handle = inserted.first->second;
        }
    }
    if(!handle) {
        const char *systemError = dlerror();
        fprintf(stderr,
            "LC32: failed to load native framework %s: %s%s%s\n",
            name.c_str(),
            catalystError.empty() ? "unknown iOSSupport error" :
                catalystError.c_str(),
            systemError ? "; system fallback: " : "",
            systemError ? systemError : "");
        return 0;
    }

    gLastLoadedNativeFrameworkHandle.store(handle, std::memory_order_release);
    return 1;
}

/*
 * Metal's public creation function returns a native Objective-C object at
 * +1.  An ARM32 caller cannot consume that 64-bit pointer directly, so keep
 * the ABI-specific ownership conversion beside the generic bridge.  The
 * guest half loads Metal before resolving this thunk; do not cache a failed
 * dlsym lookup in case an older host loads the framework lazily.
 */
extern "C" u32 LC32MetalGuestProxyClass(id object);

/*
 * No 32-bit iOS device has a Metal GPU, so ARM32 code that can also draw with
 * OpenGL ES always got a nil device and its Metal path never ran (Unity 5
 * tries Metal first). Only a game that cannot do without Metal, i.e. one that
 * lists it in UIRequiredDeviceCapabilities, gets the bridged device.
 * LC32_METAL=1 or 0 overrides this.
 */
static bool LC32GuestMayUseMetal(void) {
    static const bool allowed = [] {
        const char *forced = getenv("LC32_METAL");
        if(forced && *forced) return *forced != '0';
        @autoreleasepool {
            id required = [NSBundle.mainBundle
                objectForInfoDictionaryKey:@"UIRequiredDeviceCapabilities"];
            if([required isKindOfClass:NSArray.class])
                return (bool)[required containsObject:@"metal"];
            if([required isKindOfClass:NSDictionary.class]) {
                id value = [required objectForKey:@"metal"];
                return [value respondsToSelector:@selector(boolValue)] &&
                    [value boolValue];
            }
            return false;
        }
    }();
    static std::once_flag logged;
    std::call_once(logged, [] {
        if(!allowed) printf("LC32: no Metal device for this game, as on "
            "32-bit devices (LC32_METAL=1 provides one)\n");
    });
    return allowed;
}

extern "C" u32 LC32_Metal_MTLCreateSystemDefaultDevice(void) {
    if(!LC32GuestMayUseMetal()) return 0;
    using CreateDefaultDevice = id (*)(void);
    CreateDefaultDevice createDefaultDevice =
        reinterpret_cast<CreateDefaultDevice>(
            dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice"));
    if(!createDefaultDevice) return 0;

    id device = createDefaultDevice();
    return device ? LC32GuestObjectForOwnedHostObject((CFTypeRef)device) : 0;
}

inline id LC32GetHostConstString(u32 guest_self) {
    // Construct a __NSCFConstantString { isa, flags, buffer, length }
    u64 *constStr = (u64 *)malloc(sizeof(u64[4]));
    constStr[0] = (u64)__CFConstantStringClassReference;
    constStr[1] = (u64)Dynarmic_current_user_callbacks()->MemoryRead32(guest_self + sizeof(u32[1]));
    u64 length = (u64)Dynarmic_current_user_callbacks()->MemoryRead32(guest_self + sizeof(u32[3]));
    /* CFString's 0x10 flag denotes UTF-16 storage. Its length still counts
     * code units, whereas the guest memory wrapper takes bytes. Copying only
     * `length` bytes truncates multi-page Unicode literals and lets native
     * Foundation read beyond the detached allocation. */
    constexpr u32 CFStringUnicodeFlag = 0x10;
    const u64 byteLength = length *
        ((constStr[1] & CFStringUnicodeFlag) ? sizeof(UniChar) : 1);
    if(byteLength > UINT32_MAX) abort();
    DynarmicHostString host_str(Dynarmic_current_user_callbacks()->MemoryRead32(guest_self + sizeof(u32[2])), (u32)byteLength);
    /*
     * A cross-page copy is detached for this immortal native constant.  The
     * bit-63 ownership marker is meaningful only while returning the pointer
     * to guest code for a later SVC 1004; it is never part of a host address.
     */
    constStr[2] = (u64)host_str.hostPtrForGuest() &
        ~DynarmicHostString_NEED_FREE;
    constStr[3] = length;
    return (id)constStr;
}

static id LC32AllocateGuestClassMirror(Class cls) {
    /*
     * A synthesized guest class may override +allocWithZone: with a guest
     * trampoline.  Dispatching +alloc normally would enter that trampoline,
     * which asks for this same host mirror and recurses.  Raw
     * class_createInstance avoids the recursion, but it also bypasses native
     * framework allocators.  UIKit relies on its allocator to prepare UIView
     * subclasses before -initWithFrame: starts messaging them.
     *
     * Invoke the first native superclass's allocator implementation directly,
     * while keeping the synthesized class as the receiver.  That preserves
     * native allocation setup and the mirror's dynamic class without
     * dispatching through any guest class method.
     */
    Class nativeSuperclass = class_getSuperclass(cls);
    while(nativeSuperclass && [(id)nativeSuperclass isGuestClass]) {
        nativeSuperclass = class_getSuperclass(nativeSuperclass);
    }
    if(!nativeSuperclass) {
        fprintf(stderr,
            "LC32: guest class %s has no native superclass allocator\n",
            class_getName(cls));
        return nil;
    }

    const SEL selector = @selector(allocWithZone:);
    Method method = class_getClassMethod(nativeSuperclass, selector);
    if(!method) {
        fprintf(stderr,
            "LC32: native superclass %s has no +allocWithZone: for %s\n",
            class_getName(nativeSuperclass), class_getName(cls));
        return nil;
    }

    using Allocator = id (*)(id, SEL, NSZone *);
    Allocator allocator = reinterpret_cast<Allocator>(
        method_getImplementation(method));
    id object = allocator((id)cls, selector, nullptr);
    if(!object) {
        fprintf(stderr,
            "LC32: native allocator returned nil for guest class %s\n",
            class_getName(cls));
        return nil;
    }

    Class actualClass = object_getClass(object);
    if(actualClass != cls) {
        fprintf(stderr,
            "LC32: native allocator for %s returned unexpected class %s\n",
            class_getName(cls),
            actualClass ? class_getName(actualClass) : "<nil>");
        LC32ReleaseOwnedHostObject(object);
        return nil;
    }
    return object;
}

static Class LC32HostClassForGuestNamedClass(Class nativeClass,
                                             const char *name,
                                             u32 guestClass);
static bool LC32ClassInheritsFromManagedObject(Class cls);

/*
 * +[NSManagedObject allocWithZone:] answers every subclass with one immortal
 * placeholder per class; -initWithEntity:insertIntoManagedObjectContext: then
 * returns a new instance of Core Data's generated subclass (GAIProperty ->
 * GAIProperty_GAIProperty_) and leaves the placeholder alone. Pinning the
 * placeholder to the guest allocation would leak that guest object forever,
 * refuse the initializer's real result, and collide with the next +alloc
 * (Google Analytics 2.x in Battleship Craft). Treat it like a native
 * class-cluster placeholder: the initializer result is pinned when it is
 * bound, as LC32_bindGuestSelfIfAbsent: does for every init shim.
 */
static bool LC32GuestClassMirrorIsSharedPlaceholder(Class cls) {
    return LC32ClassInheritsFromManagedObject(cls);
}

u64 LC32GetHostObject(u32 guest_self, u32 guest_className, bool returnClass) {
    DynarmicHostString host_className(guest_className);
    Class cls = LC32HostClassForGuestNamedClass(
        objc_getClass(host_className.hostPtr), host_className.hostPtr, 0);
    if(returnClass) {
        [(id)cls setGuest_self:guest_self];
        return (u64)cls;
    }

    const bool isGuestClass = [(id)cls isGuestClass];
    const bool isConstantStringClass =
        object_getClass(cls) ==
            object_getClass((Class)__CFConstantStringClassReference);
    id obj;
    if(isConstantStringClass) {
        obj = LC32GetHostConstString(guest_self);
    } else if(isGuestClass) {
        obj = LC32AllocateGuestClassMirror(cls);
    } else {
        obj = [cls alloc];
    }
    [obj setGuest_self:guest_self];
    LC32OperationTraceLiveObject(
        "guest-created-host-peer", obj, guest_self);
    if(isGuestClass && !LC32GuestClassMirrorIsSharedPlaceholder(cls)) {
        // Dynamic guest classes have unique native allocations but no native
        // initializer shim where the final mirror can be pinned.
        LC32PinGuestObjectToHost(obj, guest_self, true);
    }
    return (u64)obj;
}

namespace {
void LC32RegisterGuestSelectorMapping(
    SEL hostSelector, u32 guestSelector);
u32 LC32LookupGuestSelectorMapping(SEL hostSelector);
}

u64 LC32GetHostSelector(u32 guest_selector) {
    DynarmicHostString host_selector(guest_selector);
    SEL selector = sel_registerName(host_selector.hostPtr);
    LC32RegisterGuestSelectorMapping(selector, guest_selector);
    return (u64)selector;
}

static bool LC32NativeNSRangeType(const char *type) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type ||
       (strncmp(type, "{_NSRange=", sizeof("{_NSRange=") - 1) &&
        strncmp(type, "{NSRange=", sizeof("{NSRange=") - 1))) {
        return false;
    }
    const char *fields = strchr(type, '=');
    return fields && fields[1] == 'Q' && fields[2] == 'Q' &&
        fields[3] == '}' && fields[4] == '\0';
}

static bool LC32NativeNSDecimalType(const char *type) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    return type &&
        strcmp(type, "{?=b8b4b1b1b18[8S]}") == 0;
}


static bool LC32SelectorUsesHostStackVarargs(SEL selector) {
    if(!selector) return false;
    const char *name = sel_getName(selector);
    if(!name) return false;

    /*
     * Darwin's ARM64 ABI puts unnamed variadic arguments on the stack even
     * when integer argument registers remain unused.  Objective-C method
     * encodings do not record the trailing ellipsis, so keep the small set of
     * framework entry points which still cross this bridge explicitly.  The
     * Foundation collection/string variants are implemented in guest code
     * and therefore do not normally reach here, but recognizing the
     * collection selectors makes the fallback path safe as well.
     */
    return !strcmp(name,
               "initWithTitle:message:delegate:cancelButtonTitle:"
               "otherButtonTitles:") ||
        !strcmp(name,
               "initWithTitle:delegate:cancelButtonTitle:"
               "destructiveButtonTitle:otherButtonTitles:") ||
        !strcmp(name, "arrayWithObjects:") ||
        !strcmp(name, "initWithObjects:") ||
        !strcmp(name, "setWithObjects:") ||
        !strcmp(name, "orderedSetWithObjects:") ||
        !strcmp(name, "dictionaryWithObjectsAndKeys:") ||
        !strcmp(name, "initWithObjectsAndKeys:") ||
        !strcmp(name, "appearanceWhenContainedIn:") ||
        !strcmp(name, "appearanceForTraitCollection:whenContainedIn:");
}

static bool LC32SelectorIsInInitializerFamily(SEL selector) {
    const char *name = selector ? sel_getName(selector) : nullptr;
    if(!name) return false;
    while(*name == '_') name++;

    static constexpr char family[] = "init";
    if(strncmp(name, family, sizeof(family) - 1) != 0) return false;
    const unsigned char next =
        static_cast<unsigned char>(name[sizeof(family) - 1]);
    return next == '\0' || next < 'a' || next > 'z';
}

// guest to host call of objc_msgSend*
/*
 * Generated guest shims derive the native selector from _cmd. After a guest
 * swizzle (e.g. Crittercism exchanging -[NSURLConnection start] with
 * _cr_instrumented_..._start), the original shim runs with the alias as _cmd
 * and the native object receives a selector it does not implement. The shim's
 * own local symbol, "-[Class selector]", still names the real method. Only
 * consulted after the native receiver rejected the selector; results are
 * cached per guest call site.
 */
static SEL LC32RecoverSwizzledShimSelector(id receiver, SEL selector) {
    if(!threadHandle.jit || !receiver || !selector) return nullptr;
    const u32 returnAddress = threadHandle.jit->Regs()[14] & ~1u;
    static std::mutex cacheMutex;
    static std::unordered_map<u64, SEL> cache;
    const u64 key = (u64)returnAddress << 32 ^ (u64)(uintptr_t)selector;
    {
        std::lock_guard<std::mutex> lock(cacheMutex);
        auto found = cache.find(key);
        if(found != cache.end()) {
            return found->second &&
                    [receiver respondsToSelector:found->second]
                ? found->second : nullptr;
        }
    }
    SEL recovered = nullptr;
    symbolicated_call call;
    call.address = returnAddress;
    symbolicate_call_stack(&call, 1, SnapshotGuestImages());
    const std::string &name = call.symbolName;
    if(call.imageName.find("/System/Library/Frameworks/") != std::string::npos &&
            name.size() > 4 && (name[0] == '-' || name[0] == '+') &&
            name[1] == '[' && name.back() == ']') {
        const size_t space = name.find(' ');
        if(space != std::string::npos && space + 1 < name.size() - 1) {
            const std::string original =
                name.substr(space + 1, name.size() - space - 2);
            SEL candidate = sel_registerName(original.c_str());
            if(candidate != selector) recovered = candidate;
        }
    }
    {
        std::lock_guard<std::mutex> lock(cacheMutex);
        cache[key] = recovered;
    }
    if(recovered && [receiver respondsToSelector:recovered]) {
        fprintf(stderr, "LC32: swizzled guest shim %s sent %s; using %s\n",
            name.c_str(), sel_getName(selector), sel_getName(recovered));
        return recovered;
    }
    return nullptr;
}

namespace {

enum class LC32HostReturnKind : u8 {
    Integer,
    Float,
    Double,
};

struct LC32HostSelectorArgPlan {
    char unqualChar = '\0';
    char secondChar = '\0';
    char pointeeChar = '\0';
    bool untaggedDesyncsSlots = false;
    bool isNSRange = false;
    bool isNSDecimal = false;
    bool validObjectArrayCountType = false;
    u16 aggregateNativeSize = 0;
    u16 aggregateNativeAlign = 0;
};

static Class LC32ManagedObjectClass() {
    static std::atomic<Class> cached{Nil};
    Class cls = cached.load(std::memory_order_acquire);
    if(!cls) {
        cls = objc_lookUpClass("NSManagedObject");
        if(cls) cached.store(cls, std::memory_order_release);
    }
    return cls;
}

static bool LC32ClassIsSubclassOfWalk(Class cls, Class base) {
    if(!cls || !base) return false;
    for(Class c = cls; c; c = class_getSuperclass(c)) {
        if(c == base) return true;
    }
    return false;
}

static bool LC32IsHostManagedObject(id object) {
    if(!object || object_isClass(object) ||
       LC32HostObjectIsTaggedPointer(object)) {
        return false;
    }
    return LC32ClassIsSubclassOfWalk(
        object_getClass(object), LC32ManagedObjectClass());
}

static bool LC32ManagedObjectNativeIsFault(id object) {
    Class moClass = LC32ManagedObjectClass();
    if(!moClass || !object) return true;
    using BoolGetter = BOOL (*)(id, SEL);
    const SEL sel = @selector(isFault);
    BoolGetter imp = reinterpret_cast<BoolGetter>(
        class_getMethodImplementation(moClass, sel));
    return !imp || imp(object, sel);
}

static NSDictionary *LC32ManagedObjectNativeAttributesByName(id object) {
    Class moClass = LC32ManagedObjectClass();
    if(!moClass || !object) return nil;
    using IdGetter = id (*)(id, SEL);
    const SEL entitySel = @selector(entity);
    const SEL attrsSel = @selector(attributesByName);
    IdGetter entityImp = reinterpret_cast<IdGetter>(
        class_getMethodImplementation(moClass, entitySel));
    if(!entityImp) return nil;
    id entity = entityImp(object, entitySel);
    if(!entity || ![entity respondsToSelector:attrsSel]) return nil;
    return reinterpret_cast<IdGetter>(objc_msgSend)(entity, attrsSel);
}

static NSDictionary *LC32ManagedObjectNativeRelationshipsByName(id object) {
    Class moClass = LC32ManagedObjectClass();
    if(!moClass || !object) return nil;
    using IdGetter = id (*)(id, SEL);
    const SEL entitySel = @selector(entity);
    const SEL relsSel = @selector(relationshipsByName);
    IdGetter entityImp = reinterpret_cast<IdGetter>(
        class_getMethodImplementation(moClass, entitySel));
    if(!entityImp) return nil;
    id entity = entityImp(object, entitySel);
    if(!entity || ![entity respondsToSelector:relsSel]) return nil;
    return reinterpret_cast<IdGetter>(objc_msgSend)(entity, relsSel);
}

static id LC32ManagedObjectNativePrimitiveValueForKey(id object, id key) {
    Class moClass = LC32ManagedObjectClass();
    if(!moClass || !object || !key) return nil;
    using PrimitiveGetter = id (*)(id, SEL, id);
    const SEL primSel = @selector(primitiveValueForKey:);
    PrimitiveGetter imp = reinterpret_cast<PrimitiveGetter>(
        class_getMethodImplementation(moClass, primSel));
    return imp ? imp(object, primSel, key) : nil;
}

enum class LC32BorrowedResultPolicy : u8 {
    Transient,
    CollectionMember,
    DictionaryKVCValue,
    ManagedObjectAttribute,
    ManagedObjectKVCValue,
    CollectionViewFactory,
    EnumeratorFactory,
    EnumeratorMember,
};

enum class LC32CollectionMutationKind : u8 {
    None,
    ClearAll,
    AddOnly,
    AddAndReconcile,
    ReconcileOnly,
};

struct LC32HostSelectorPlan {
    Class rawDispatchClass = nullptr;
    SEL originalSelector = nullptr;
    u64 hookGeneration = 0;
    Class dispatchClass = nullptr;
    SEL resolvedSelector = nullptr;
    LC32HostSelectorHook hook = {};
    Method method = nullptr;
    u32 methodArgumentCount = 0;
    bool invokeSuper = false;
    bool isMetaClass = false;
    bool hasMethodSignature = false;
    bool usesHostStackVarargs = false;
    bool isZeroArgFixedMethod = false;
    bool isInitializerFamily = false;
    LC32HostReturnKind returnKind = LC32HostReturnKind::Integer;
    bool returnsObject = false;
    bool returnsBlock = false;
    bool returnsNSRange = false;
    u16 indirectStructReturnSize = 0;
    char returnHomogeneousFloat = 0;
    u8 requiredRawSlots = 9;
    int8_t objectArrayCountArgIndex = -1;
    LC32BorrowedResultPolicy borrowedPolicy =
        LC32BorrowedResultPolicy::Transient;
    LC32CollectionMutationKind collectionMutation =
        LC32CollectionMutationKind::None;
    u8 collectionArgValueMask = 0;
    u8 collectionArgKeyMask = 0;
    bool anchorsReturnedCollection = false;
    bool propagatesCollectionPolicy = false;
    bool enumeratorIsForKeys = false;
    LC32HostSelectorArgPlan args[9] = {};
};

constexpr size_t kLC32HostSelectorPlanCacheSize = 512;

static inline size_t LC32HostSelectorPlanSlot(Class cls, SEL sel) {
    const uintptr_t a = reinterpret_cast<uintptr_t>(cls);
    const uintptr_t b = reinterpret_cast<uintptr_t>(sel);
    uintptr_t h = (a >> 4) ^ ((b >> 3) * 0x9e3779b97f4a7c15ull);
    h ^= h >> 16;
    return static_cast<size_t>(h) & (kLC32HostSelectorPlanCacheSize - 1);
}

static inline const char *LC32SkipTypeQualifiers(const char *type) {
    while(type && *type && strchr("rnNoORVA", *type)) {
        type++;
    }
    return type;
}

static void LC32BuildHostSelectorPlan(
        LC32HostSelectorPlan &plan,
        Class rawDispatchClass,
        SEL originalSelector,
        Class dispatchClass,
        bool invokeSuper,
        bool isMetaClass,
        const LC32HostSelectorHook &hook,
        SEL resolvedSelector,
        Method method,
        NSMethodSignature *forwardingSignature,
        u64 hookGeneration) {
    plan = {};
    plan.rawDispatchClass = rawDispatchClass;
    plan.originalSelector = originalSelector;
    plan.hookGeneration = hookGeneration;
    plan.dispatchClass = dispatchClass;
    plan.resolvedSelector = resolvedSelector;
    plan.hook = hook;
    plan.method = method;
    plan.invokeSuper = invokeSuper;
    plan.isMetaClass = isMetaClass;

    const NSUInteger methodArgumentCount = method
        ? method_getNumberOfArguments(method)
        : [forwardingSignature numberOfArguments];
    plan.methodArgumentCount = (u32)methodArgumentCount;
    plan.hasMethodSignature =
        (method || forwardingSignature) && methodArgumentCount >= 2;
    plan.usesHostStackVarargs =
        LC32SelectorUsesHostStackVarargs(resolvedSelector);
    plan.isZeroArgFixedMethod =
        plan.hasMethodSignature && !plan.usesHostStackVarargs &&
        methodArgumentCount == 2;
    plan.isInitializerFamily =
        LC32SelectorIsInInitializerFamily(resolvedSelector);

    auto copyArgumentType = [&](NSUInteger index) -> char * {
        if(method) return method_copyArgumentType(method, (unsigned int)index);
        if(!forwardingSignature || index >= methodArgumentCount) return nullptr;
        const char *type =
            [forwardingSignature getArgumentTypeAtIndex:index];
        return type ? strdup(type) : nullptr;
    };
    auto copyReturnType = [&]() -> char * {
        if(method) return method_copyReturnType(method);
        const char *type = [forwardingSignature methodReturnType];
        return type ? strdup(type) : nullptr;
    };

    if(!plan.hasMethodSignature) {
        plan.requiredRawSlots = 9;
        return;
    }

    const unsigned int argumentCount =
        (unsigned int)MIN(methodArgumentCount - 2, (NSUInteger)9);
    bool hasObjectPointerArg = false;
    size_t rawSlots = 0;
    bool exactRawSlots = (methodArgumentCount - 2) <= 9;

    for(unsigned int index = 0; index < argumentCount; index++) {
        char *argumentType = copyArgumentType(index + 2);
        if(!argumentType) {
            exactRawSlots = false;
            continue;
        }
        const char *unqualifiedType = LC32SkipTypeQualifiers(argumentType);
        LC32HostSelectorArgPlan &arg = plan.args[index];
        arg.unqualChar = unqualifiedType[0];
        arg.secondChar = unqualifiedType[0] ? unqualifiedType[1] : '\0';
        arg.validObjectArrayCountType =
            arg.unqualChar != '\0' &&
            strchr("CILQS", arg.unqualChar) != nullptr;
        if(arg.unqualChar == '^') {
            const char *pointee = LC32SkipTypeQualifiers(unqualifiedType + 1);
            arg.pointeeChar = pointee ? *pointee : '\0';
            if(arg.secondChar == '@') {
                hasObjectPointerArg = true;
            }
        }
        if(arg.unqualChar == '{') {
            arg.isNSRange = LC32NativeNSRangeType(unqualifiedType);
            arg.isNSDecimal = LC32NativeNSDecimalType(unqualifiedType);
            bool singleSlot = false;
            if(arg.isNSDecimal) {
                static_assert(sizeof(NSDecimal) == 20,
                    "unexpected native NSDecimal layout");
                static_assert(alignof(NSDecimal) == 4,
                    "unexpected native NSDecimal alignment");
                arg.aggregateNativeSize = sizeof(NSDecimal);
                arg.aggregateNativeAlign = alignof(NSDecimal);
                singleSlot = true;
            } else {
                LC32PODType pod = {};
                if(LC32PODStructType(unqualifiedType, true, &pod)) {
                    const char hfa = LC32PODHomogeneousFloat(&pod);
                    if(hfa) {
                        singleSlot = (pod.count == 1);
                    } else {
                        singleSlot = (pod.size <= 8 || pod.size > 16);
                    }
                    arg.aggregateNativeSize = pod.size <= UINT16_MAX
                        ? (u16)pod.size : 0;
                    arg.aggregateNativeAlign = pod.alignment <= UINT16_MAX
                        ? (u16)pod.alignment : 0;
                } else {
                    NSUInteger sz = 0, align = 0;
                    NSGetSizeAndAlignment(unqualifiedType, &sz, &align);
                    // Non-POD structs cannot be HFAs, so <= 8 B (1
                    // GPR) and > 16 B (indirect pointer) take 1 slot.
                    singleSlot = (sz > 0 && (sz <= 8 || sz > 16));
                    arg.aggregateNativeSize = sz <= UINT16_MAX ? (u16)sz : 0;
                    arg.aggregateNativeAlign = align <= UINT16_MAX
                        ? (u16)align : 0;
                }
            }
            arg.untaggedDesyncsSlots = !singleSlot;
            if(exactRawSlots) {
                if(arg.isNSRange) {
                    if(rawSlots == 5) rawSlots = 6;
                    rawSlots += 2;
                } else {
                    LC32PODType pod = {};
                    if(LC32PODStructType(unqualifiedType, true, &pod) &&
                       LC32PODHomogeneousFloat(&pod) == 'd' &&
                       (pod.size == sizeof(double) * 2 ||
                        pod.size == sizeof(double) * 4)) {
                        rawSlots += pod.size / sizeof(double);
                    } else {
                        exactRawSlots = false;
                    }
                }
            }
        } else if(arg.unqualChar == '(') {
            arg.untaggedDesyncsSlots = true;
            exactRawSlots = false;
        } else if(arg.unqualChar != '\0' &&
                  strchr("cCsSiIlLqQfdBv*@#:^", arg.unqualChar) != nullptr) {
            arg.untaggedDesyncsSlots = false;
            if(exactRawSlots) rawSlots += 1;
        } else {
            arg.untaggedDesyncsSlots = true;
            exactRawSlots = false;
        }
        free(argumentType);
    }
    plan.requiredRawSlots = exactRawSlots
        ? (u8)std::min<size_t>(rawSlots, 9u)
        : (u8)9;
    if(hasObjectPointerArg) {
        const int idx = LC32UniqueSelectorArgumentIndexNamed(
            resolvedSelector, "count");
        plan.objectArrayCountArgIndex =
            (idx >= 0 && idx < 9) ? (int8_t)idx : (int8_t)-1;
    }

    char *returnType = copyReturnType();
    if(returnType) {
        const char *unqualifiedType = LC32SkipTypeQualifiers(returnType);
        if(*unqualifiedType == 'f') {
            plan.returnKind = LC32HostReturnKind::Float;
        } else if(*unqualifiedType == 'd') {
            plan.returnKind = LC32HostReturnKind::Double;
        }
        plan.returnsBlock = unqualifiedType[0] == '@' &&
            unqualifiedType[1] == '?';
        plan.returnsObject = unqualifiedType[0] == '@' &&
            !plan.returnsBlock;
        plan.returnsNSRange = LC32NativeNSRangeType(unqualifiedType);
        LC32PODType pod = {};
        if(LC32PODStructType(unqualifiedType, true, &pod)) {
            plan.returnHomogeneousFloat = LC32PODHomogeneousFloat(&pod);
            if(pod.size > 16 && !plan.returnHomogeneousFloat)
                plan.indirectStructReturnSize = (u16)pod.size;
        }
        free(returnType);
    }

    // Classify Foundation collection / bundle / enumerator ownership semantics
    // once per (Class, SEL) plan so borrowed tagged-pointer members stay alive
    // for the lifetime of their owning container without pinning temporaries.
    // Walk class_getSuperclass directly so non-NSObject roots such as NSProxy
    // are classified safely without sending +isSubclassOfClass:.
    auto classIsSubclassOf = [](Class cls, Class target) -> bool {
        for(Class c = cls; c; c = class_getSuperclass(c)) {
            if(c == target) return true;
        }
        return false;
    };
    if(dispatchClass && resolvedSelector) {
        if(!isMetaClass) {
            const bool isDictionary =
                classIsSubclassOf(dispatchClass, [NSDictionary class]);
            const bool isMutableDictionary =
                isDictionary &&
                classIsSubclassOf(dispatchClass, [NSMutableDictionary class]);
            const bool isArray =
                !isDictionary &&
                classIsSubclassOf(dispatchClass, [NSArray class]);
            const bool isMutableArray =
                isArray &&
                classIsSubclassOf(dispatchClass, [NSMutableArray class]);
            const bool isSet =
                !isDictionary && !isArray &&
                classIsSubclassOf(dispatchClass, [NSSet class]);
            const bool isMutableSet =
                isSet &&
                classIsSubclassOf(dispatchClass, [NSMutableSet class]);
            const bool isOrderedSet =
                !isDictionary && !isArray && !isSet &&
                classIsSubclassOf(dispatchClass, [NSOrderedSet class]);
            const bool isMutableOrderedSet =
                isOrderedSet &&
                classIsSubclassOf(dispatchClass, [NSMutableOrderedSet class]);
            const bool isCollection =
                isDictionary || isArray || isSet || isOrderedSet;

            if(isDictionary) {
                if(resolvedSelector == @selector(objectForKey:) ||
                   resolvedSelector == @selector(objectForKeyedSubscript:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionMember;
                } else if(resolvedSelector == @selector(valueForKey:) ||
                          resolvedSelector == @selector(valueForKeyPath:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::DictionaryKVCValue;
                } else if(resolvedSelector == @selector(keyEnumerator)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorFactory;
                    plan.enumeratorIsForKeys = true;
                } else if(resolvedSelector == @selector(objectEnumerator)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorFactory;
                } else if(resolvedSelector == @selector(allKeys) ||
                          resolvedSelector == @selector(allValues) ||
                          resolvedSelector == @selector(allKeysForObject:) ||
                          resolvedSelector ==
                              @selector(objectsForKeys:notFoundMarker:) ||
                          resolvedSelector ==
                              @selector(keysSortedByValueUsingSelector:) ||
                          resolvedSelector ==
                              @selector(keysSortedByValueUsingComparator:) ||
                          resolvedSelector ==
                              @selector(keysSortedByValueWithOptions:usingComparator:) ||
                          resolvedSelector ==
                              @selector(keysOfEntriesPassingTest:) ||
                          resolvedSelector ==
                              @selector(keysOfEntriesWithOptions:passingTest:)) {
                    plan.anchorsReturnedCollection = true;
                } else if(resolvedSelector == @selector(setValue:forKeyPath:)) {
                    // An immutable root dictionary can mutate a nested mutable
                    // dictionary via dotted KVC keyPath.
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 0;
                    plan.collectionArgKeyMask = 1u << 1;
                }
            } else if(isArray) {
                if(resolvedSelector == @selector(objectAtIndex:) ||
                   resolvedSelector == @selector(firstObject) ||
                   resolvedSelector == @selector(lastObject) ||
                   resolvedSelector == @selector(objectAtIndexedSubscript:) ||
                   resolvedSelector == @selector(firstObjectCommonWithArray:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionMember;
                } else if(resolvedSelector == @selector(objectEnumerator) ||
                          resolvedSelector ==
                              @selector(reverseObjectEnumerator)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorFactory;
                } else if(resolvedSelector == @selector(subarrayWithRange:) ||
                          resolvedSelector == @selector(arrayByAddingObject:) ||
                          resolvedSelector ==
                              @selector(arrayByAddingObjectsFromArray:) ||
                          resolvedSelector ==
                              @selector(objectsAtIndexes:) ||
                          resolvedSelector ==
                              @selector(filteredArrayUsingPredicate:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingSelector:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingComparator:) ||
                          resolvedSelector ==
                              @selector(sortedArrayWithOptions:usingComparator:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingDescriptors:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingFunction:context:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingFunction:context:hint:)) {
                    plan.anchorsReturnedCollection = true;
                }
            } else if(isSet) {
                if(resolvedSelector == @selector(member:) ||
                   resolvedSelector == @selector(anyObject)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionMember;
                } else if(resolvedSelector == @selector(objectEnumerator)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorFactory;
                } else if(resolvedSelector == @selector(allObjects) ||
                          resolvedSelector == @selector(setByAddingObject:) ||
                          resolvedSelector ==
                              @selector(setByAddingObjectsFromSet:) ||
                          resolvedSelector ==
                              @selector(setByAddingObjectsFromArray:) ||
                          resolvedSelector ==
                              @selector(filteredSetUsingPredicate:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingDescriptors:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingComparator:) ||
                          resolvedSelector ==
                              @selector(sortedArrayWithOptions:usingComparator:)) {
                    plan.anchorsReturnedCollection = true;
                }
            } else if(isOrderedSet) {
                if(resolvedSelector == @selector(objectAtIndex:) ||
                   resolvedSelector == @selector(firstObject) ||
                   resolvedSelector == @selector(lastObject) ||
                   resolvedSelector == @selector(objectAtIndexedSubscript:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionMember;
                } else if(resolvedSelector == @selector(objectEnumerator) ||
                          resolvedSelector ==
                              @selector(reverseObjectEnumerator)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorFactory;
                } else if(resolvedSelector == @selector(array) ||
                          resolvedSelector == @selector(set)) {
                    // Live proxy views backed by an ordered set follow source
                    // mutations without receiving mutators themselves; delegate
                    // their anchors to the backing ordered set instead.
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionViewFactory;
                } else if(resolvedSelector == @selector(reversedOrderedSet) ||
                          resolvedSelector == @selector(objectsAtIndexes:) ||
                          resolvedSelector ==
                              @selector(filteredOrderedSetUsingPredicate:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingComparator:) ||
                          resolvedSelector ==
                              @selector(sortedArrayWithOptions:usingComparator:) ||
                          resolvedSelector ==
                              @selector(sortedArrayUsingDescriptors:)) {
                    // reversedOrderedSet (__NSOrderedSetReversed) returns an
                    // independent snapshot copy, not a live proxy view.
                    plan.anchorsReturnedCollection = true;
                }
            } else if(classIsSubclassOf(dispatchClass, [NSBundle class])) {
                if(resolvedSelector == @selector(objectForInfoDictionaryKey:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::CollectionMember;
                }
            } else if(classIsSubclassOf(dispatchClass, [NSEnumerator class])) {
                if(resolvedSelector == @selector(nextObject)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::EnumeratorMember;
                } else if(resolvedSelector == @selector(allObjects)) {
                    plan.anchorsReturnedCollection = true;
                }
            } else if(Class moClass = LC32ManagedObjectClass();
                      moClass && classIsSubclassOf(dispatchClass, moClass)) {
                if(resolvedSelector == @selector(primitiveValueForKey:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::ManagedObjectAttribute;
                } else if(resolvedSelector == @selector(valueForKey:) ||
                          resolvedSelector == @selector(valueForKeyPath:)) {
                    plan.borrowedPolicy =
                        LC32BorrowedResultPolicy::ManagedObjectKVCValue;
                } else if(resolvedSelector == @selector(setPrimitiveValue:forKey:) ||
                          resolvedSelector == @selector(setValue:forKey:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector ==
                              @selector(setValuesForKeysWithDictionary:) ||
                          resolvedSelector == @selector(setValue:forKeyPath:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                } else if(resolvedSelector == @selector(didTurnIntoFault)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ClearAll;
                }
            }

            if(isCollection) {
                if(plan.isInitializerFamily) {
                    plan.anchorsReturnedCollection = true;
                } else if(resolvedSelector == @selector(copy) ||
                          resolvedSelector == @selector(copyWithZone:) ||
                          resolvedSelector == @selector(mutableCopy) ||
                          resolvedSelector == @selector(mutableCopyWithZone:)) {
                    plan.anchorsReturnedCollection = true;
                    plan.propagatesCollectionPolicy = true;
                }
            }

            if(isMutableDictionary) {
                if(resolvedSelector == @selector(removeAllObjects)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ClearAll;
                } else if(resolvedSelector == @selector(setObject:forKey:) ||
                          resolvedSelector ==
                              @selector(setObject:forKeyedSubscript:) ||
                          resolvedSelector == @selector(setValue:forKey:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 0;
                    plan.collectionArgKeyMask = 1u << 1;
                } else if(resolvedSelector == @selector(setDictionary:) ||
                          resolvedSelector ==
                              @selector(addEntriesFromDictionary:) ||
                          resolvedSelector ==
                              @selector(setValuesForKeysWithDictionary:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                } else if(resolvedSelector == @selector(removeObjectForKey:) ||
                          resolvedSelector == @selector(removeObjectsForKeys:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ReconcileOnly;
                }
            } else if(isMutableArray) {
                if(resolvedSelector == @selector(removeAllObjects)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ClearAll;
                } else if(resolvedSelector == @selector(addObject:) ||
                          resolvedSelector == @selector(insertObject:atIndex:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector == @selector(addObjectsFromArray:) ||
                          resolvedSelector ==
                              @selector(insertObjects:atIndexes:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                } else if(resolvedSelector ==
                              @selector(replaceObjectAtIndex:withObject:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 1;
                } else if(resolvedSelector ==
                              @selector(setObject:atIndexedSubscript:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector == @selector(setArray:) ||
                          resolvedSelector ==
                              @selector(replaceObjectsInRange:withObjectsFromArray:) ||
                          resolvedSelector ==
                              @selector(replaceObjectsInRange:withObjectsFromArray:range:) ||
                          resolvedSelector ==
                              @selector(replaceObjectsAtIndexes:withObjects:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                } else if(resolvedSelector == @selector(removeLastObject) ||
                          resolvedSelector == @selector(removeObjectAtIndex:) ||
                          resolvedSelector == @selector(removeObject:) ||
                          resolvedSelector == @selector(removeObject:inRange:) ||
                          resolvedSelector ==
                              @selector(removeObjectIdenticalTo:) ||
                          resolvedSelector ==
                              @selector(removeObjectIdenticalTo:inRange:) ||
                          resolvedSelector ==
                              @selector(removeObjectsInRange:) ||
                          resolvedSelector ==
                              @selector(removeObjectsAtIndexes:) ||
                          resolvedSelector ==
                              @selector(removeObjectsInArray:) ||
                          resolvedSelector ==
                              @selector(filterUsingPredicate:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ReconcileOnly;
                }
            } else if(isMutableSet) {
                if(resolvedSelector == @selector(removeAllObjects)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ClearAll;
                } else if(resolvedSelector == @selector(addObject:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector == @selector(addObjectsFromArray:) ||
                          resolvedSelector == @selector(unionSet:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                } else if(resolvedSelector == @selector(setSet:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                } else if(resolvedSelector == @selector(removeObject:) ||
                          resolvedSelector == @selector(minusSet:) ||
                          resolvedSelector == @selector(intersectSet:) ||
                          resolvedSelector ==
                              @selector(filterUsingPredicate:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ReconcileOnly;
                }
            } else if(isMutableOrderedSet) {
                if(resolvedSelector == @selector(removeAllObjects)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ClearAll;
                } else if(resolvedSelector == @selector(addObject:) ||
                          resolvedSelector == @selector(insertObject:atIndex:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector == @selector(addObjectsFromArray:) ||
                          resolvedSelector == @selector(addObjects:count:) ||
                          resolvedSelector ==
                              @selector(insertObjects:atIndexes:) ||
                          resolvedSelector == @selector(unionOrderedSet:) ||
                          resolvedSelector == @selector(unionSet:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddOnly;
                } else if(resolvedSelector ==
                              @selector(replaceObjectAtIndex:withObject:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 1;
                } else if(resolvedSelector == @selector(setObject:atIndex:) ||
                          resolvedSelector ==
                              @selector(setObject:atIndexedSubscript:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                    plan.collectionArgValueMask = 1u << 0;
                } else if(resolvedSelector ==
                              @selector(replaceObjectsInRange:withObjects:count:) ||
                          resolvedSelector ==
                              @selector(replaceObjectsAtIndexes:withObjects:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::AddAndReconcile;
                } else if(resolvedSelector == @selector(removeObjectAtIndex:) ||
                          resolvedSelector == @selector(removeObject:) ||
                          resolvedSelector ==
                              @selector(removeObjectsInRange:) ||
                          resolvedSelector ==
                              @selector(removeObjectsAtIndexes:) ||
                          resolvedSelector ==
                              @selector(removeObjectsInArray:) ||
                          resolvedSelector == @selector(minusOrderedSet:) ||
                          resolvedSelector == @selector(minusSet:) ||
                          resolvedSelector == @selector(intersectOrderedSet:) ||
                          resolvedSelector == @selector(intersectSet:) ||
                          resolvedSelector ==
                              @selector(filterUsingPredicate:)) {
                    plan.collectionMutation =
                        LC32CollectionMutationKind::ReconcileOnly;
                }
            }
        } else if(plan.returnsObject) {
            // Class factory methods returning Foundation collections
            // (including subclasses such as NSCountedSet).
            const char *selName = sel_getName(resolvedSelector);
            Class instanceClass = objc_getClass(class_getName(dispatchClass));
            if(selName && instanceClass) {
                if(classIsSubclassOf(instanceClass, [NSArray class]) &&
                   strncmp(selName, "arrayWith", 9) == 0) {
                    plan.anchorsReturnedCollection = true;
                } else if(classIsSubclassOf(instanceClass,
                                            [NSDictionary class]) &&
                          strncmp(selName, "dictionaryWith", 14) == 0) {
                    plan.anchorsReturnedCollection = true;
                } else if(classIsSubclassOf(instanceClass, [NSSet class]) &&
                          strncmp(selName, "setWith", 7) == 0) {
                    plan.anchorsReturnedCollection = true;
                } else if(classIsSubclassOf(instanceClass,
                                            [NSOrderedSet class]) &&
                          strncmp(selName, "orderedSetWith", 14) == 0) {
                    plan.anchorsReturnedCollection = true;
                }
            }
        }
    }
}

} // namespace

u64 LC32InvokeHostSelector(u64 host_self, u64 host_cmd, u64 va_args) {
    /* Shadow any initializer which synchronously called guest code for this
     * entire nested bridge operation—not just its native dispatch. Receiver
     * acquisition, argument/result conversion, and guard destruction can all
     * perform ownership work which belongs to this call rather than the outer
     * initializer. Declaring this first keeps the boundary alive until every
     * later local has unwound. */
    LC32HostInitializerInvocationScope invocationBoundary(nil);

    // ARMv7 stores parameters in r0-r3 and stack pointer. r0-r3 is already reserved for self and cmd, so we read the rest from stack pointer

    u32 structPtr = 0, structLen;
    const bool returnGuestObject =
        (host_cmd & SEL_RETURN_GUEST_OBJECT) != 0;
    const bool allowUnmappedReceiver =
        (host_cmd & SEL_ALLOW_UNMAPPED_RECEIVER) != 0;
    if(returnGuestObject && (host_cmd & SEL_RETURN_STRUCT)) {
        fprintf(stderr,
            "LC32: selector cannot request both struct and guest-object "
            "returns\n");
        return 0;
    }
    if(host_cmd & SEL_RETURN_STRUCT) {
        host_cmd &= ~SEL_RETURN_STRUCT;
        u32 header[2] = {};
        if(Dynarmic_read_guest_memory_checked(va_args, header, sizeof(header))) {
            structPtr = header[0];
            structLen = header[1];
        } else {
            if(va_args > UINT32_MAX - (sizeof(header) - 1)) {
                fprintf(stderr,
                    "LC32: overflowing struct-return header address 0x%llx\n",
                    (unsigned long long)va_args);
                return 0;
            }
            structPtr = Dynarmic_current_user_callbacks()->MemoryRead32(
                static_cast<u32>(va_args));
            structLen = Dynarmic_current_user_callbacks()->MemoryRead32(
                static_cast<u32>(va_args + sizeof(u32)));
        }
        va_args += sizeof(header);
    }
    host_cmd &= ~SEL_RETURN_GUEST_OBJECT;
    host_cmd &= ~SEL_ALLOW_UNMAPPED_RECEIVER;

    SEL selector = (SEL)host_cmd;
    const SEL originalSelector = selector;
    LC32HostInvocationReceiverGuard receiverGuard;
    id receiver = nil;
    if(!LC32AcquireHostInvocationReceiver(
            host_self, receiverGuard, &receiver,
            allowUnmappedReceiver)) {
        fprintf(stderr,
            "LC32: refusing to invoke %s on unregistered or dead "
            "receiver 0x%llx\n",
            selector ? sel_getName(selector) : "<null selector>",
            (unsigned long long)host_self);
        return 0;
    }
    Class rawDispatchClass = object_getClass(receiver);
    const u64 hookGen = LC32HostSelectorHookGeneration();
    const bool allowPlanCache =
        rawDispatchClass != nullptr && originalSelector != nullptr &&
        originalSelector != @selector(retain) &&
        originalSelector != @selector(release);
    thread_local std::unique_ptr<
        std::array<LC32HostSelectorPlan, kLC32HostSelectorPlanCacheSize>>
        planCache;
    LC32HostSelectorPlan plan;
    bool planCacheHit = false;
    size_t planSlot = 0;
    if(allowPlanCache) {
        if(!planCache) {
            planCache = std::make_unique<
                std::array<LC32HostSelectorPlan,
                           kLC32HostSelectorPlanCacheSize>>();
        }
        planSlot = LC32HostSelectorPlanSlot(rawDispatchClass, originalSelector);
        const LC32HostSelectorPlan &cached = (*planCache)[planSlot];
        if(cached.rawDispatchClass == rawDispatchClass &&
           cached.originalSelector == originalSelector &&
           cached.hookGeneration == hookGen) {
            // Copy by value so reentrant calls on this thread cannot clobber
            // the active plan if they hash to the same cache slot.
            plan = cached;
            planCacheHit = true;
        }
    }

    Class dispatchClass = rawDispatchClass;
    bool invokeSuper = false;
    LC32HostSelectorHook hook = {};
    Method method = nullptr;
    LC32HostInvocationReceiverGuard forwardingSignatureGuard;
    NSMethodSignature *forwardingSignature = nil;

    if(planCacheHit) {
        dispatchClass = plan.dispatchClass;
        invokeSuper = plan.invokeSuper;
        hook = plan.hook;
        method = plan.method;
        selector = plan.resolvedSelector;
        host_cmd = (u64)selector;
    } else {
        invokeSuper = [(id)dispatchClass isGuestClass];
        const bool isMetaClass =
            dispatchClass ? class_isMetaClass(dispatchClass) : false;
        if(invokeSuper && !isMetaClass) {
            /*
             * The receiver guard acquired the mirror before its isa was read and
             * keeps it alive across the complete native dispatch and result
             * conversion interval. Verify that an initializer or runtime hook did
             * not change its dynamic class during acquisition.
             */
            if(object_getClass(receiver) != dispatchClass) {
                fprintf(stderr,
                    "LC32: guest mirror %p changed class before %s\n",
                    receiver, sel_getName(selector));
                return 0;
            }
        }
        if(invokeSuper && selector == @selector(retain)) {
            Method retainMethod = class_getInstanceMethod(
                dispatchClass, selector);
            if(retainMethod && method_getImplementation(retainMethod) ==
                    (IMP)&LC32GuestMirrorRetain) {
                LC32OperationTraceRawSelector(receiver, originalSelector, 0);
                /* objc_msgSendSuper to NSObject's retain does not reliably add a
                 * root reference when the receiver's class implements custom RR.
                 * This is the native half of an ordinary guest retain, so invoke
                 * the synthesized mirror's exact implementation directly. */
                return (u64)(uintptr_t)LC32GuestMirrorRetain(
                    receiver, selector);
            }
        }
        if(invokeSuper && selector == @selector(release)) {
            Method releaseMethod = class_getInstanceMethod(
                dispatchClass, selector);
            if(releaseMethod && method_getImplementation(releaseMethod) ==
                    (IMP)&LC32GuestMirrorRelease) {
                LC32OperationTraceRawSelector(receiver, originalSelector, 0);
                /* Ordinary guest-to-host sends deliberately start at the first
                 * native superclass, avoiding recursion into guest methods. The
                 * synthesized mirror's release override is host-only, however,
                 * and must coordinate its final native +1 with the guest lifetime
                 * pin while the mirror is still alive. */
                /* This SVC owns the +1 paired with the non-final guest ownership
                 * being released. When receiverGuard also owns a weak-promotion +1,
                 * transfer it into the coordinated release instead of first leaving
                 * it as the sole Live native reference and releasing it again from
                 * the guard destructor. Consuming the available references beneath
                 * the release mutex makes finality one serialized decision. */
                const unsigned ownedReferenceCount =
                    receiverGuard.relinquishIfEqual(receiver) ? 2 : 1;
                LC32GuestHostCallQuiescence quiescence;
                LC32GuestMirrorReleaseImplementation(
                    receiver, ownedReferenceCount);
                quiescence.finish();
                return 0;
            }
        }
        if(invokeSuper) {
            do {
                dispatchClass = class_getSuperclass(dispatchClass);
            } while(dispatchClass && [(id)dispatchClass isGuestClass]);
        }
        hook = LC32FindHostSelectorHook(dispatchClass, selector);
        if(hook.replacement) {
            selector = hook.replacement;
            host_cmd = (u64)selector;
        }
        method = dispatchClass
            ? class_getInstanceMethod(dispatchClass, selector)
            : nullptr;
        bool recoveredSwizzled = false;
        if(!method && !invokeSuper && dispatchClass && receiver &&
                ![receiver respondsToSelector:selector]) {
            if(SEL recovered = LC32RecoverSwizzledShimSelector(
                    receiver, selector)) {
                selector = recovered;
                host_cmd = (u64)selector;
                method = class_getInstanceMethod(dispatchClass, selector);
                recoveredSwizzled = true;
            }
        }
        if(!method && invokeSuper) {
            LC32OperationTraceRawSelector(receiver, originalSelector, 0);
            /*
             * A guest-backed mirror forwarded this message to the host, but the
             * host class chain has no implementation for it.  The guest framework
             * shims (e.g. the iOS-10 UITableView) carry delegate-callback methods
             * such as scrollViewDidEndDecelerating: which the newer host UIKit
             * refactored away, so the mirror legitimately responds to them while
             * the host dispatch finds nothing.  Real iOS would run the class's
             * own inherited implementation; the correct emulation is a no-op, not
             * raising "unrecognized selector" through the host forwarder.
             */
            printf("LC32: host dispatch for %s on guest-mirror %s has no "
                   "implementation; ignoring\n",
                   sel_getName(selector),
                   receiver ? class_getName(object_getClass(receiver)) : "<nil>");
            return 0;
        }
        /* A native object may implement a selector through Objective-C message
         * forwarding without installing a concrete Method. GameKit uses this
         * for achievement properties, including double-valued accessors. Their
         * forwarding signature is still authoritative for the native ABI; an
         * integer-only fallback would read x0 instead of the returned d0.
         *
         * Keep ordinary Method lookups on their existing fast path. Only query
         * native receivers after the missing guest-super case above has exited:
         * a mirror's signature can describe ARM32 guest code or reenter it.
         * Hold the returned signature for this invocation, not in a global cache,
         * since forwarding can depend on the individual receiver's current state. */
        if(!method && receiver) {
            LC32GuestHostCallQuiescence quiescence;
            forwardingSignature = [receiver methodSignatureForSelector:selector];
            forwardingSignatureGuard.acquireUnmapped(forwardingSignature);
        }
        LC32BuildHostSelectorPlan(
            plan, rawDispatchClass, originalSelector, dispatchClass,
            invokeSuper, isMetaClass, hook, selector, method,
            forwardingSignature, hookGen);
        if(allowPlanCache && method && !recoveredSwizzled &&
           LC32HostSelectorHookGeneration() == hookGen) {
            (*planCache)[planSlot] = plan;
        }
    }

    const NSUInteger methodArgumentCount = plan.methodArgumentCount;
    const bool hasMethodSignature = plan.hasMethodSignature;

    // Read all 9 guest argument slots in ONE permission-checked copy (one
    // guestVmMutex lock while the VM epoch is parked, rather than nine).
    // Fixed 0-arg methods skip reading guest stack memory entirely. If the
    // 72-byte bulk read fails (e.g. a guard page within 72 bytes of SP), fall
    // back to reading readable slots one by one up to the first unreadable
    // slot, faulting via MemoryRead64 only if a required argument slot itself
    // is unreadable.
    const bool usesHostStackVarargs = plan.usesHostStackVarargs;
    u64 args[9] = {};
    size_t slotsRead = 0;
    auto faultGuestArgSlot = [&](size_t slotIndex) {
        const u64 faultAddr = va_args + slotIndex * sizeof(u64);
        if(faultAddr > UINT32_MAX - (sizeof(u64) - 1)) {
            fprintf(stderr,
                "LC32: overflowing selector argument address 0x%llx for %s\n",
                (unsigned long long)faultAddr,
                selector ? sel_getName(selector) : "<null selector>");
            return;
        }
        (void)Dynarmic_current_user_callbacks()->MemoryRead64(
            static_cast<u32>(faultAddr));
    };
    const bool isZeroArgFixedMethod = plan.isZeroArgFixedMethod;
    if(!isZeroArgFixedMethod) {
        if(Dynarmic_read_guest_memory_checked(va_args, args, sizeof(args))) {
            slotsRead = 9;
        } else {
            for(size_t i = 0; i < 9; i++) {
                const u64 slotAddr = va_args + i * sizeof(u64);
                if(!Dynarmic_read_guest_memory_checked(slotAddr, &args[i],
                                                       sizeof(u64))) {
                    break;
                }
                slotsRead = i + 1;
            }
            const size_t minRequiredSlots = hasMethodSignature
                ? (size_t)MIN(methodArgumentCount - 2, (NSUInteger)9)
                : 1u;
            if(slotsRead < minRequiredSlots) {
                faultGuestArgSlot(slotsRead);
                return 0;
            }
        }
    }
    /*
     * Diagnostics may inspect the native retain count. Keep them after the
     * registry's weak promotion and argument read so a stale receiver or
     * absent first argument is never dereferenced.
     */
    LC32OperationTraceRawSelector(receiver, originalSelector,
                                  slotsRead ? args[0] : 0);

    /*
     * A guest pointer cannot be handed to an ARM64 Objective-C method. Shim
     * sources tag pointers to 64-bit guest temporaries; substitute native
     * stack storage for objc_msgSend and copy the result back afterwards.
     * Instantiate this ~2 KiB scratch block lazily only when a tagged indirect,
     * aggregate, or object-array argument is present (invocation-local so
     * recursive callbacks remain isolated).
     */
    enum class LC32FloatingIndirectType : u8 {
        None,
        Float,
        Double,
    };
    struct LC32HostSelectorScratch {
        // Explicit empty ctor leaves the two large storage arrays uninitialized
        // until targeted fill(0) calls write only the used argument slots.
        LC32HostSelectorScratch() {}
        u32 indirectGuestStorage[9] = {};
        u64 indirectHostStorage[9] = {};
        u32 sizedIndirectGuestStorage[9] = {};
        u32 sizedIndirectSize[9] = {};
        alignas(16) std::array<u8, LC32_HOST_SIZED_INDIRECT_MAX_SIZE>
            sizedIndirectHostStorage[9];
        LC32FloatingIndirectType floatingIndirectType[9] = {};
        float floatingIndirectFloatStorage[9] = {};
        double floatingIndirectDoubleStorage[9] = {};
        alignas(16) std::array<u8, 64> aggregateHostStorage[9];
        size_t aggregateHostSize[9] = {};
        std::unique_ptr<u64[]> objectArrayHostStorage[9];
        bool hasIndirectWriteback = false;
    };
    std::optional<LC32HostSelectorScratch> scratch;
    auto ensureScratch = [&]() -> LC32HostSelectorScratch & {
        if(!scratch.has_value()) scratch.emplace();
        return *scratch;
    };

    bool hasTaggedAggregate = false;
    if(hasMethodSignature) {
        const unsigned int argumentCount =
            (unsigned int)MIN(methodArgumentCount - 2, (NSUInteger)9);
        for(unsigned int index = 0; index < argumentCount; index++) {
            const LC32HostSelectorArgPlan &arg = plan.args[index];
            if(!arg.unqualChar) continue;
            if(arg.unqualChar == '@' && arg.secondChar != '?') {
                LC32TraceNativeNetworkObject(
                    "guest->host", selector, index, (id)args[index]);
            }
            if(arg.unqualChar == '@' && LC32BlockArgumentTraceEnabled()) {
                id nativeBlock = (id)args[index];
                const char *argumentClass = nativeBlock
                    ? class_getName(object_getClass(nativeBlock))
                    : nullptr;
                const bool isNativeBlock =
                    arg.secondChar == '?' ||
                    (argumentClass && strstr(argumentClass, "Block"));
                if(isNativeBlock) {
                    char *declaredType = method
                        ? method_copyArgumentType(method, index + 2)
                        : nullptr;
                    const char *declared = declaredType
                        ? LC32SkipTypeQualifiers(declaredType)
                        : (arg.secondChar == '?' ? "@?" : "@");
                    fprintf(stderr,
                        "LC32 block argument: -[%s %s] index=%u "
                        "declared=%s native=%p class=%s guest=0x%08x\n",
                        receiver
                            ? class_getName(object_getClass(receiver))
                            : "(null)",
                        sel_getName(selector), index, declared,
                        nativeBlock, argumentClass ?: "(null)",
                        nativeBlock ? [nativeBlock guest_selfOrNull] : 0);
                    fflush(stderr);
                    free(declaredType);
                }
            }
            /*
             * LC32GuestToHostCString marks heap-backed cross-page strings in
             * bit 63 so the guest can release them after this synchronous
             * call. That ownership bit is not part of the native address.
             */
            if(arg.unqualChar == '*' &&
               (args[index] & DynarmicHostString_NEED_FREE)) {
                args[index] &= ~DynarmicHostString_NEED_FREE;
            }
            const u64 argumentTag =
                args[index] & LC32_GUEST_ARGUMENT_TAG_MASK;
            const bool isTaggedPointer =
                arg.unqualChar == '^' &&
                argumentTag == LC32_GUEST_INDIRECT_ARGUMENT_TAG &&
                (u32)args[index] != 0;
            const bool isTaggedFloatingPointer =
                (arg.pointeeChar == 'f' || arg.pointeeChar == 'd') &&
                argumentTag ==
                    LC32_GUEST_FLOATING_INDIRECT_ARGUMENT_TAG &&
                (u32)args[index] != 0;
            const bool isTaggedSizedPointer =
                arg.unqualChar == '^' &&
                argumentTag ==
                    LC32_GUEST_SIZED_INDIRECT_ARGUMENT_TAG &&
                (u32)args[index] != 0;
            const bool isTaggedObjectArray =
                arg.unqualChar == '^' &&
                arg.secondChar == '@' &&
                argumentTag == LC32_GUEST_OBJECT_ARRAY_ARGUMENT_TAG &&
                (u32)args[index] != 0;
            const bool isTaggedAggregate =
                arg.unqualChar == '{' &&
                argumentTag == LC32_GUEST_AGGREGATE_ARGUMENT_TAG &&
                (u32)args[index] != 0;
            const bool untaggedDesyncsSlots =
                !isTaggedAggregate && arg.untaggedDesyncsSlots;
            if(argumentTag == LC32_GUEST_OBJECT_ARRAY_ARGUMENT_TAG &&
               !isTaggedObjectArray) {
                printf("LC32: refusing object-array argument %u for "
                       "non-object-pointer selector %s\n", index,
                       sel_getName(selector));
                return 0;
            }
            if(argumentTag == LC32_GUEST_INDIRECT_ARGUMENT_TAG &&
               !isTaggedPointer) {
                printf("LC32: refusing indirect argument %u for "
                       "non-pointer selector %s\n", index,
                       sel_getName(selector));
                return 0;
            }
            if(argumentTag ==
                    LC32_GUEST_FLOATING_INDIRECT_ARGUMENT_TAG &&
               !isTaggedFloatingPointer) {
                printf("LC32: refusing floating-indirect argument %u for "
                       "non-floating-pointer selector %s\n", index,
                       sel_getName(selector));
                return 0;
            }
            if(argumentTag ==
                    LC32_GUEST_SIZED_INDIRECT_ARGUMENT_TAG &&
               !isTaggedSizedPointer) {
                printf("LC32: refusing sized-indirect argument %u for "
                       "non-pointer selector %s\n", index,
                       sel_getName(selector));
                return 0;
            }
            if(argumentTag == LC32_GUEST_AGGREGATE_ARGUMENT_TAG &&
               !isTaggedAggregate) {
                printf("LC32: refusing aggregate argument %u for "
                       "non-aggregate selector %s\n", index,
                       sel_getName(selector));
                return 0;
            }
            if(isTaggedObjectArray) {
                const u32 guestStorage = (u32)args[index];
                LC32HostObjectArrayDescriptor descriptor = {};
                const int selectorCountArgumentIndex =
                    plan.objectArrayCountArgIndex;
                if(Dynarmic_mem_1read(guestStorage, sizeof(descriptor),
                        reinterpret_cast<char *>(&descriptor)) != 0 ||
                   descriptor.magic != LC32_HOST_OBJECT_ARRAY_MAGIC ||
                   descriptor.reserved != 0 ||
                   descriptor.count > LC32_HOST_OBJECT_ARRAY_MAX_COUNT ||
                   selectorCountArgumentIndex < 0 ||
                   descriptor.countArgumentIndex !=
                       (u32)selectorCountArgumentIndex ||
                   descriptor.countArgumentIndex >= argumentCount ||
                   descriptor.countArgumentIndex == index) {
                    printf("LC32: invalid object-array descriptor for "
                           "argument %u of %s\n", index,
                           sel_getName(selector));
                    return 0;
                }

                const bool validCountType =
                    plan.args[descriptor.countArgumentIndex]
                        .validObjectArrayCountType;
                if(!validCountType ||
                   args[descriptor.countArgumentIndex] != descriptor.count) {
                    printf("LC32: mismatched object-array count for "
                           "argument %u of %s\n", index,
                           sel_getName(selector));
                    return 0;
                }

                const u64 objectBytes =
                    (u64)descriptor.count * sizeof(u64);
                const u64 objectAddress =
                    (u64)guestStorage + sizeof(descriptor);
                if(objectAddress + objectBytes > UINT64_C(0x100000000)) {
                    printf("LC32: overflowing object-array descriptor for "
                           "argument %u of %s\n", index,
                           sel_getName(selector));
                    return 0;
                }

                if(descriptor.count) {
                    auto &s = ensureScratch();
                    s.objectArrayHostStorage[index].reset(
                        new(std::nothrow) u64[descriptor.count]);
                    if(!s.objectArrayHostStorage[index]) {
                        printf("LC32: cannot allocate object-array argument "
                               "%u of %s\n", index,
                               sel_getName(selector));
                        return 0;
                    }
                    if(objectBytes && Dynarmic_mem_1read(
                            (u32)objectAddress, (size_t)objectBytes,
                            reinterpret_cast<char *>(
                                s.objectArrayHostStorage[index].get())) != 0) {
                        printf("LC32: unreadable object-array descriptor for "
                               "argument %u of %s\n", index,
                               sel_getName(selector));
                        return 0;
                    }
                    args[index] = (u64)s.objectArrayHostStorage[index].get();
                } else {
                    args[index] = 0;
                }
                continue;
            }
            if(isTaggedAggregate) {
                const NSUInteger nativeSize = arg.aggregateNativeSize;
                const NSUInteger nativeAlignment = arg.aggregateNativeAlign;
                auto &s = ensureScratch();
                if(nativeSize && nativeSize <= s.aggregateHostStorage[index].size()) {
                    s.aggregateHostStorage[index].fill(0);
                }
                if(!nativeSize || nativeSize >
                        s.aggregateHostStorage[index].size() ||
                   Dynarmic_mem_1read((u32)args[index], nativeSize,
                       reinterpret_cast<char *>(
                           s.aggregateHostStorage[index].data())) != 0) {
                    printf("LC32: invalid aggregate argument %u of %s "
                           "(size=%lu alignment=%lu)\n", index,
                           sel_getName(selector), (unsigned long)nativeSize,
                           (unsigned long)nativeAlignment);
                    return 0;
                }
                s.aggregateHostSize[index] = nativeSize;
                hasTaggedAggregate = true;
                continue;
            }
            if(untaggedDesyncsSlots) {
                // This untagged composite/complex can occupy multiple physical
                // slots in raw args[], so subsequent args[index] entries are
                // continuation words rather than later logical arguments. Stop
                // tag conversion here and let typed packing fall back to raw
                // (or refuse below if an earlier argument was tagged).
                break;
            }
            if(isTaggedSizedPointer) {
                LC32HostSizedIndirectDescriptor descriptor = {};
                const u32 descriptorAddress = (u32)args[index];
                auto &s = ensureScratch();
                const bool validDescriptorHeader =
                    Dynarmic_mem_1read(descriptorAddress,
                        sizeof(descriptor), reinterpret_cast<char *>(
                            &descriptor)) == 0 &&
                    descriptor.magic == LC32_HOST_SIZED_INDIRECT_MAGIC &&
                    descriptor.reserved == 0 && descriptor.storage != 0 &&
                    descriptor.size != 0 &&
                    descriptor.size <=
                        LC32_HOST_SIZED_INDIRECT_MAX_SIZE &&
                    (u64)descriptor.storage + descriptor.size <=
                        UINT64_C(0x100000000);
                if(validDescriptorHeader) {
                    s.sizedIndirectHostStorage[index].fill(0);
                }
                const bool validDescriptor =
                    validDescriptorHeader &&
                    Dynarmic_mem_1read(descriptor.storage, descriptor.size,
                        reinterpret_cast<char *>(
                            s.sizedIndirectHostStorage[index].data())) == 0;
                if(!validDescriptor) {
                    printf("LC32: invalid sized-indirect argument %u of %s\n",
                           index, sel_getName(selector));
                    return 0;
                }
                s.sizedIndirectGuestStorage[index] = descriptor.storage;
                s.sizedIndirectSize[index] = descriptor.size;
                s.hasIndirectWriteback = true;
                args[index] = (u64)s.sizedIndirectHostStorage[index].data();
                continue;
            }
            if(isTaggedFloatingPointer) {
                const u32 guestStorage = (u32)args[index];
                double canonicalValue = 0.0;
                args[index] = 0;
                if(Dynarmic_mem_1read(
                        guestStorage, sizeof(canonicalValue),
                        reinterpret_cast<char *>(&canonicalValue)) != 0) {
                    continue;
                }
                auto &s = ensureScratch();
                s.indirectGuestStorage[index] = guestStorage;
                s.hasIndirectWriteback = true;
                if(arg.pointeeChar == 'f') {
                    s.floatingIndirectType[index] =
                        LC32FloatingIndirectType::Float;
                    s.floatingIndirectFloatStorage[index] =
                        (float)canonicalValue;
                    args[index] =
                        (u64)&s.floatingIndirectFloatStorage[index];
                } else {
                    s.floatingIndirectType[index] =
                        LC32FloatingIndirectType::Double;
                    s.floatingIndirectDoubleStorage[index] = canonicalValue;
                    args[index] =
                        (u64)&s.floatingIndirectDoubleStorage[index];
                }
                continue;
            }
            if(!isTaggedPointer) continue;

            const u32 guestStorage = (u32)args[index];
            args[index] = 0;
            u64 initialValue = 0;
            if(!guestStorage || Dynarmic_mem_1read(
                    guestStorage, sizeof(initialValue),
                    reinterpret_cast<char *>(&initialValue)) != 0) {
                continue;
            }
            auto &s = ensureScratch();
            s.indirectHostStorage[index] = initialValue;
            s.indirectGuestStorage[index] = guestStorage;
            s.hasIndirectWriteback = true;
            args[index] = (u64)&s.indirectHostStorage[index];
        }
    } else {
        for(size_t index = 0; index < 9; index++) {
            const u64 argumentTag =
                args[index] & LC32_GUEST_ARGUMENT_TAG_MASK;
            if((argumentTag != LC32_GUEST_INDIRECT_ARGUMENT_TAG &&
                argumentTag !=
                    LC32_GUEST_FLOATING_INDIRECT_ARGUMENT_TAG &&
                argumentTag !=
                    LC32_GUEST_SIZED_INDIRECT_ARGUMENT_TAG &&
                argumentTag != LC32_GUEST_OBJECT_ARRAY_ARGUMENT_TAG &&
                argumentTag != LC32_GUEST_AGGREGATE_ARGUMENT_TAG) ||
               !(u32)args[index]) {
                continue;
            }
            printf("LC32: cannot marshal pointer argument %zu for "
                   "unresolved selector %s\n", index,
                   sel_getName(selector));
            return 0;
        }
    }

    auto finishIndirectArguments = [&](u64 result) -> u64 {
        if(hook.didInvoke) hook.didInvoke(receiver, args);
        if(!scratch.has_value() || !scratch->hasIndirectWriteback) {
            return result;
        }
        auto &s = *scratch;
        for(size_t index = 0; index < 9; index++) {
            if(s.sizedIndirectGuestStorage[index]) {
                (void)Dynarmic_mem_1write(
                    s.sizedIndirectGuestStorage[index],
                    s.sizedIndirectSize[index],
                    reinterpret_cast<char *>(
                        s.sizedIndirectHostStorage[index].data()));
                continue;
            }
            if(!s.indirectGuestStorage[index]) continue;
            if(s.floatingIndirectType[index] ==
                    LC32FloatingIndirectType::Float) {
                s.floatingIndirectDoubleStorage[index] =
                    (double)s.floatingIndirectFloatStorage[index];
                (void)Dynarmic_mem_1write(
                    s.indirectGuestStorage[index],
                    sizeof(s.floatingIndirectDoubleStorage[index]),
                    reinterpret_cast<char *>(
                        &s.floatingIndirectDoubleStorage[index]));
                continue;
            }
            if(s.floatingIndirectType[index] ==
                    LC32FloatingIndirectType::Double) {
                (void)Dynarmic_mem_1write(
                    s.indirectGuestStorage[index],
                    sizeof(s.floatingIndirectDoubleStorage[index]),
                    reinterpret_cast<char *>(
                        &s.floatingIndirectDoubleStorage[index]));
                continue;
            }
            (void)Dynarmic_mem_1write(
                s.indirectGuestStorage[index],
                sizeof(s.indirectHostStorage[index]),
                reinterpret_cast<char *>(
                    &s.indirectHostStorage[index]));
        }
        return result;
    };

    /*
     * AAPCS64 allocates scalar floating-point arguments and integer/pointer
     * arguments from independent register banks. The guest shim transports
     * each logical scalar in one 64-bit stack slot, so compact those slots by
     * host type before entering objc_msgSend. In particular, a leading
     * double belongs in d0 and must not also consume x2.
     *
     * Generated float arguments are promoted to double by the variadic guest
     * call. Convert them back to float and place their bits in the low half
     * of the corresponding v register. Known UIKit/CoreGraphics aggregates
     * are transported as one tagged slot. Two- and four-double HFAs occupy
     * d-registers; the six-double CGAffineTransform is passed indirectly.
     */
    u64 integerArguments[9] = {};
    u64 floatingArguments[8] = {};
    bool useTypedScalarArguments = hasMethodSignature;
    if(hasMethodSignature) {
        const NSUInteger argumentCount = methodArgumentCount - 2;
        size_t integerArgumentCount = 0;
        size_t floatingArgumentCount = 0;
        if(argumentCount > 9) useTypedScalarArguments = false;

        for(unsigned int index = 0;
                useTypedScalarArguments && index < argumentCount; index++) {
            const LC32HostSelectorArgPlan &arg = plan.args[index];
            switch(arg.unqualChar) {
                case 'f': {
                    if(floatingArgumentCount >= 8) {
                        useTypedScalarArguments = false;
                        break;
                    }
                    double promotedValue;
                    memcpy(&promotedValue, &args[index],
                           sizeof(promotedValue));
                    const float hostValue = (float)promotedValue;
                    u32 hostBits;
                    memcpy(&hostBits, &hostValue, sizeof(hostBits));
                    floatingArguments[floatingArgumentCount++] = hostBits;
                    break;
                }
                case 'd':
                    if(floatingArgumentCount >= 8) {
                        useTypedScalarArguments = false;
                        break;
                    }
                    floatingArguments[floatingArgumentCount++] = args[index];
                    break;
                case '{': {
                    const size_t nativeSize =
                        scratch.has_value() ? scratch->aggregateHostSize[index] : 0;
                    if(!nativeSize) {
                        // Legacy untagged by-value aggregate from older guest shims.
                        useTypedScalarArguments = false;
                        break;
                    }
                    if(arg.isNSRange) {
                        if(nativeSize != sizeof(NSRange)) {
                            useTypedScalarArguments = false;
                            break;
                        }
                        /*
                         * AAPCS64 does not split a composite between x7 and
                         * the stack.  Leave the last register unused when
                         * only one of the two NSUInteger slots still fits.
                         */
                        if(integerArgumentCount == 5)
                            integerArgumentCount = 6;
                        if(integerArgumentCount + 2 > 9) {
                            useTypedScalarArguments = false;
                            break;
                        }
                        NSRange range;
                        memcpy(&range,
                               scratch->aggregateHostStorage[index].data(),
                               sizeof(range));
                        integerArguments[integerArgumentCount++] =
                            (u64)range.location;
                        integerArguments[integerArgumentCount++] =
                            (u64)range.length;
                        break;
                    }
                    if(nativeSize == sizeof(double) * 2 ||
                       nativeSize == sizeof(double) * 4) {
                        const size_t elementCount =
                            nativeSize / sizeof(double);
                        if(floatingArgumentCount + elementCount > 8) {
                            /* AAPCS64 spills the whole HFA when it does not
                             * fit. The fixed trampoline has no typed FP stack
                             * path yet, so fall back (or reject if tagged). */
                            useTypedScalarArguments = false;
                            break;
                        }
                        for(size_t element = 0; element < elementCount;
                                element++) {
                            memcpy(&floatingArguments[
                                       floatingArgumentCount++],
                                   scratch->aggregateHostStorage[index].data() +
                                       element * sizeof(double),
                                   sizeof(double));
                        }
                        break;
                    }
                    if(nativeSize > 16) {
                        if(integerArgumentCount >= 9) {
                            useTypedScalarArguments = false;
                            break;
                        }
                        integerArguments[integerArgumentCount++] =
                            (u64)scratch->aggregateHostStorage[index].data();
                        break;
                    }
                    useTypedScalarArguments = false;
                    break;
                }
                case '@':
                case '#':
                case ':':
                case '*':
                case '^':
                case '?':
                case 'B':
                case 'C':
                case 'I':
                case 'L':
                case 'Q':
                case 'S':
                case 'b':
                case 'c':
                case 'i':
                case 'l':
                case 'q':
                case 's':
                    if(integerArgumentCount >= 9) {
                        useTypedScalarArguments = false;
                        break;
                    }
                    integerArguments[integerArgumentCount++] = args[index];
                    break;
                default:
                    useTypedScalarArguments = false;
                    break;
            }
        }
        if(hasTaggedAggregate && !useTypedScalarArguments) {
            printf("LC32: cannot pack tagged aggregate arguments for %s\n",
                   sel_getName(selector));
            return 0;
        }
        if(useTypedScalarArguments) {
            /*
             * Objective-C metadata describes only the fixed portion of a
             * variadic method. Preserve the shim's remaining raw slots (and
             * its explicit zero terminator) after the typed fixed arguments.
             * On Darwin ARM64, unnamed variadic arguments start on the stack,
             * not in unused x registers.  The fixed trampoline below places
             * integerArguments[0...5] in x2...x7 and begins its stack payload
             * at integerArguments[6], so leave the unused register slots
             * empty for the variadic selectors known to cross this bridge.
             */
            if(usesHostStackVarargs && integerArgumentCount < 6) {
                integerArgumentCount = 6;
            }
            bool sawVarargsTerminator =
                !usesHostStackVarargs ||
                (argumentCount > 0 && argumentCount <= slotsRead &&
                 args[argumentCount - 1] == 0);
            for(size_t index = argumentCount;
                    index < 9 && integerArgumentCount < 9; index++) {
                const u64 slotValue = args[index];
                integerArguments[integerArgumentCount++] = slotValue;
                if(usesHostStackVarargs && index < slotsRead && slotValue == 0) {
                    sawVarargsTerminator = true;
                }
            }
            if(usesHostStackVarargs && !sawVarargsTerminator) {
                printf("LC32: variadic selector %s exceeds host stack "
                       "argument slots\n", sel_getName(selector));
                return 0;
            }
        }
    }
    if(!useTypedScalarArguments) {
        if(slotsRead < 9) {
            const size_t requiredRawSlots =
                hasMethodSignature ? plan.requiredRawSlots : 9u;
            if(slotsRead < requiredRawSlots) {
                faultGuestArgSlot(slotsRead);
                return 0;
            }
        }
        memcpy(integerArguments, args, sizeof(integerArguments));
        memcpy(floatingArguments, args, sizeof(floatingArguments));
    }

    const LC32HostReturnKind returnKind = plan.returnKind;
    const bool returnsBlock = plan.returnsBlock;
    const bool returnsNSRange = plan.returnsNSRange;
    const unsigned indirectStructReturnSize = plan.indirectStructReturnSize;
    const char returnHomogeneousFloat = plan.returnHomogeneousFloat;

    auto makeHostMessageInvocation = [&](bool invokeSuper, u64 target) {
        LC32HostMessageInvocation invocation = {};
        invocation.invokeSuper = invokeSuper;
        invocation.target = target;
        invocation.selector = host_cmd;
        memcpy(invocation.integerArguments, integerArguments,
               sizeof(integerArguments));
        memcpy(invocation.floatingArguments, floatingArguments,
               sizeof(floatingArguments));
        return invocation;
    };

    auto invokeScalar = [&](bool invokeSuper, u64 target) -> u64 {
        const LC32HostMessageInvocation invocation =
            makeHostMessageInvocation(invokeSuper, target);
        LC32GuestHostCallQuiescence quiescence;
        const bool trackInitializerOwnership =
            plan.isInitializerFamily &&
            receiverGuard.ownsReference();
        LC32HostInitializerInvocationScope initializerScope(
            trackInitializerOwnership ? receiver : nil);
        double floatingResult;
        switch(returnKind) {
            case LC32HostReturnKind::Float:
                floatingResult =
                    LC32InvokeHostMessageFloat(&invocation);
                break;
            case LC32HostReturnKind::Double:
                floatingResult =
                    LC32InvokeHostMessageDouble(&invocation);
                break;
            case LC32HostReturnKind::Integer: {
                const u64 result =
                    LC32InvokeHostMessageInteger(&invocation);
                const int initializerOwnershipDelta =
                    initializerScope.ownershipDelta();
                if(result && initializerOwnershipDelta == -1) {
                    /* A same-object init result is still +1 by convention.
                     * If native code consumed the allocation's original +1,
                     * the invocation guard is now the only physical reference
                     * which can satisfy that contract. Transfer it to the
                     * result before the guard's destructor runs. Replacement
                     * and nil results keep the ordinary guard cleanup. */
                    (void)receiverGuard.relinquishIfEqual(
                        (id)(uintptr_t)result);
                } else if(initializerOwnershipDelta < -1) {
                    fprintf(stderr,
                        "LC32: initializer %s consumed %d more native "
                        "references than it retained for receiver %p\n",
                        sel_getName(selector), -initializerOwnershipDelta,
                        receiver);
                }
                quiescence.finish();
                return result;
            }
        }
        quiescence.finish();
        u64 resultBits;
        memcpy(&resultBits, &floatingResult, sizeof(resultBits));
        return resultBits;
    };

    auto invokeStruct = [&](bool invokeSuper, u64 target) {
        const LC32HostMessageInvocation invocation =
            makeHostMessageInvocation(invokeSuper, target);
        if(indirectStructReturnSize) {
            if(structLen != indirectStructReturnSize) {
                printf("LC32: invalid indirect struct return size %u for selector %s\n",
                       structLen, sel_getName(selector));
                return;
            }
            // AAPCS64 returns non-HFA aggregates larger than 16 bytes via
            // x8, including CMTime (24) and CMTimeRange (48). Copy back the
            // signature's exact size; do not infer FP layout from byte count.
            alignas(16) std::array<u8, LC32PODMaxSize> result = {};
            LC32GuestHostCallQuiescence quiescence;
            LC32InvokeHostMessageIndirect(&invocation, result.data());
            quiescence.finish();
            (void)Dynarmic_mem_1write(structPtr, structLen, (char *)result.data());
            return;
        }
        if(returnsNSRange) {
            if(structLen != sizeof(LC32HostMessageTwoU64)) {
                printf("LC32: invalid NSRange return size %u for selector %s\n",
                       structLen, sel_getName(selector));
                return;
            }
            LC32GuestHostCallQuiescence quiescence;
            const LC32HostMessageTwoU64 result =
                LC32InvokeHostMessageTwoU64(&invocation);
            quiescence.finish();
            (void)Dynarmic_mem_1write(structPtr, sizeof(result),
                (char *)&result);
            return;
        }
        switch(structLen) {
            case sizeof(LC32HostMessageTwoDoubles): {
                LC32GuestHostCallQuiescence quiescence;
                const LC32HostMessageTwoDoubles result =
                    LC32InvokeHostMessageTwoDoubles(&invocation);
                quiescence.finish();
                (void)Dynarmic_mem_1write(structPtr, sizeof(result),
                    (char *)&result);
                break;
            }
            case 3 * sizeof(double):
                // A three-double HFA such as CMAcceleration or
                // CMRotationRate returns in d0-d2. Read it through the
                // four-double trampoline and copy only the three members.
                if(returnHomogeneousFloat != 'd') {
                    printf("LC32: unsupported host struct return size %u "
                           "for selector %s\n", structLen,
                           sel_getName(selector));
                    break;
                }
                [[fallthrough]];
            case sizeof(LC32HostMessageFourDoubles): {
                LC32GuestHostCallQuiescence quiescence;
                const LC32HostMessageFourDoubles result =
                    LC32InvokeHostMessageFourDoubles(&invocation);
                quiescence.finish();
                (void)Dynarmic_mem_1write(structPtr, structLen,
                    (char *)&result);
                break;
            }
            case sizeof(LC32_SixDoubles): {
                LC32GuestHostCallQuiescence quiescence;
                const LC32_SixDoubles result =
                    LC32InvokeHostMessageSixDoubles(&invocation);
                quiescence.finish();
                (void)Dynarmic_mem_1write(structPtr, sizeof(result),
                    (char *)&result);
                break;
            }
            default:
                printf("LC32: unsupported host struct return size %u "
                       "for selector %s\n", structLen,
                       sel_getName(selector));
                break;
        }
    };

    auto finishScalarResult = [&](u64 result) -> u64 {
        if(selector == @selector(retainCount) &&
           receiverGuard.ownsReference() && result && result != UINT64_MAX) {
            /* The atomic weak promotion is an implementation-only +1 and
             * must not become visible through the public retainCount result. */
            result--;
        }
        result = finishIndirectArguments(result);

        if(plan.collectionMutation != LC32CollectionMutationKind::None &&
           receiver && !plan.isMetaClass) {
            id mutationTarget = receiver;
            id kvcLeafKey = nil;
            if(plan.resolvedSelector == @selector(setValue:forKeyPath:)) {
                id keyPathObj = (id)(uintptr_t)integerArguments[1];
                if(keyPathObj && [keyPathObj isKindOfClass:[NSString class]]) {
                    NSString *keyPath = (NSString *)keyPathObj;
                    if([keyPath rangeOfString:@"."].location != NSNotFound) {
                        NSArray<NSString *> *parts =
                            [keyPath componentsSeparatedByString:@"."];
                        id cursor = receiver;
                        bool walked = parts.count >= 2;
                        for(NSUInteger i = 0; walked && i + 1 < parts.count; ++i) {
                            if(LC32IsHostManagedObject(cursor)) {
                                if(LC32ManagedObjectNativeIsFault(cursor)) {
                                    walked = false;
                                    break;
                                }
                                NSDictionary *rels =
                                    LC32ManagedObjectNativeRelationshipsByName(
                                        cursor);
                                if(!rels || ![rels objectForKey:parts[i]]) {
                                    walked = false;
                                    break;
                                }
                                cursor = LC32ManagedObjectNativePrimitiveValueForKey(
                                    cursor, parts[i]);
                                if(!cursor) walked = false;
                                continue;
                            }
                            Class c = object_getClass(cursor);
                            if(!c || [(id)c isGuestClass] ||
                               CFGetTypeID((CFTypeRef)cursor) !=
                                   CFDictionaryGetTypeID()) {
                                walked = false;
                                break;
                            }
                            cursor = (id)CFDictionaryGetValue(
                                (CFDictionaryRef)cursor,
                                (const void *)parts[i]);
                            if(!cursor) walked = false;
                        }
                        if(walked && cursor &&
                           !LC32HostObjectIsTaggedPointer(cursor) &&
                           (LC32IsHostManagedObject(cursor) ||
                            CFGetTypeID((CFTypeRef)cursor) ==
                                CFDictionaryGetTypeID())) {
                            mutationTarget = cursor;
                            kvcLeafKey = parts.lastObject;
                        } else {
                            mutationTarget = nil;
                        }
                    }
                }
            }
            auto anchorValueCandidate = [&](id value) {
                if(!mutationTarget || !value ||
                   !LC32HostObjectIsTaggedPointer(value)) return;
                // Set/OrderedSet insertion rejects equal values when another
                // representative is already stored; verify identical membership
                // before anchoring so rejected temporaries are not retained.
                Class recvClass = object_getClass(mutationTarget);
                if(recvClass && ![(id)recvClass isGuestClass]) {
                    const CFTypeID tid = CFGetTypeID((CFTypeRef)mutationTarget);
                    if(tid == CFSetGetTypeID()) {
                        if(CFSetGetValue((CFSetRef)mutationTarget,
                                         (const void *)value) !=
                           (const void *)value) {
                            return;
                        }
                    } else if([mutationTarget isKindOfClass:[NSOrderedSet class]]) {
                        NSOrderedSet *orderedSet = (NSOrderedSet *)mutationTarget;
                        const NSUInteger idx = [orderedSet indexOfObject:value];
                        if(idx == NSNotFound ||
                           [orderedSet objectAtIndex:idx] != value) {
                            return;
                        }
                    }
                }
                LC32AnchorExistingTaggedMemberToOwner(mutationTarget, value);
            };
            auto anchorArgSlots = [&]() {
                if(!mutationTarget) return;
                if(plan.collectionArgValueMask &&
                   LC32HostCollectionRetainsValues(mutationTarget)) {
                    for(unsigned i = 0; i < 8; ++i) {
                        if(plan.collectionArgValueMask & (1u << i)) {
                            anchorValueCandidate(
                                (id)(uintptr_t)integerArguments[i]);
                        }
                    }
                }
                if(plan.collectionArgKeyMask &&
                   integerArguments[0] != 0 &&
                   LC32HostCollectionRetainsKeys(mutationTarget)) {
                    if(kvcLeafKey) {
                        LC32AnchorExistingTaggedMemberToOwner(
                            mutationTarget, kvcLeafKey);
                    } else {
                        for(unsigned i = 0; i < 8; ++i) {
                            if(plan.collectionArgKeyMask & (1u << i)) {
                                LC32AnchorExistingTaggedMemberToOwner(
                                    mutationTarget,
                                    (id)(uintptr_t)integerArguments[i]);
                            }
                        }
                    }
                }
                if(!plan.collectionArgValueMask && !plan.collectionArgKeyMask) {
                    LC32AnchorExistingTaggedMembersOfCollection(mutationTarget);
                }
            };
            switch(plan.collectionMutation) {
                case LC32CollectionMutationKind::None:
                    break;
                case LC32CollectionMutationKind::ClearAll:
                    if(mutationTarget) {
                        LC32ReconcileTaggedCollectionOwnership(
                            mutationTarget, true);
                    }
                    break;
                case LC32CollectionMutationKind::AddOnly:
                    anchorArgSlots();
                    break;
                case LC32CollectionMutationKind::AddAndReconcile:
                    anchorArgSlots();
                    if(mutationTarget) {
                        LC32ReconcileTaggedCollectionOwnership(
                            mutationTarget, false);
                    }
                    break;
                case LC32CollectionMutationKind::ReconcileOnly:
                    if(mutationTarget) {
                        LC32ReconcileTaggedCollectionOwnership(
                            mutationTarget, false);
                    }
                    break;
            }
        }

        if(result) {
            if(plan.anchorsReturnedCollection) {
                id returnedCollection = (id)(uintptr_t)result;
                if(plan.propagatesCollectionPolicy && receiver &&
                   !plan.isMetaClass) {
                    LC32CopyHostCollectionRetainingPolicy(
                        receiver, returnedCollection);
                }
                LC32AnchorExistingTaggedMembersOfCollection(returnedCollection);
            }
            if(plan.borrowedPolicy ==
                   LC32BorrowedResultPolicy::CollectionViewFactory &&
               receiver && !plan.isMetaClass) {
                id view = (id)(uintptr_t)result;
                if(view != receiver) {
                    id backingOwner = LC32RetainCollectionViewOwner(receiver);
                    LC32AssociateCollectionViewOwner(
                        view, backingOwner ?: receiver);
#if !__has_feature(objc_arc)
                    [backingOwner release];
#endif
                }
            }
            if(plan.borrowedPolicy ==
                   LC32BorrowedResultPolicy::EnumeratorFactory &&
               receiver && !plan.isMetaClass) {
                id backingOwner = LC32RetainCollectionViewOwner(receiver);
                LC32AssociateEnumeratorOwner(
                    (id)(uintptr_t)result, backingOwner ?: receiver,
                    plan.enumeratorIsForKeys);
#if !__has_feature(objc_arc)
                [backingOwner release];
#endif
            }
        }

        if(!returnGuestObject || !result) return result;

        /*
         * Convert the native +0 result while it is still protected by the
         * caller's autorelease-return convention.  -guest_self pins the
         * proxy to the native object's lifetime; any later guest retain adds
         * its own paired native ownership through the retain shim.
         */
        id objectResult = (id)result;
        if(returnsBlock) {
            /*
             * A mapped native block already owns a copied guest block. Its
             * caller uses _Block_copy/_Block_release, not NSObject's logical
             * retain/release pair, so return that mapping unchanged.
             */
            const u32 guestBlock = [objectResult guest_selfOrNull];
            if(!guestBlock) {
                fprintf(stderr,
                    "LC32: cannot bridge host-created block result from %s\n",
                    sel_getName(selector));
            }
            return guestBlock;
        }
        if(plan.borrowedPolicy == LC32BorrowedResultPolicy::CollectionMember &&
           receiver && !plan.isMetaClass) {
            return LC32HostCollectionRetainsValues(receiver)
                ? LC32GuestObjectForBorrowedTaggedMember(receiver, objectResult)
                : LC32GuestObjectForBorrowedHostResult(objectResult);
        }
        if(plan.borrowedPolicy ==
               LC32BorrowedResultPolicy::DictionaryKVCValue &&
           receiver && !plan.isMetaClass &&
           LC32HostObjectIsTaggedPointer(objectResult)) {
            // Only anchor KVC valueForKey:/valueForKeyPath: when objectResult
            // is directly stored in receiver (or in the nested dictionary at
            // the keyPath prefix), excluding computed @count/@sum operators.
            id targetDict = receiver;
            const void *leafKey = (const void *)(uintptr_t)integerArguments[0];
            if(plan.resolvedSelector == @selector(valueForKeyPath:) &&
               leafKey && [(id)leafKey isKindOfClass:[NSString class]]) {
                NSString *keyPath = (NSString *)leafKey;
                if([keyPath rangeOfString:@"."].location != NSNotFound) {
                    NSArray<NSString *> *parts =
                        [keyPath componentsSeparatedByString:@"."];
                    id cursor = receiver;
                    bool walked = parts.count >= 2;
                    for(NSUInteger i = 0; walked && i + 1 < parts.count; ++i) {
                        Class c = object_getClass(cursor);
                        if(!c || [(id)c isGuestClass] ||
                           CFGetTypeID((CFTypeRef)cursor) !=
                               CFDictionaryGetTypeID()) {
                            walked = false;
                            break;
                        }
                        cursor = (id)CFDictionaryGetValue(
                            (CFDictionaryRef)cursor,
                            (const void *)parts[i]);
                        if(!cursor) walked = false;
                    }
                    if(walked && cursor &&
                       !LC32HostObjectIsTaggedPointer(cursor)) {
                        targetDict = cursor;
                        leafKey = (const void *)parts.lastObject;
                    } else {
                        targetDict = nil;
                    }
                }
            }
            Class targetClass = targetDict ? object_getClass(targetDict) : Nil;
            if(targetClass && ![(id)targetClass isGuestClass] && leafKey &&
               LC32HostCollectionRetainsValues(targetDict) &&
               CFGetTypeID((CFTypeRef)targetDict) == CFDictionaryGetTypeID() &&
               CFDictionaryGetValue((CFDictionaryRef)targetDict, leafKey) ==
                   (const void *)objectResult) {
                return LC32GuestObjectForBorrowedTaggedMember(
                    targetDict, objectResult);
            }
        }
        if(plan.borrowedPolicy ==
               LC32BorrowedResultPolicy::ManagedObjectAttribute &&
           receiver && !plan.isMetaClass &&
           LC32HostObjectIsTaggedPointer(objectResult)) {
            return LC32GuestObjectForBorrowedTaggedMember(
                receiver, objectResult);
        }
        if(plan.borrowedPolicy ==
               LC32BorrowedResultPolicy::ManagedObjectKVCValue &&
           receiver && !plan.isMetaClass &&
           LC32HostObjectIsTaggedPointer(objectResult)) {
            id targetMO = receiver;
            id leafKey = (id)(uintptr_t)integerArguments[0];
            if(plan.resolvedSelector == @selector(valueForKeyPath:) &&
               leafKey && [leafKey isKindOfClass:[NSString class]]) {
                NSString *keyPath = (NSString *)leafKey;
                if([keyPath rangeOfString:@"."].location != NSNotFound) {
                    NSArray<NSString *> *parts =
                        [keyPath componentsSeparatedByString:@"."];
                    id cursor = receiver;
                    bool walked = parts.count >= 2;
                    for(NSUInteger i = 0; walked && i + 1 < parts.count; ++i) {
                        if(!LC32IsHostManagedObject(cursor) ||
                           LC32ManagedObjectNativeIsFault(cursor)) {
                            walked = false;
                            break;
                        }
                        NSDictionary *rels =
                            LC32ManagedObjectNativeRelationshipsByName(cursor);
                        if(!rels || ![rels objectForKey:parts[i]]) {
                            walked = false;
                            break;
                        }
                        cursor = LC32ManagedObjectNativePrimitiveValueForKey(
                            cursor, parts[i]);
                        if(!cursor) walked = false;
                    }
                    if(walked && LC32IsHostManagedObject(cursor)) {
                        targetMO = cursor;
                        leafKey = parts.lastObject;
                    } else {
                        targetMO = nil;
                    }
                }
            }
            if(targetMO && leafKey &&
               [leafKey isKindOfClass:[NSString class]] &&
               !LC32ManagedObjectNativeIsFault(targetMO)) {
                NSDictionary *attrs =
                    LC32ManagedObjectNativeAttributesByName(targetMO);
                if(attrs && [attrs objectForKey:leafKey] &&
                   LC32ManagedObjectNativePrimitiveValueForKey(
                       targetMO, leafKey) == objectResult) {
                    return LC32GuestObjectForBorrowedTaggedMember(
                        targetMO, objectResult);
                }
            }
        }
        if(plan.borrowedPolicy == LC32BorrowedResultPolicy::EnumeratorMember &&
           receiver && !plan.isMetaClass) {
            bool forKeys = false;
            id enumOwner = LC32RetainEnumeratorOwner(receiver, &forKeys);
            if(enumOwner) {
                const bool retains = forKeys
                    ? LC32HostCollectionRetainsKeys(enumOwner)
                    : LC32HostCollectionRetainsValues(enumOwner);
                const u32 guestObject = retains
                    ? LC32GuestObjectForBorrowedTaggedMember(
                          enumOwner, objectResult)
                    : LC32GuestObjectForBorrowedHostResult(objectResult);
#if !__has_feature(objc_arc)
                [enumOwner release];
#endif
                return guestObject;
            }
        }
        return LC32GuestObjectForBorrowedHostResult(objectResult);
    };

    // If we're calling from guest within a guest subclass, call super
    if(invokeSuper) {
        struct objc_super superInfo = {
            (id)host_self,
            dispatchClass
        };
        if(structPtr) {
            invokeStruct(true, (u64)&superInfo);
            return finishIndirectArguments(0);
        } else {
            return finishScalarResult(
                invokeScalar(true, (u64)&superInfo));
        }
    } else {
        if(structPtr) {
            invokeStruct(false, host_self);
            return finishIndirectArguments(0);
        } else {
            return finishScalarResult(
                invokeScalar(false, host_self));
        }
    }
}

void LC32SetInvokeGuestFuncPtr(u32 dlsymFunc, u32 invokeFunc) {
    sharedHandle.guest_dlsym = dlsymFunc;
    sharedHandle.guest_LC32InvokeGuestC = invokeFunc;
    LC32InstallGuestMainQueueSource();
}

#pragma mark Host -> Guest functions

static u32 LC32CachedGuestSymbol(std::atomic<u32> &cache,
                                 const char *name) {
    u32 value = cache.load(std::memory_order_acquire);
    if(value) return value;
    const u32 resolved = guest_dlsym(name);
    if(!resolved) return 0;
    if(cache.compare_exchange_strong(value, resolved,
            std::memory_order_release, std::memory_order_acquire))
        return resolved;
    return value;
}

static u32 LC32CachedGuestSelector(std::atomic<u32> &cache,
                                   const char *name) {
    u32 value = cache.load(std::memory_order_acquire);
    if(value) return value;
    const u32 resolved = guest_sel_registerName(name);
    if(!resolved) return 0;
    if(cache.compare_exchange_strong(value, resolved,
            std::memory_order_release, std::memory_order_acquire))
        return resolved;
    return value;
}

static thread_local u32 LC32GuestCallbackNesting = 0;
/* Guest SP at the start of the innermost host -> guest callback on this
 * thread, or 0 for the thread's outermost guest run. Guest frames older than
 * this callback live at or above it, behind native frames that a guest
 * longjmp cannot unwind. */
static thread_local u32 LC32GuestCallbackEntrySP = 0;

u32 LC32GuestCallbackDepth(void) {
    return LC32GuestCallbackNesting;
}

#pragma mark Native exceptions -> guest @catch

/* armv7 guests use SjLj exceptions. libunwind keeps the innermost registered
 * _Unwind_FunctionContext in pthread TSD slot 18 (__PTK_LIBC_DYLD_Unwind_SjLj_Key),
 * i.e. at (TPIDRURO & ~3) + 0x48 in the iOS 10 libunwind. */
static constexpr u32 LC32GuestSjLjTSDOffset = 18 * sizeof(u32);

/* True when the innermost guest @try/@catch (or cleanup) context was
 * registered by a guest frame that is still live and belongs to the current
 * callback level, so a guest throw resumes without crossing native frames. */
static bool LC32GuestHasCurrentLevelSjLjContext(void) {
    if(threadHandle.jit == nullptr || threadHandle.cb == nullptr) return false;
    const std::shared_ptr<DynarmicCP15> &cp15 =
        DynarmicCallbacks32CP15(threadHandle.cb);
    if(!cp15) return false;
    const u32 tsd = cp15->uro & ~3u;
    if(!tsd) return false;
    const u32 context = Dynarmic_current_user_callbacks()->MemoryRead32(
        tsd + LC32GuestSjLjTSDOffset);
    const u32 sp = threadHandle.jit->Regs()[Reg::SP];
    if(!context || context < sp) return false;
    const u32 entrySP = LC32GuestCallbackEntrySP;
    return entrySP == 0 || context < entrySP;
}

u64 LC32InvokeHostSelectorFromGuest(u64 host_self, u64 host_cmd,
                                    u64 va_args, u32 *guestException) {
    *guestException = 0;
    @try {
        return LC32InvokeHostSelector(host_self, host_cmd, va_args);
    } @catch(NSException *exception) {
        /*
         * Old games rely on catching Foundation exceptions, for example
         * Grabatron's -[NSMutableArray addObject:nil] inside @try. A native
         * throw cannot reach a guest @catch, so hand a guest proxy of the
         * exception to the guest's own objc_exception_throw instead. Keep the
         * previous native behavior when no guest handler can safely receive
         * it.
         */
        if(LC32IsGuestCrashException(exception) ||
                !LC32GuestHasCurrentLevelSjLjContext()) {
            @throw;
        }
        static std::atomic<u32> guestThrowFunction{0};
        const u32 throwFunction = LC32CachedGuestSymbol(
            guestThrowFunction, "objc_exception_throw");
        if(!throwFunction) {
            @throw;
        }
        // On failure the conversion consumes the +1 itself.
        const u32 guestObject = LC32GuestObjectForOwnedHostObject(
            (CFTypeRef)[exception retain]);
        if(!guestObject) {
            @throw;
        }
        fprintf(stderr,
            "LC32: forwarding native %s to guest @catch: %s\n",
            exception.name.UTF8String ?: "NSException",
            exception.reason.UTF8String ?: "(no reason)");
        *guestException = guestObject;
        return throwFunction;
    }
}

u64 LC32InvokeGuestC(u32 pc, bool ret64, int argc, u32 *args) {
    if(threadHandle.jit == nullptr || threadHandle.cb == nullptr) {
        fprintf(stderr,
            "LC32: refusing guest callback on an unregistered host thread "
            "(pc=0x%x)\n", pc);
        return 0;
    }
    struct CallbackScope {
        CallbackScope() { ++LC32GuestCallbackNesting; }
        ~CallbackScope() { --LC32GuestCallbackNesting; }
    } callbackScope;
    std::array<std::uint32_t, 16> &regs = threadHandle.jit->Regs();
    struct context32 ctx;
    Dynarmic_context_1save(&ctx);

    // TODO: optimize this
    // first 4 arguments go to r0-r3
    for(int i = 0; i < MIN(argc, 4); i++) {
        regs[i] = args[i];
    }
    // Subsequent arguments go to the stack. Keep the AAPCS32 public-call
    // boundary eight-byte aligned while leaving args[4] at [sp].
    const int stackArgumentCount = argc > 4 ? argc - 4 : 0;
    if(stackArgumentCount & 1) {
        regs[Reg::SP] -= sizeof(u32);
        Dynarmic_current_user_callbacks()->MemoryWrite32(regs[Reg::SP], 0);
    }
    for(int i = argc-1; i >= 4; i--) {
        Dynarmic_current_user_callbacks()->MemoryWrite32(regs[Reg::SP] -= sizeof(u32), args[i]);
    }
    regs[12] = pc;
    struct CallbackEntrySPScope {
        explicit CallbackEntrySPScope(u32 sp)
            : previous(LC32GuestCallbackEntrySP) {
            LC32GuestCallbackEntrySP = sp;
        }
        ~CallbackEntrySPScope() { LC32GuestCallbackEntrySP = previous; }
        u32 previous;
    } callbackEntrySPScope(regs[Reg::SP]);
    Dynarmic::HaltReason reason =
        Dynarmic_emu_1start(sharedHandle.guest_LC32InvokeGuestC);
    bool callbackSteppedOut = false;
    bool debuggerSessionEnded = false;
    bool debuggerTargetExited = false;
    if(!Dynarmic::Has(reason, LC32HaltReasonRetFromGuest) &&
            !Dynarmic::Has(reason, LC32HaltReasonExit) &&
            LC32DebuggerActive() &&
            Dynarmic_debugger_begin_main_callback_stop(reason)) {
        /*
         * The outer gdbstub target callback is below UIApplicationMain on
         * this same host stack, so it cannot publish this stop itself.  Pump
         * the existing reader/packet queue re-entrantly while preserving the
         * callback register file and native call stack.
         */
        const gdbstub_run_reason_t nestedReason =
            gdbstub_run_nested_stop(
                &sharedHandle.gdbstub,
                (void *)&sharedHandle);
        callbackSteppedOut =
            nestedReason ==
                GDBSTUB_RUN_REASON_CALLBACK_STEPPED_OUT;
        if(nestedReason ==
                GDBSTUB_RUN_REASON_CALLBACK_RETURNED ||
                callbackSteppedOut) {
            reason = LC32HaltReasonRetFromGuest;
        } else if(nestedReason ==
                GDBSTUB_RUN_REASON_TARGET_EXITED) {
            reason = LC32HaltReasonExit;
            debuggerTargetExited = true;
        } else {
            /*
             * D, EOF, and protocol failure all abandon this stopped session.
             * Restore physical BKPTs before releasing all-stop, then finish
             * the preserved callback through its real guest return boundary.
             */
            if(!Dynarmic_debugger_remove_all_breakpoints()) {
                fprintf(stderr,
                    "LC32: cannot leave nested debugger stop: "
                    "one or more guest breakpoints could not be restored\n");
                fflush(stderr);
                abort();
            }
            Dynarmic_emu_1set_1debugger_1enabled(false);
            reason = Dynarmic_emu_1resume();
            if(!Dynarmic::Has(
                    reason, LC32HaltReasonRetFromGuest) &&
                    !Dynarmic::Has(
                        reason, LC32HaltReasonExit)) {
                fprintf(stderr,
                    "LC32: detached guest callback could not unwind: "
                    "entry=0x%08x reason=0x%08x pc=0x%08x\n",
                    pc, static_cast<unsigned>(reason),
                    regs[Reg::PC]);
                fflush(stderr);
                abort();
            }
            debuggerSessionEnded = true;
        }
        Dynarmic_debugger_end_main_callback_stop();
    }
    if(!Dynarmic::Has(reason, LC32HaltReasonRetFromGuest) &&
            !Dynarmic::Has(reason, LC32HaltReasonExit)) {
        fprintf(stderr,
            "LC32: guest callback stopped unexpectedly: entry=0x%08x "
            "reason=0x%08x pc=0x%08x lr=0x%08x sp=0x%08x "
            "cpsr=0x%08x\n",
            pc, static_cast<unsigned>(reason),
            regs[Reg::PC], regs[Reg::LR], regs[Reg::SP],
            threadHandle.jit->Cpsr());
        fflush(stderr);
    }
    /* An inferior exit has no callback return value.  Restore the saved
     * register owner only to unwind the native bridge stack; never sample
     * the partially terminated callback's r0/r1 as a fabricated result. */
    u64 result = 0;
    if(!debuggerTargetExited) {
        result = (u64)regs[0];
        if(ret64) result |= (u64)regs[1] << 32;
    }

    Dynarmic_context_1restore(&ctx);
    if(callbackSteppedOut && LC32DebuggerActive()) {
        /* The single-step crossed the callback's private return sentinel.
         * Stop only after exposing the restored outer guest context; the
         * suspended outer protocol frame will publish that stop reply. */
        Dynarmic_debugger_request_main_callback_step_out();
    }
    if(debuggerSessionEnded || debuggerTargetExited) {
        /* Wake the enclosing host run loop and plant a private outer-JIT
         * boundary so the original protocol frame can consume the nested
         * terminal marker without creating another socket reader. */
        Dynarmic_debugger_request_main_session_unwind();
    }
    return result;
}

static inline bool LC32HostValueIsGuestToken(u64 value) {
    return value != 0 && value == (u64)(u32)value;
}

u32 LC32HostToGuestArgument(char *type, u64 value) {
    while(*type && strchr("rnNoORVA", *type)) type++;
    switch(*type) {
        case 'B': // bool
        case 'C':
        case 'S':
        case 'I':
        case 'L':
        case 'Q':
        case 'c':
        case 's':
        case 'i':
        case 'l':
        case 'q':
            return (u32)value;
        case 'd':
            return (float)(CGFloat)value;
        case '@': // id
        case '#': // Class
            /*
             * Guest code sometimes declares an opaque legacy context token
             * as id: Adobe AIR 16's -rotationDidStop:finished:context: is
             * "v20@0:4@8@12@16" while it hands a raw guest pointer to
             * +beginAnimations:context: (void *). UIKit returns that token
             * unchanged. No ARM64 host object or tagged pointer lies below
             * 4 GiB (__PAGEZERO), so a non-nil value that fits in 32 bits
             * can only be a guest token: give it back as is instead of
             * messaging it (SIGSEGV in the simulator, a rotation that
             * never finishes on device).
             */
            if(LC32HostValueIsGuestToken(value)) return (u32)value;
            return [(id)value guest_self];
        case ':': { // SEL
            SEL selector = (SEL)value;
            return selector
                ? guest_sel_registerName(sel_getName(selector))
                : 0;
        }
        case '^':
            /*
             * Legacy Cocoa callbacks and guest-targeted NSInvocations (e.g.
             * ASIHTTPRequest passing SEL * / id * / void *) pass 32-bit guest
             * addresses zero-extended through host pointer slots. No ARM64
             * host pointer lies below 4 GiB (__PAGEZERO), so values that still
             * fit in 32 bits can safely make the return trip without exposing
             * or dereferencing host memory. Reject a real ARM64 pointer
             * instead of silently truncating it.
             */
            if(value == (u64)(u32)value) {
                return (u32)value;
            }
            /*
             * NSZone is an obsolete allocator hint.  A native zone pointer
             * cannot be exposed to the 32-bit address space, and Cocoa
             * treats a null zone as the default zone.  This is used by
             * copyWithZone: while native collections copy guest-backed
             * objects.
             */
            if(!strncmp(type, "^{_NSZone=",
                        sizeof("^{_NSZone=") - 1) ||
               !strncmp(type, "^{NSZone=",
                        sizeof("^{NSZone=") - 1)) {
                return 0;
            }
            [[fallthrough]];
        default:
            printf("LC32HostToGuestArgument: unhandled type %s\n", type);
            abort();
    }
}

static float LC32GuestFloatReturn(u64 value) {
    const u32 bits = (u32)value;
    float result;
    memcpy(&result, &bits, sizeof(result));
    return result;
}

static double LC32GuestDoubleReturn(u64 value) {
    double result;
    memcpy(&result, &value, sizeof(result));
    return result;
}

u64 LC32GuestToHostReturnType(char *type, u64 value) {
    while(*type && strchr("rnNoORVA", *type)) type++;
    switch(*type) {
        case 'B': // bool
        case 'C':
        case 'I':
        case 'L':
        case 'S':
        case 'b':
        case 'c':
        case 'i':
        case 'l':
        case 's':
            return (u64)(u32)value;
        case 'Q':
        case 'q':
            return value;
        case 'v':
            return 0;
        case ':':
            return value ? LC32GetHostSelector((u32)value) : 0;
        case 'f': {
            const double hostValue = LC32GuestFloatReturn(value);
            u64 result;
            memcpy(&result, &hostValue, sizeof(result));
            return result;
        }
        case 'd': {
            const double hostValue = LC32GuestDoubleReturn(value);
            u64 result;
            memcpy(&result, &hostValue, sizeof(result));
            return result;
        }
        case '@': // id
        case '#': {// Class
            // don't call LC32GetHostObject here! the guest stores host pointer
            static std::atomic<u32> guestPtr{0};
            const u32 selector = LC32CachedGuestSelector(
                guestPtr, "host_self");
            u32 args[] = {(u32)value, selector};
            return guest_objc_msgSend(sizeof(args)/sizeof(*args), args);
        }
        default:
            printf("LC32GuestToHostReturnType: unhandled type %s\n", type);
            abort();
    }
}

static u64 LC32InvokeGuestSelectorWordsRaw(id self, SEL _cmd,
                                           const u32 *argumentWords,
                                           size_t argumentWordCount) {
    assert(argumentWordCount <= 18);

    u32 guest_args[20];
    size_t guest_argc = 0;
    guest_args[guest_argc++] = (u32)(u64)[self guest_self];
    guest_args[guest_argc++] = guest_sel_registerName(sel_getName(_cmd));
    for(size_t index = 0; index < argumentWordCount; index++) {
        guest_args[guest_argc++] = argumentWords[index];
    }

    return guest_objc_msgSend((int)guest_argc, guest_args);
}

static void LC32InvokeGuestSelectorFloatingArgumentBits(
        id self, SEL selector, u64 bits, bool guestDouble) {
    LC32TraceGuestMethodCallback(self, selector);
    if(Dynarmic_guest_thread_is_registered()) {
        // self/_cmd occupy r0/r1, so either a float in r2 or an aligned
        // double in r2/r3 can be passed directly in ARM32 argument words.
        const u32 words[] = {(u32)bits, (u32)(bits >> 32)};
        (void)LC32InvokeGuestSelectorWordsRaw(
            self, selector, words, guestDouble ? 2 : 1);
        return;
    }

    // Native download/KVC callbacks can arrive on a thread with no guest
    // register owner. Preserve the scalar's bits in the existing synchronous
    // selector executor rather than trying to enter the emulator here.
    LC32GuestBlockCallbackDescriptor callback = {};
    callback.kind = LC32GuestBlockCallbackKindSelector;
    callback.guestBlock = [self guest_selfOrNull];
    callback.guestInvoke = LC32LookupGuestSelectorMapping(selector);
    callback.resultKind = LC32GuestBlockValueVoid;
    callback.argumentCount = 1;
    callback.arguments[0].kind = guestDouble
        ? LC32GuestBlockValueUnsigned64 : LC32GuestBlockValueUnsigned32;
    callback.arguments[0].value = bits;

    id retainedReceiver = objc_retain(self);
    const bool submitted =
        Dynarmic_submit_guest_selector_callback(&callback);
    objc_release(retainedReceiver);
    if(!submitted) {
        fprintf(stderr,
            "LC32: cannot relay foreign-thread floating guest callback "
            "%c[%s %s]\n", object_isClass(self) ? '+' : '-',
            self ? class_getName(object_getClass(self)) : "(null)",
            selector ? sel_getName(selector) : "(null)");
    }
}

// The native scalar arrives in s0/d0, independently of x2-x7. Typed IMPs
// capture it before constructing the guest's soft-float argument words.
// CGFloat overrides may also need narrowing/widening between the two ABIs.
template<typename GuestFloat, typename HostFloat>
static void LC32InvokeGuestSelectorFloatingArgument(
        id self, SEL selector, HostFloat value) {
    const GuestFloat guestValue = static_cast<GuestFloat>(value);
    u64 bits = 0;
    memcpy(&bits, &guestValue, sizeof(guestValue));
    LC32InvokeGuestSelectorFloatingArgumentBits(
        self, selector, bits, sizeof(GuestFloat) == sizeof(double));
}

static u64 LC32InvokeGuestSelectorWords(id self, SEL _cmd,
                                        const u32 *argumentWords,
                                        size_t argumentWordCount) {
    const u64 guest_result = LC32InvokeGuestSelectorWordsRaw(
        self, _cmd, argumentWords, argumentWordCount);
    Method method = object_isClass(self)
        ? class_getClassMethod(self, _cmd)
        : class_getInstanceMethod((Class)[self class], _cmd);
    char *returnType = method_copyReturnType(method);
    const u64 host_result = LC32GuestToHostReturnType(returnType, guest_result);
    free(returnType);
    return host_result;
}

static u32 LC32GuestMalloc(u32 size) {
    static std::atomic<u32> cache{0};
    const u32 guestMalloc = LC32CachedGuestSymbol(cache, "malloc");
    if(!guestMalloc) return 0;
    u32 args[] = {size};
    return (u32)LC32InvokeGuestC(
        guestMalloc, false, sizeof(args) / sizeof(*args), args);
}

static bool LC32InputStreamReadSignatureMatches(
        const char *types, bool hostABI) {
    if(!types) return false;
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    if(!signature || signature.numberOfArguments != 4) return false;
    auto unqualified = [](const char *type) {
        while(type && *type && strchr("rnNoORVA", *type)) type++;
        return type;
    };
    const char *result = unqualified(signature.methodReturnType);
    const char *buffer = unqualified(
        [signature getArgumentTypeAtIndex:2]);
    const char *length = unqualified(
        [signature getArgumentTypeAtIndex:3]);
    const bool integerTypes = hostABI
        ? result && !strcmp(result, "q") && length && !strcmp(length, "Q")
        : result && (!strcmp(result, "i") || !strcmp(result, "l")) &&
            length && (!strcmp(length, "I") || !strcmp(length, "L"));
    // Older stream subclasses declare char * instead of uint8_t *. Both
    // are binary output buffers here, never NUL-terminated input strings.
    return integerTypes && buffer &&
        (!strcmp(buffer, "*") || !strcmp(buffer, "^c") ||
         !strcmp(buffer, "^C"));
}

static NSInteger LC32InvokeGuestSelectorInputStreamRead(
        id self, SEL selector, uint8_t *hostBuffer, NSUInteger maxLength) {
    LC32TraceGuestMethodCallback(self, selector);
    constexpr NSUInteger maximumBridgeBytes = 64u * 1024u * 1024u;
    if(maxLength > maximumBridgeBytes || maxLength > INT32_MAX ||
            (maxLength && !hostBuffer)) {
        errno = maxLength > maximumBridgeBytes || maxLength > INT32_MAX
            ? EOVERFLOW : EINVAL;
        return -1;
    }
    if(!Dynarmic_guest_thread_is_registered()) {
        // The existing selector executor only supports void results. Do not
        // fabricate EOF or expose this native output pointer to guest code.
        fprintf(stderr,
            "LC32: foreign-thread stream read callback is unsupported "
            "(-[%s %s])\n", class_getName(object_getClass(self)),
            sel_getName(selector));
        errno = ENOTSUP;
        return -1;
    }

    // Retain non-null pointer identity even for a zero-length request.
    const u32 allocationBytes = maxLength ? (u32)maxLength :
        (hostBuffer ? 1u : 0u);
    std::vector<char> staging;
    try {
        staging.resize(allocationBytes, 0);
    } catch(const std::bad_alloc &) {
        errno = ENOMEM;
        return -1;
    }
    const u32 guestBuffer = allocationBytes
        ? LC32GuestMalloc(allocationBytes) : 0;
    if(allocationBytes && !guestBuffer) {
        errno = ENOMEM;
        return -1;
    }
    struct GuestBufferCleanup {
        u32 address;
        ~GuestBufferCleanup() {
            if(address) {
                const int savedError = errno;
                guest_free(address);
                errno = savedError;
            }
        }
    } cleanup{guestBuffer};
    const auto finish = [&](NSInteger result, int error) {
        if(error) errno = error;
        return result;
    };
    if(allocationBytes && Dynarmic_mem_1write(
            guestBuffer, allocationBytes, staging.data()) != 0) {
        return finish(-1, EFAULT);
    }

    const u32 words[] = {guestBuffer, (u32)maxLength};
    const int32_t result = (int32_t)(u32)LC32InvokeGuestSelectorWordsRaw(
        self, selector, words, sizeof(words) / sizeof(*words));
    if(result < -1 || (result >= 0 && (u32)result > maxLength)) {
        fprintf(stderr,
            "LC32: guest stream read returned invalid byte count %d "
            "for capacity %llu\n", result, (unsigned long long)maxLength);
        return finish(-1, EIO);
    }
    if(result > 0) {
        if(Dynarmic_mem_1read(guestBuffer, (u32)result,
                staging.data()) != 0) return finish(-1, EFAULT);
        memcpy(hostBuffer, staging.data(), (size_t)result);
    }
    // NSInteger is signed 64-bit on the host, signed 32-bit in the guest.
    // Copy only successfully returned bytes; preserve the caller's tail and
    // leave its entire buffer untouched for EOF or the -1 error result.
    return finish((NSInteger)result, 0);
}

/*
 * NSFastEnumerationState is eight pointer-sized words on both platforms, but
 * those words are 32 bits in the ARM guest and 64 bits in the host.  A native
 * collection can therefore call a dynamically mirrored guest implementation
 * only after both the state and its object buffer have been staged in guest
 * memory.
 *
 * Keep the exact guest state in the host state's opaque extra[] storage.  A
 * fresh guest allocation is used for each synchronous batch, avoiding a guest
 * allocation leak when a native caller leaves a for-in loop early.  Batches
 * are deliberately limited to one object: the guest mutation word can then
 * be checked between every object even though its address is not meaningful
 * to the host runtime.
 */
struct LC32GuestFastEnumerationState32 {
    u32 state;
    u32 itemsPtr;
    u32 mutationsPtr;
    u32 extra[5];
};

struct LC32StoredFastEnumerationState {
    LC32GuestFastEnumerationState32 guest;
    u32 previousGuestBuffer;
    u32 mutationValue;
};

static_assert(sizeof(LC32GuestFastEnumerationState32) == 32);
static_assert(sizeof(LC32StoredFastEnumerationState) ==
              sizeof(((NSFastEnumerationState *)nullptr)->extra));

static NSUInteger LC32InvokeGuestSelectorFastEnumeration(
        id self, SEL _cmd, NSFastEnumerationState *hostState,
        id __unsafe_unretained hostObjects[], NSUInteger hostCount) {
    if(!hostState || !hostObjects || hostCount == 0) return 0;

    LC32StoredFastEnumerationState stored = {};
    const bool continuing = hostState->state != 0;
    if(continuing) {
        memcpy(&stored, hostState->extra, sizeof(stored));
        if(stored.guest.mutationsPtr) {
            u32 currentMutation = 0;
            bool mutationRead = false;
            const u32 previousGuestState =
                stored.previousGuestBuffer >=
                        sizeof(LC32GuestFastEnumerationState32)
                    ? stored.previousGuestBuffer -
                        sizeof(LC32GuestFastEnumerationState32)
                    : 0;
            if(previousGuestState &&
                    stored.guest.mutationsPtr >= previousGuestState &&
                    stored.guest.mutationsPtr <=
                        previousGuestState + sizeof(stored.guest) -
                            sizeof(currentMutation)) {
                const u32 offset =
                    stored.guest.mutationsPtr - previousGuestState;
                memcpy(&currentMutation,
                    reinterpret_cast<const char *>(&stored.guest) + offset,
                    sizeof(currentMutation));
                mutationRead = true;
            } else {
                mutationRead = Dynarmic_mem_1read(
                    stored.guest.mutationsPtr, sizeof(currentMutation),
                    reinterpret_cast<char *>(&currentMutation)) == 0;
            }
            if(!mutationRead) {
                fprintf(stderr,
                    "LC32: cannot read guest mutation state for selector "
                    "%s at 0x%08x\n",
                    sel_getName(_cmd), stored.guest.mutationsPtr);
                abort();
            }
            if(currentMutation != stored.mutationValue) {
                objc_enumerationMutation(self);
            }
        }
    }

    constexpr u32 guestObjectBytes = sizeof(u32);
    constexpr u32 guestAllocationBytes =
        sizeof(LC32GuestFastEnumerationState32) + guestObjectBytes;
    const u32 guestAllocation = LC32GuestMalloc(guestAllocationBytes);
    if(!guestAllocation) {
        fprintf(stderr,
            "LC32: could not allocate guest fast-enumeration staging for "
            "selector %s\n", sel_getName(_cmd));
        abort();
    }
    const u32 guestBuffer =
        guestAllocation + sizeof(LC32GuestFastEnumerationState32);

    /* Rebase pointers which the implementation retained into the preceding
     * caller-owned staging block. Pointers into the collection's own storage
     * are preserved unchanged. */
    if(continuing && stored.previousGuestBuffer >=
            sizeof(LC32GuestFastEnumerationState32)) {
        const u32 previousGuestAllocation =
            stored.previousGuestBuffer -
                sizeof(LC32GuestFastEnumerationState32);
        const u32 previousGuestAllocationEnd =
            previousGuestAllocation + guestAllocationBytes;
        auto rebaseStagingPointer = [&](u32 pointer) -> u32 {
            if(pointer < previousGuestAllocation ||
                    pointer >= previousGuestAllocationEnd) {
                return pointer;
            }
            return guestAllocation +
                (pointer - previousGuestAllocation);
        };
        stored.guest.itemsPtr =
            rebaseStagingPointer(stored.guest.itemsPtr);
        stored.guest.mutationsPtr =
            rebaseStagingPointer(stored.guest.mutationsPtr);
    }

    u32 zero = 0;
    bool stagingWritten = Dynarmic_mem_1write(
        guestAllocation, sizeof(stored.guest),
        reinterpret_cast<char *>(&stored.guest)) == 0;
    stagingWritten = stagingWritten && Dynarmic_mem_1write(
        guestBuffer, sizeof(zero), reinterpret_cast<char *>(&zero)) == 0;
    if(!stagingWritten) {
        guest_free(guestAllocation);
        fprintf(stderr,
            "LC32: could not initialize guest fast-enumeration staging for "
            "selector %s\n", sel_getName(_cmd));
        abort();
    }

    const u32 words[] = {guestAllocation, guestBuffer, 1};
    const u32 result = (u32)LC32InvokeGuestSelectorWordsRaw(
        self, _cmd, words, sizeof(words) / sizeof(*words));

    LC32GuestFastEnumerationState32 updatedGuestState = {};
    bool stateRead = Dynarmic_mem_1read(
        guestAllocation, sizeof(updatedGuestState),
        reinterpret_cast<char *>(&updatedGuestState)) == 0;
    u32 guestObject = 0;
    if(stateRead && result != 0 && updatedGuestState.itemsPtr != 0) {
        stateRead = Dynarmic_mem_1read(
            updatedGuestState.itemsPtr, sizeof(guestObject),
            reinterpret_cast<char *>(&guestObject)) == 0;
    }

    u32 updatedMutation = stored.mutationValue;
    if(stateRead && updatedGuestState.mutationsPtr != 0) {
        stateRead = Dynarmic_mem_1read(
            updatedGuestState.mutationsPtr, sizeof(updatedMutation),
            reinterpret_cast<char *>(&updatedMutation)) == 0;
    }
    const bool mutationChanged = stateRead && continuing &&
        updatedGuestState.mutationsPtr != 0 &&
        updatedMutation != stored.mutationValue;
    guest_free(guestAllocation);

    if(!stateRead || result > 1 || (result != 0 && guestObject == 0)) {
        fprintf(stderr,
            "LC32: invalid guest fast-enumeration result for selector %s "
            "(count=%u, items=0x%08x, mutation=0x%08x)\n",
            sel_getName(_cmd), result, updatedGuestState.itemsPtr,
            updatedGuestState.mutationsPtr);
        abort();
    }
    if(mutationChanged) objc_enumerationMutation(self);

    stored.guest = updatedGuestState;
    stored.previousGuestBuffer = guestBuffer;
    stored.mutationValue = updatedMutation;
    memcpy(hostState->extra, &stored, sizeof(stored));

    static unsigned long stableHostMutationSentinel = 0;
    hostState->state = updatedGuestState.state
        ? (NSUInteger)updatedGuestState.state : (NSUInteger)1;
    hostState->itemsPtr = hostObjects;
    hostState->mutationsPtr = &stableHostMutationSentinel;

    if(result != 0) {
        hostObjects[0] = (id)LC32GuestToHostReturnType(
            const_cast<char *>("@"), guestObject);
    }
    return result;
}

static bool LC32FastEnumerationSignatureMatches(const char *types) {
    if(!types) return false;
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    if(!signature || signature.numberOfArguments != 5) return false;

    auto unqualified = [](const char *type) -> const char * {
        while(type && *type && strchr("rnNoORVA", *type)) type++;
        return type;
    };
    const char *returnType = unqualified(signature.methodReturnType);
    const char *stateType = unqualified(
        [signature getArgumentTypeAtIndex:2]);
    const char *objectsType = unqualified(
        [signature getArgumentTypeAtIndex:3]);
    const char *countType = unqualified(
        [signature getArgumentTypeAtIndex:4]);
    return returnType && strchr("ILQ", returnType[0]) &&
        stateType && stateType[0] == '^' && stateType[1] == '{' &&
        objectsType && objectsType[0] == '^' && objectsType[1] == '@' &&
        countType && strchr("ILQ", countType[0]);
}

static bool LC32RangeTypeHasFields(const char *type, char fieldType) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type ||
       (strncmp(type, "{_NSRange=", sizeof("{_NSRange=") - 1) &&
        strncmp(type, "{NSRange=", sizeof("{NSRange=") - 1))) {
        return false;
    }
    const char *fields = strchr(type, '=');
    return fields && fields[1] == fieldType && fields[2] == fieldType &&
        fields[3] == '}' && fields[4] == '\0';
}

static bool LC32UniCharRangeSignatureMatches(const char *types,
                                             char rangeFieldType) {
    if(!types) return false;
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    const char *returnType = signature.methodReturnType;
    while(returnType && *returnType && strchr("rnNoORVA", *returnType))
        returnType++;
    const char *charactersType = signature.numberOfArguments > 2
        ? [signature getArgumentTypeAtIndex:2] : nullptr;
    while(charactersType && *charactersType &&
          strchr("rnNoORVA", *charactersType)) charactersType++;
    if(!signature || signature.numberOfArguments != 4 ||
       !returnType || strcmp(returnType, "v") ||
       !charactersType || strcmp(charactersType, "^S")) {
        return false;
    }
    return LC32RangeTypeHasFields(
        [signature getArgumentTypeAtIndex:3], rangeFieldType);
}

static bool LC32ObjectRangeSignatureMatches(const char *types,
                                            char rangeFieldType) {
    if(!types) return false;
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    if(!signature || signature.numberOfArguments != 4) return false;

    auto unqualified = [](const char *type) -> const char * {
        while(type && *type && strchr("rnNoORVA", *type)) type++;
        return type;
    };
    const char *returnType = unqualified(signature.methodReturnType);
    const char *objectsType = unqualified(
        [signature getArgumentTypeAtIndex:2]);
    return returnType && !strcmp(returnType, "v") &&
        objectsType && !strcmp(objectsType, "^@") &&
        LC32RangeTypeHasFields(
            [signature getArgumentTypeAtIndex:3], rangeFieldType);
}

/*
 * NSArray's primitive -getObjects:range: writes native object pointers into
 * caller-owned ARM64 storage.  A mirrored guest collection instead expects
 * an array of 32-bit guest object addresses.  Stage that array synchronously
 * in guest memory, then convert each borrowed element back into the native
 * caller's unsafe-unretained output buffer.
 */
static void LC32InvokeGuestSelectorObjectRange(
        id self, SEL _cmd, id __unsafe_unretained hostObjects[],
        NSRange range) {
    constexpr NSUInteger kMaximumObjectBridgeBytes =
        64u * 1024u * 1024u;
    if(range.location > UINT32_MAX ||
       range.length > UINT32_MAX / sizeof(u32) ||
       range.location > UINT32_MAX - range.length ||
       range.length * sizeof(u32) > kMaximumObjectBridgeBytes ||
       (range.length && !hostObjects)) {
        fprintf(stderr,
            "LC32: invalid host object range for selector %s "
            "(location=%llu, length=%llu, output=%p)\n",
            sel_getName(_cmd), (unsigned long long)range.location,
            (unsigned long long)range.length, hostObjects);
        abort();
    }

    const u32 objectCount = (u32)range.length;
    const u32 byteCount = objectCount * sizeof(u32);
    /* Preserve non-null pointer identity for valid zero-length ranges. Some
     * guest collection primitives validate pointer/range consistency even
     * though they do not dereference the output in that case. */
    const u32 allocationBytes = byteCount
        ? byteCount : (hostObjects ? (u32)sizeof(u32) : 0);
    const u32 guestObjects = allocationBytes
        ? LC32GuestMalloc(allocationBytes) : 0;
    if(allocationBytes && !guestObjects) {
        fprintf(stderr,
            "LC32: could not allocate %u guest object bytes for selector "
            "%s\n", allocationBytes, sel_getName(_cmd));
        abort();
    }
    if(allocationBytes) {
        std::vector<char> emptyObjects(allocationBytes, 0);
        if(Dynarmic_mem_1write(guestObjects, allocationBytes,
                reinterpret_cast<char *>(emptyObjects.data())) != 0) {
            guest_free(guestObjects);
            fprintf(stderr,
                "LC32: could not initialize guest object output for "
                "selector %s\n", sel_getName(_cmd));
            abort();
        }
    }

    const u32 words[] = {
        guestObjects,
        (u32)range.location,
        objectCount,
    };
    (void)LC32InvokeGuestSelectorWordsRaw(
        self, _cmd, words, sizeof(words) / sizeof(*words));

    std::vector<u32> guestResults(objectCount, 0);
    const bool copied = !byteCount || Dynarmic_mem_1read(
        guestObjects, byteCount,
        reinterpret_cast<char *>(guestResults.data())) == 0;
    if(guestObjects) guest_free(guestObjects);
    if(!copied) {
        fprintf(stderr,
            "LC32: could not copy guest object output for selector %s\n",
            sel_getName(_cmd));
        abort();
    }

    for(u32 index = 0; index < objectCount; index++) {
        const u32 guestObject = guestResults[index];
        if(!guestObject) {
            fprintf(stderr,
                "LC32: guest selector %s returned a null object at index "
                "%u\n", sel_getName(_cmd), index);
            abort();
        }
        id hostObject = (id)LC32GuestToHostReturnType(
            const_cast<char *>("@"), guestObject);
        if(!hostObject) {
            fprintf(stderr,
                "LC32: could not convert guest object 0x%08x from selector "
                "%s\n", guestObject, sel_getName(_cmd));
            abort();
        }
        hostObjects[index] = hostObject;
    }
}

/*
 * NSString subclasses implement this primitive in the guest, but native
 * Foundation supplies an ARM64 UniChar output buffer.  Stage that buffer in
 * guest-addressable storage for the synchronous callback, then copy the
 * result back before returning to Foundation.
 */
static void LC32InvokeGuestSelectorUniCharRange(
        id self, SEL _cmd, UniChar *hostCharacters, NSRange range) {
    constexpr NSUInteger kMaximumUniCharBridgeBytes =
        64u * 1024u * 1024u;
    if(range.location > UINT32_MAX ||
       range.length > UINT32_MAX / sizeof(UniChar) ||
       range.location > UINT32_MAX - range.length ||
       range.length * sizeof(UniChar) > kMaximumUniCharBridgeBytes ||
       (range.length && !hostCharacters)) {
        fprintf(stderr,
            "LC32: invalid host UniChar range for selector %s "
            "(location=%llu, length=%llu, output=%p)\n",
            sel_getName(_cmd), (unsigned long long)range.location,
            (unsigned long long)range.length, hostCharacters);
        abort();
    }

    const u32 byteCount = (u32)range.length * sizeof(UniChar);
    const u32 guestCharacters = byteCount ? LC32GuestMalloc(byteCount) : 0;
    if(byteCount && !guestCharacters) {
        fprintf(stderr,
            "LC32: could not allocate %u guest bytes for selector %s\n",
            byteCount, sel_getName(_cmd));
        abort();
    }
    if(byteCount) {
        std::vector<char> poison(byteCount, static_cast<char>(0xa5));
        if(Dynarmic_mem_1write(guestCharacters, byteCount,
                poison.data()) != 0) {
            guest_free(guestCharacters);
            fprintf(stderr,
                "LC32: could not initialize guest UniChar output for "
                "selector %s\n", sel_getName(_cmd));
            abort();
        }
    }

    const u32 words[] = {
        guestCharacters,
        (u32)range.location,
        (u32)range.length,
    };
    (void)LC32InvokeGuestSelectorWordsRaw(
        self, _cmd, words, sizeof(words) / sizeof(*words));

    const bool copied = !byteCount || Dynarmic_mem_1read(
        guestCharacters, byteCount,
        reinterpret_cast<char *>(hostCharacters)) == 0;
    if(guestCharacters) guest_free(guestCharacters);
    if(!copied) {
        fprintf(stderr,
            "LC32: could not copy guest UniChar output for selector %s\n",
            sel_getName(_cmd));
        abort();
    }
}

static u32 LC32GuestFloatWord(CGFloat value) {
    const float guestValue = (float)value;
    u32 word;
    memcpy(&word, &guestValue, sizeof(word));
    return word;
}

static bool LC32CGSizeTypeHasFields(const char *type, char fieldType) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type ||
       (strncmp(type, "{CGSize=", sizeof("{CGSize=") - 1) &&
        strncmp(type, "{_CGSize=", sizeof("{_CGSize=") - 1))) {
        return false;
    }
    const char *fields = strchr(type, '=');
    return fields && fields[1] == fieldType && fields[2] == fieldType &&
        fields[3] == '}' && fields[4] == '\0';
}

static bool LC32CGPointTypeHasFields(const char *type, char fieldType) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type ||
       (strncmp(type, "{CGPoint=", sizeof("{CGPoint=") - 1) &&
        strncmp(type, "{_CGPoint=", sizeof("{_CGPoint=") - 1))) {
        return false;
    }
    const char *fields = strchr(type, '=');
    return fields && fields[1] == fieldType && fields[2] == fieldType &&
        fields[3] == '}' && fields[4] == '\0';
}

static bool LC32PointObjectSignatureMatches(const char *types,
                                            char pointFieldType) {
    /*
     * NSMethodSignature in current Foundation rejects a few legacy Objective-C
     * encodings (notably anonymous unions such as "(?=...)").  This matcher is
     * consulted for every guest method, so only ask Foundation to parse methods
     * which can actually contain the CGPoint argument we are looking for.
     */
    if(!types ||
       (!strstr(types, "{CGPoint=") && !strstr(types, "{_CGPoint="))) {
        return false;
    }
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    if(!signature || signature.numberOfArguments != 4 ||
       !LC32CGPointTypeHasFields(
           [signature getArgumentTypeAtIndex:2], pointFieldType)) {
        return false;
    }
    const char *objectType = [signature getArgumentTypeAtIndex:3];
    while(objectType && *objectType && strchr("rnNoORVA", *objectType)) {
        objectType++;
    }
    const char *returnType = signature.methodReturnType;
    while(returnType && *returnType && strchr("rnNoORVA", *returnType)) {
        returnType++;
    }
    return objectType && objectType[0] == '@' && objectType[1] != '?' &&
        returnType && strchr("vBCILQSbcilqs@#", returnType[0]);
}

static bool LC32CGSizeToCGSizeSignatureMatches(const char *types,
                                               char fieldType) {
    if(!types) return false;
    const char *returnType = types;
    while(*returnType && strchr("rnNoORVA", *returnType)) returnType++;
    const char *fields = strchr(returnType, '=');
    if((strncmp(returnType, "{CGSize=", sizeof("{CGSize=") - 1) &&
        strncmp(returnType, "{_CGSize=", sizeof("{_CGSize=") - 1)) ||
       !fields || fields[1] != fieldType || fields[2] != fieldType ||
       fields[3] != '}') {
        return false;
    }
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    return signature && signature.numberOfArguments == 3 &&
        LC32CGSizeTypeHasFields(signature.methodReturnType, fieldType) &&
        LC32CGSizeTypeHasFields(
            [signature getArgumentTypeAtIndex:2], fieldType);
}

static bool LC32CGRectTypeHasFields(const char *type, char fieldType) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type ||
       (strncmp(type, "{CGRect=", sizeof("{CGRect=") - 1) &&
        strncmp(type, "{_CGRect=", sizeof("{_CGRect=") - 1))) {
        return false;
    }

    const char *field = strchr(type, '=');
    if(!field) return false;
    field++;
    if(!strncmp(field, "{CGPoint=", sizeof("{CGPoint=") - 1)) {
        field += sizeof("{CGPoint=") - 1;
    } else if(!strncmp(field, "{_CGPoint=", sizeof("{_CGPoint=") - 1)) {
        field += sizeof("{_CGPoint=") - 1;
    } else {
        return false;
    }
    if(field[0] != fieldType || field[1] != fieldType || field[2] != '}')
        return false;
    field += 3;
    if(!strncmp(field, "{CGSize=", sizeof("{CGSize=") - 1)) {
        field += sizeof("{CGSize=") - 1;
    } else if(!strncmp(field, "{_CGSize=", sizeof("{_CGSize=") - 1)) {
        field += sizeof("{_CGSize=") - 1;
    } else {
        return false;
    }
    return field[0] == fieldType && field[1] == fieldType &&
        field[2] == '}' && field[3] == '}' && field[4] == '\0';
}

static bool LC32CGRectToCGRectSignatureMatches(const char *types,
                                               char fieldType) {
    if(!types) return false;
    const char *returnType = types;
    while(*returnType && strchr("rnNoORVA", *returnType)) returnType++;
    if(strncmp(returnType, "{CGRect=", sizeof("{CGRect=") - 1) &&
       strncmp(returnType, "{_CGRect=", sizeof("{_CGRect=") - 1)) {
        return false;
    }
    NSMethodSignature *signature =
        [NSMethodSignature signatureWithObjCTypes:types];
    return signature && signature.numberOfArguments == 3 &&
        LC32CGRectTypeHasFields(signature.methodReturnType, fieldType) &&
        LC32CGRectTypeHasFields(
            [signature getArgumentTypeAtIndex:2], fieldType);
}

static void LC32GuestObjCMsgSendStret(int argc, u32 *args) {
    LC32DrainDeferredGuestPinReleases();
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "objc_msgSend_stret");
    if(!guestPtr) {
        fprintf(stderr, "LC32: guest objc_msgSend_stret is unavailable\n");
        abort();
    }
    (void)LC32InvokeGuestC(guestPtr, false, argc, args);
}

/*
 * CGSize is a two-double HFA in the ARM64 host ABI, so a typed IMP is needed
 * to receive and return it through d0-d1.  In Apple's ARMv7 ABI the same
 * two-float result is indirect: objc_msgSend_stret receives the result buffer
 * in r0, shifting self/cmd to r1/r2, with width in r3 and height on the stack.
 */
static CGSize LC32InvokeGuestSelectorCGSizeToCGSize(
        id self, SEL _cmd, CGSize hostSize) {
    const u32 guestSelf = (u32)(u64)[self guest_self];
    const u32 guestCommand = guest_sel_registerName(sel_getName(_cmd));

    std::array<std::uint32_t, 16> &regs = threadHandle.jit->Regs();
    const u32 originalStackPointer = regs[Reg::SP];
    const u32 guestResult = (originalStackPointer - sizeof(u32[2])) & ~7u;
    regs[Reg::SP] = guestResult;
    Dynarmic_current_user_callbacks()->MemoryWrite32(guestResult, 0);
    Dynarmic_current_user_callbacks()->MemoryWrite32(guestResult + 4, 0);

    u32 args[] = {
        guestResult,
        guestSelf,
        guestCommand,
        LC32GuestFloatWord(hostSize.width),
        LC32GuestFloatWord(hostSize.height),
    };
    LC32GuestObjCMsgSendStret(sizeof(args) / sizeof(*args), args);

    const u32 widthBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(guestResult);
    const u32 heightBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(guestResult + 4);
    regs[Reg::SP] = originalStackPointer;

    float guestWidth;
    float guestHeight;
    memcpy(&guestWidth, &widthBits, sizeof(guestWidth));
    memcpy(&guestHeight, &heightBits, sizeof(guestHeight));
    CGSize result = {};
    result.width = (CGFloat)guestWidth;
    result.height = (CGFloat)guestHeight;
    return result;
}

/*
 * CGRect is likewise returned indirectly by ARMv7 objc_msgSend_stret, while
 * the ARM64 host passes and returns its four-double CGRect as an HFA in
 * d0-d3.  Calling an ARMv7 CGRect-returning IMP through ordinary
 * objc_msgSend shifts self/cmd by one register: the IMP mistakes the selector
 * for self and crashes on its first nested message send.
 */
static CGRect LC32InvokeGuestSelectorCGRectToCGRect(
        id self, SEL _cmd, CGRect hostRect) {
    const u32 guestSelf = (u32)(u64)[self guest_self];
    const u32 guestCommand = guest_sel_registerName(sel_getName(_cmd));

    std::array<std::uint32_t, 16> &regs = threadHandle.jit->Regs();
    const u32 originalStackPointer = regs[Reg::SP];
    const u32 guestResult = (originalStackPointer - sizeof(u32[4])) & ~7u;
    regs[Reg::SP] = guestResult;
    for(u32 offset = 0; offset < sizeof(u32[4]); offset += sizeof(u32)) {
        Dynarmic_current_user_callbacks()->MemoryWrite32(
            guestResult + offset, 0);
    }

    u32 args[] = {
        guestResult,
        guestSelf,
        guestCommand,
        LC32GuestFloatWord(hostRect.origin.x),
        LC32GuestFloatWord(hostRect.origin.y),
        LC32GuestFloatWord(hostRect.size.width),
        LC32GuestFloatWord(hostRect.size.height),
    };
    LC32GuestObjCMsgSendStret(sizeof(args) / sizeof(*args), args);

    float guestFields[4] = {};
    for(u32 index = 0; index < 4; index++) {
        const u32 bits = Dynarmic_current_user_callbacks()->MemoryRead32(
            guestResult + index * sizeof(u32));
        memcpy(&guestFields[index], &bits, sizeof(bits));
    }
    regs[Reg::SP] = originalStackPointer;

    CGRect result = {
        {(CGFloat)guestFields[0], (CGFloat)guestFields[1]},
        {(CGFloat)guestFields[2], (CGFloat)guestFields[3]},
    };
    return result;
}

static u64 LC32InvokeGuestSelectorCGRectRaw(id self, SEL _cmd, CGRect rect) {
    const u32 words[] = {
        LC32GuestFloatWord(rect.origin.x),
        LC32GuestFloatWord(rect.origin.y),
        LC32GuestFloatWord(rect.size.width),
        LC32GuestFloatWord(rect.size.height),
    };
    return LC32InvokeGuestSelectorWordsRaw(
        self, _cmd, words, sizeof(words) / sizeof(*words));
}

// A CGRect is an HFA of four doubles in the arm64 host ABI, but four floats in
// the ARMv7 guest ABI. A typed IMP is required so the host values are captured
// from d0-d3 before they are narrowed and placed in the guest argument words.
static u64 LC32InvokeGuestSelectorCGRect(id self, SEL _cmd, CGRect rect) {
    const u32 words[] = {
        LC32GuestFloatWord(rect.origin.x),
        LC32GuestFloatWord(rect.origin.y),
        LC32GuestFloatWord(rect.size.width),
        LC32GuestFloatWord(rect.size.height),
    };
    return LC32InvokeGuestSelectorWords(
        self, _cmd, words, sizeof(words) / sizeof(*words));
}

/*
 * CGPoint is a two-double HFA in the ARM64 host ABI and arrives in d0-d1;
 * an object following it still arrives independently in x2.  The generic
 * integer-register trampoline therefore cannot observe the point.  Narrow it
 * through a typed IMP, then lay out the ARMv7 call as r2/r3/[sp].
 */
static u64 LC32InvokeGuestSelectorPointObject(
        id self, SEL _cmd, CGPoint point, id object) {
    const u32 words[] = {
        LC32GuestFloatWord(point.x),
        LC32GuestFloatWord(point.y),
        object ? [object guest_self] : 0,
    };
    return LC32InvokeGuestSelectorWords(
        self, _cmd, words, sizeof(words) / sizeof(*words));
}

static float LC32InvokeGuestSelectorCGRectGuestFloatHostFloat(
        id self, SEL _cmd, CGRect rect) {
    return LC32GuestFloatReturn(
        LC32InvokeGuestSelectorCGRectRaw(self, _cmd, rect));
}

static double LC32InvokeGuestSelectorCGRectGuestFloatHostDouble(
        id self, SEL _cmd, CGRect rect) {
    return (double)LC32GuestFloatReturn(
        LC32InvokeGuestSelectorCGRectRaw(self, _cmd, rect));
}

static float LC32InvokeGuestSelectorCGRectGuestDoubleHostFloat(
        id self, SEL _cmd, CGRect rect) {
    return (float)LC32GuestDoubleReturn(
        LC32InvokeGuestSelectorCGRectRaw(self, _cmd, rect));
}

static double LC32InvokeGuestSelectorCGRectGuestDoubleHostDouble(
        id self, SEL _cmd, CGRect rect) {
    return LC32GuestDoubleReturn(
        LC32InvokeGuestSelectorCGRectRaw(self, _cmd, rect));
}

// Keep x2-x7 as explicit parameters, then consume any arguments which the
// arm64 caller placed on the stack through va_list.
static u64 LC32InvokeGuestSelectorRaw(id self, SEL _cmd,
                                     u64 arg2, u64 arg3, u64 arg4,
                                     u64 arg5, u64 arg6, u64 arg7,
                                     va_list *hostStackArguments,
                                     Method *resolvedMethod) {
    LC32TraceGuestMethodCallback(self, _cmd);
    Method method = object_isClass(self) ? class_getClassMethod(self, _cmd) : class_getInstanceMethod((Class)[self class], _cmd);
    if(resolvedMethod) *resolvedMethod = method;
    if(!method) {
        fprintf(stderr,
            "LC32: cannot find guest method metadata for %c[%s %s]\n",
            object_isClass(self) ? '+' : '-',
            self ? class_getName(object_getClass(self)) : "(null)",
            _cmd ? sel_getName(_cmd) : "(null)");
        return 0;
    }

    const bool registered = Dynarmic_guest_thread_is_registered();
    const u32 guestCommand = registered
        ? guest_sel_registerName(sel_getName(_cmd))
        : LC32LookupGuestSelectorMapping(_cmd);
    const u32 guestSelf = registered
        ? (u32)(u64)[self guest_self]
        : [self guest_selfOrNull];

    LC32GuestBlockCallbackDescriptor callback = {};
    std::vector<id> callbackObjects;
    const char *callbackFailure = nullptr;
    if(!registered) {
        callback.kind = LC32GuestBlockCallbackKindSelector;
        callback.guestBlock = guestSelf;
        callback.guestInvoke = guestCommand;
        callback.resultKind = LC32GuestBlockValueVoid;

        char *returnType = method_copyReturnType(method);
        const char *unqualifiedReturnType = returnType;
        while(*unqualifiedReturnType &&
                strchr("rnNoORVA", *unqualifiedReturnType)) {
            unqualifiedReturnType++;
        }
        if(*unqualifiedReturnType != 'v') {
            callbackFailure = "non-void result";
        } else if(!guestSelf) {
            callbackFailure = "missing guest receiver mapping";
        } else if(!guestCommand) {
            callbackFailure = "missing guest selector mapping";
        }
        free(returnType);
    }

    // Objective-C method metadata describes logical arguments, but an arm64
    // NSRange occupies two general-purpose argument slots. Keep an independent
    // raw-slot cursor so following arguments stay aligned.
    const u64 hostRegisterArguments[] = {
        arg2, arg3, arg4, arg5, arg6, arg7
    };
    constexpr size_t hostRegisterArgumentCount =
        sizeof(hostRegisterArguments) / sizeof(*hostRegisterArguments);
    size_t hostArgumentSlot = 0;
    auto nextHostArgument = [&]() -> u64 {
        if(hostArgumentSlot < hostRegisterArgumentCount) {
            return hostRegisterArguments[hostArgumentSlot++];
        }
        hostArgumentSlot++;
        return va_arg(*hostStackArguments, u64);
    };

    size_t guest_argc = 0;
    u32 guest_args[20];
    if(registered) {
        guest_args[guest_argc++] = guestSelf;
        guest_args[guest_argc++] = guestCommand;
    }

    int nargs = method_getNumberOfArguments(method);
    // The generic trampoline has six logical host argument positions. Structs
    // may expand those into extra raw GPR slots (and at most one supported
    // stack argument); broader stack/FP signatures need typed trampolines.
    if(registered) {
        assert(nargs <= 8);
    } else if(nargs > 8 || nargs - 2 >
                  LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        callbackFailure = "too many arguments for the callback executor";
    }
    callback.argumentCount = (uint32_t)(nargs - 2);
    for(int i = 2; i < nargs; i++) {
        if(!registered && callbackFailure) break;
        char *argType = method_copyArgumentType(method, i);
        const char *unqualifiedType = argType;
        while(*unqualifiedType && strchr("rnNoORVA", *unqualifiedType)) {
            unqualifiedType++;
        }

        const bool isNSRange =
            !strncmp(unqualifiedType, "{_NSRange=",
                     sizeof("{_NSRange=") - 1) ||
            !strncmp(unqualifiedType, "{NSRange=",
                     sizeof("{NSRange=") - 1);
        if(isNSRange) {
            /*
             * AAPCS64 never splits an aggregate between registers and the
             * stack. If only x7 remains, it is unused and both NSUInteger
             * fields begin on the stack.
             */
            if(hostArgumentSlot < hostRegisterArgumentCount &&
                    hostRegisterArgumentCount - hostArgumentSlot < 2) {
                hostArgumentSlot = hostRegisterArgumentCount;
            }
            const u64 location = nextHostArgument();
            const u64 length = nextHostArgument();
            if(registered) {
                assert(guest_argc + 2 <=
                       sizeof(guest_args) / sizeof(*guest_args));
                guest_args[guest_argc++] = (u32)location;
                guest_args[guest_argc++] = (u32)length;
            } else if(!callbackFailure) {
                LC32GuestBlockCallbackArgument &argument =
                    callback.arguments[i - 2];
                argument.kind = LC32GuestBlockValueRange;
                argument.value = location;
                argument.value2 = length;
            }
        } else {
            const u64 hostArgument = nextHostArgument();
            if(unqualifiedType[0] == '@' &&
               unqualifiedType[1] != '?' &&
               !LC32HostValueIsGuestToken(hostArgument)) {
                LC32TraceNativeNetworkObject(
                    "host->guest", _cmd, (unsigned int)(i - 2),
                    (id)hostArgument);
            }
            if(registered) {
                if(unqualifiedType[0] == 'q' || unqualifiedType[0] == 'Q') {
                    assert(guest_argc + 2 <=
                           sizeof(guest_args) / sizeof(*guest_args));
                    guest_args[guest_argc++] = (u32)hostArgument;
                    guest_args[guest_argc++] = (u32)(hostArgument >> 32);
                } else {
                    assert(guest_argc <
                           sizeof(guest_args) / sizeof(*guest_args));
                    const char *selectorName = sel_getName(_cmd);
                    if(unqualifiedType[0] == '^' &&
                            hostArgument != (u64)(u32)hostArgument &&
                            strncmp(unqualifiedType, "^{_NSZone=",
                                    sizeof("^{_NSZone=") - 1) &&
                            strncmp(unqualifiedType, "^{NSZone=",
                                    sizeof("^{NSZone=") - 1)) {
                        fprintf(stderr,
                            "LC32: cannot marshal host pointer argument %d "
                            "(%s) for selector %s (value=0x%llx)\n",
                            i - 2, unqualifiedType,
                            selectorName ? selectorName : "<null>",
                            (unsigned long long)hostArgument);
                    }
                    guest_args[guest_argc++] = LC32HostToGuestArgument(
                        argType, hostArgument);
                }
            } else if(!callbackFailure) {
                LC32GuestBlockCallbackArgument &argument =
                    callback.arguments[i - 2];
                switch(unqualifiedType[0]) {
                    case '@':
                        /* A native block is not an ordinary mirrored object:
                         * it needs the block bridge's invoke/signature
                         * metadata before guest code can call it.  Diagnose
                         * that unsupported callback ABI instead of creating
                         * an unusable NSObject proxy for the block. */
                        if(unqualifiedType[1] == '?') {
                            callbackFailure =
                                "unsupported block argument";
                            break;
                        }
                        [[fallthrough]];
                    case '#': {
                        if(LC32HostValueIsGuestToken(hostArgument)) {
                            /* See LC32HostToGuestArgument: a guest token
                             * typed as id, not a host object. */
                            argument.kind = LC32GuestBlockValueUnsigned32;
                            argument.value = hostArgument;
                            break;
                        }
                        argument.kind = LC32GuestBlockValueObject;
                        id object = reinterpret_cast<id>(
                            static_cast<uintptr_t>(hostArgument));
                        argument.value = reinterpret_cast<u64>(
                            objc_retain(object));
                        if(object) callbackObjects.push_back(object);
                        break;
                    }
                    case 'B':
                    case 'c':
                        argument.kind = LC32GuestBlockValueSignedChar;
                        argument.value = hostArgument;
                        break;
                    case 'i':
                    case 'l':
                    case 's':
                        argument.kind = LC32GuestBlockValueSigned32;
                        argument.value = hostArgument;
                        break;
                    case 'C':
                    case 'I':
                    case 'L':
                    case 'S':
                        argument.kind = LC32GuestBlockValueUnsigned32;
                        argument.value = hostArgument;
                        break;
                    case 'q':
                        argument.kind = LC32GuestBlockValueSigned64;
                        argument.value = hostArgument;
                        break;
                    case 'Q':
                        argument.kind = LC32GuestBlockValueUnsigned64;
                        argument.value = hostArgument;
                        break;
                    case ':': {
                        argument.kind = LC32GuestBlockValueUnsigned32;
                        SEL selector = reinterpret_cast<SEL>(
                            static_cast<uintptr_t>(hostArgument));
                        argument.value = selector
                            ? LC32LookupGuestSelectorMapping(selector)
                            : 0;
                        if(selector && !argument.value) {
                            callbackFailure =
                                "unmapped selector argument";
                        }
                        break;
                    }
                    case '^':
                        argument.kind = LC32GuestBlockValueUnsigned32;
                        if(hostArgument == (u64)(u32)hostArgument) {
                            argument.value = hostArgument;
                        } else if(!strncmp(unqualifiedType, "^{_NSZone=",
                                      sizeof("^{_NSZone=") - 1) ||
                                  !strncmp(unqualifiedType, "^{NSZone=",
                                      sizeof("^{NSZone=") - 1)) {
                            argument.value = 0;
                        } else {
                            callbackFailure =
                                "unsupported pointer argument";
                        }
                        break;
                    default:
                        callbackFailure = "unsupported argument type";
                        break;
                }
            }
        }
        free(argType);
    }

    if(!registered) {
        bool submitted = false;
        if(!callbackFailure) {
            id retainedReceiver = objc_retain(self);
            submitted =
                Dynarmic_submit_guest_selector_callback(&callback);
            objc_release(retainedReceiver);
            if(!submitted) callbackFailure = "callback executor rejected it";
        }
        for(id object : callbackObjects) objc_release(object);
        if(callbackFailure) {
            fprintf(stderr,
                "LC32: cannot relay foreign-thread guest callback "
                "%c[%s %s]: %s\n",
                object_isClass(self) ? '+' : '-',
                self ? class_getName(object_getClass(self)) : "(null)",
                _cmd ? sel_getName(_cmd) : "(null)",
                callbackFailure);
        }
        return 0;
    }
    return guest_objc_msgSend((int)guest_argc, guest_args);
}

static u8 *LC32GuestMirrorRetiringState(id hostObject);
static bool LC32GuestMirrorIsRetiring(id hostObject);

/*
 * Core Data's NSManagedObject implements its own reference counting (_cd_rc)
 * and unregisters instances from their NSManagedObjectContext inside
 * -[NSManagedObject release]. Replacing its ownership methods with libobjc's
 * root primitives leaves dangling pointers in the context's registered-objects
 * table, crashing subsequent fetches when Core Data retains a freed instance.
 * Walk the physical class chain without messaging unregistered classes so both
 * synthesized mirrors (e.g. GAIHit) and Core Data's dynamic subclasses
 * (e.g. GAIHit_GAIHit_) preserve native Core Data reference counting.
 */
static bool LC32ClassInheritsFromManagedObject(Class cls) {
    Class managedObjectClass = objc_lookUpClass("NSManagedObject");
    if(!managedObjectClass) return false;
    for(Class current = cls; current;
            current = class_getSuperclass(current)) {
        if(current == managedObjectClass) return true;
    }
    return false;
}

static bool LC32HostObjectUsesCoordinatedMirrorRR(id hostObject) {
    if(!hostObject) return false;
    Method releaseMethod = class_getInstanceMethod(
        object_getClass(hostObject), @selector(release));
    return releaseMethod &&
        method_getImplementation(releaseMethod) ==
            (IMP)&LC32GuestMirrorRelease;
}

static bool LC32SelectorIsNativeOwnershipSelector(const char *selectorName) {
    if(!selectorName) return false;
    return !strcmp(selectorName, "retain") ||
        !strcmp(selectorName, "release") ||
        !strcmp(selectorName, "autorelease") ||
        !strcmp(selectorName, "retainCount") ||
        !strcmp(selectorName, "retainWeakReference") ||
        !strcmp(selectorName, "allowsWeakReference") ||
        !strcmp(selectorName, "_tryRetain") ||
        !strcmp(selectorName, "_isDeallocating");
}

static bool LC32SelectorIsInitFamily(SEL selector) {
    const char *name = selector ? sel_getName(selector) : nullptr;
    return name && strncmp(name, "init", 4) == 0 &&
        !(name[4] >= 'a' && name[4] <= 'z');
}

/* Native code (NSKeyedUnarchiver) can allocate an instance of a guest class
 * and run its initializer. Old class-cluster initializers replace self:
 * Chillingo's -[CCAbstractServerData initWithCoder:] autoreleases the
 * allocation and returns [replacement retain]. Natively that discarded
 * allocation simply dies. Here its synthesized mirror is still pinned by the
 * native allocation's +1, which the caller now treats as consumed, so the
 * guest's last release cannot tear it down and the bridge aborts. Keep the
 * discarded allocation alive instead (a small, bounded leak). */
static void LC32KeepReplacedGuestInitializerReceiver(
        id self, SEL selector, const char *returnType, u64 hostResult) {
    if(!returnType || returnType[0] != '@' || !hostResult ||
            (id)(uintptr_t)hostResult == self ||
            !LC32SelectorIsInitFamily(selector) ||
            !LC32HostObjectUsesCoordinatedMirrorRR(self)) return;
    (void)LC32InvokeGuestSelectorWordsRaw(self, @selector(retain), nullptr, 0);
}

u64 LC32InvokeGuestSelector(id self, SEL _cmd, u64 arg2, u64 arg3,
                            u64 arg4, u64 arg5, u64 arg6, u64 arg7, ...) {
    va_list hostStackArguments;
    va_start(hostStackArguments, arg7);
    Method method = nullptr;
    const u64 guest_result = LC32InvokeGuestSelectorRaw(
        self, _cmd, arg2, arg3, arg4, arg5, arg6, arg7,
        &hostStackArguments, &method);
    va_end(hostStackArguments);
    if(!method) return 0;

    char *returnType = method_copyReturnType(method);
    u64 host_result = LC32GuestToHostReturnType(returnType, guest_result);
    LC32KeepReplacedGuestInitializerReceiver(
        self, _cmd, returnType, host_result);
    free(returnType);
    return host_result;
}

void LC32InvokeGuestObjectCallback(id observer, SEL selector, id argument) {
    LC32TraceGuestMethodCallback(observer, selector);
    if(Dynarmic_guest_thread_is_registered()) {
        const u32 words[] = {argument ? [argument guest_self] : 0};
        (void)LC32InvokeGuestSelectorWordsRaw(observer, selector, words, 1);
        return;
    }

    // A native callback caller may have no guest JIT in TLS. Keep both
    // native objects alive until the existing synchronous executor returns.
    LC32GuestBlockCallbackDescriptor callback = {};
    callback.kind = LC32GuestBlockCallbackKindSelector;
    callback.guestBlock = [observer guest_selfOrNull];
    callback.guestInvoke = LC32LookupGuestSelectorMapping(selector);
    callback.resultKind = LC32GuestBlockValueVoid;
    callback.argumentCount = 1;
    callback.arguments[0].kind = LC32GuestBlockValueObject;
    callback.arguments[0].value = (u64)objc_retain(argument);
    id retainedObserver = objc_retain(observer);
    const bool submitted = Dynarmic_submit_guest_selector_callback(&callback);
    objc_release(retainedObserver);
    objc_release(argument);
    if(!submitted) {
        fprintf(stderr, "LC32: cannot relay object callback %s\n",
            sel_getName(selector));
    }
}


static float LC32InvokeGuestSelectorGuestFloatHostFloat(
        id self, SEL _cmd, u64 arg2, u64 arg3, u64 arg4,
        u64 arg5, u64 arg6, u64 arg7, ...) {
    va_list hostStackArguments;
    va_start(hostStackArguments, arg7);
    const u64 guestResult = LC32InvokeGuestSelectorRaw(
        self, _cmd, arg2, arg3, arg4, arg5, arg6, arg7,
        &hostStackArguments, nullptr);
    va_end(hostStackArguments);
    return LC32GuestFloatReturn(guestResult);
}

static double LC32InvokeGuestSelectorGuestFloatHostDouble(
        id self, SEL _cmd, u64 arg2, u64 arg3, u64 arg4,
        u64 arg5, u64 arg6, u64 arg7, ...) {
    va_list hostStackArguments;
    va_start(hostStackArguments, arg7);
    const u64 guestResult = LC32InvokeGuestSelectorRaw(
        self, _cmd, arg2, arg3, arg4, arg5, arg6, arg7,
        &hostStackArguments, nullptr);
    va_end(hostStackArguments);
    return (double)LC32GuestFloatReturn(guestResult);
}

static float LC32InvokeGuestSelectorGuestDoubleHostFloat(
        id self, SEL _cmd, u64 arg2, u64 arg3, u64 arg4,
        u64 arg5, u64 arg6, u64 arg7, ...) {
    va_list hostStackArguments;
    va_start(hostStackArguments, arg7);
    const u64 guestResult = LC32InvokeGuestSelectorRaw(
        self, _cmd, arg2, arg3, arg4, arg5, arg6, arg7,
        &hostStackArguments, nullptr);
    va_end(hostStackArguments);
    return (float)LC32GuestDoubleReturn(guestResult);
}

static double LC32InvokeGuestSelectorGuestDoubleHostDouble(
        id self, SEL _cmd, u64 arg2, u64 arg3, u64 arg4,
        u64 arg5, u64 arg6, u64 arg7, ...) {
    va_list hostStackArguments;
    va_start(hostStackArguments, arg7);
    const u64 guestResult = LC32InvokeGuestSelectorRaw(
        self, _cmd, arg2, arg3, arg4, arg5, arg6, arg7,
        &hostStackArguments, nullptr);
    va_end(hostStackArguments);
    return LC32GuestDoubleReturn(guestResult);
}

// Only scalar signatures with at most six explicit arguments use this entry
// point. Both native argument banks therefore fit in registers; aggregate,
// pointer, and native-stack layouts keep their existing typed implementations.
struct LC32ScalarCallbackFrame {
    u64 integers[8];
    u64 floating[8];
};
static_assert(offsetof(LC32ScalarCallbackFrame, floating) == 64);
static_assert(sizeof(LC32ScalarCallbackFrame) == 128);
extern "C" void LC32InvokeGuestSelectorScalars(void);

struct LC32ScalarCallbackSignature {
    unsigned count = 0;
    char guestReturn = 0, hostReturn = 0;
    char guestArguments[6] = {}, hostArguments[6] = {};
};

struct LC32ScalarCallbackRegistry {
    std::mutex mutex;
    std::unordered_map<Class,
        std::unordered_map<SEL, LC32ScalarCallbackSignature>> classes;
};

static LC32ScalarCallbackRegistry &LC32ScalarCallbacks() {
    static auto *registry = new LC32ScalarCallbackRegistry;
    return *registry;
}

static bool LC32ScanScalarCallbackTypes(const char *types, char &returnKind,
        char (&arguments)[6], unsigned &argumentCount) {
    if(!types) return false;
    constexpr size_t maxEncodingLength = 4096;
    const size_t length = strnlen(types, maxEncodingLength);
    if(!length || length == maxEncodingLength) return false;
    const char *cursor = types;
    const char *end = types + length;
    auto nextKind = [&](bool result) -> char {
        while(cursor < end && strchr("rnNoORVA", *cursor)) ++cursor;
        if(cursor == end) return 0;
        const char kind = *cursor++;
        if(!strchr("BcCsSiIlLqQfd@#:", kind) && !(result && kind == 'v'))
            return 0;
        if(kind == '@') {
            if(cursor < end && *cursor == '?') return 0;
            if(cursor < end && *cursor == '"') {
                ++cursor;
                while(cursor < end && *cursor != '"') {
                    if(*cursor++ == '\\') {
                        if(cursor == end) return 0;
                        ++cursor;
                    }
                }
                if(cursor == end) return 0;
                ++cursor;
            }
        }
        // Optional frame/argument offsets describe the source ABI; only the
        // logical scalar kinds are needed to pair the two architectures.
        if(cursor < end && (*cursor == '+' || *cursor == '-')) {
            ++cursor;
            if(cursor == end || *cursor < '0' || *cursor > '9') return 0;
        }
        while(cursor < end && *cursor >= '0' && *cursor <= '9') ++cursor;
        return kind;
    };
    returnKind = nextKind(true);
    if(!returnKind) return false;
    const char selfKind = nextKind(false);
    if((selfKind != '@' && selfKind != '#') || nextKind(false) != ':') return false;
    argumentCount = 0;
    while(cursor < end) {
        if(argumentCount == 6) return false;
        const char kind = nextKind(false);
        if(!kind) return false;
        arguments[argumentCount++] = kind;
    }
    return argumentCount != 0;
}

static bool LC32ScalarKindsMatch(char guest, char host) {
    if(!guest || !host) return false;
    if(guest == host) return true;
    if(strchr("fd", guest) && strchr("fd", host)) return true;
    return strchr("BcCsSiIlLqQ", guest) && strchr("BcCsSiIlLqQ", host);
}

static bool LC32ParseScalarCallbackSignature(const char *guestTypes,
        const char *hostTypes, LC32ScalarCallbackSignature &output) {
    /* This gate sees every guest method, including C++ aggregates which
     * Foundation's type parser can throw on. Reject non-scalar syntax here
     * without constructing an NSMethodSignature or parsing aggregate fields. */
    LC32ScalarCallbackSignature signature;
    unsigned hostCount = 0;
    if(!LC32ScanScalarCallbackTypes(guestTypes, signature.guestReturn,
            signature.guestArguments, signature.count) ||
       !LC32ScanScalarCallbackTypes(hostTypes, signature.hostReturn,
            signature.hostArguments, hostCount) || hostCount != signature.count)
        return false;
    if(!LC32ScalarKindsMatch(signature.guestReturn, signature.hostReturn)) return false;
    bool needsScalarCapture = strchr("fd", signature.guestReturn) != nullptr;
    for(unsigned index = 0; index < signature.count; ++index) {
        const char guestKind = signature.guestArguments[index];
        const char hostKind = signature.hostArguments[index];
        if(!LC32ScalarKindsMatch(guestKind, hostKind)) return false;
        needsScalarCapture |= strchr("fdqQ", guestKind) != nullptr ||
            strchr("fdqQ", hostKind) != nullptr;
    }
    if(!needsScalarCapture) return false;
    output = signature;
    return true;
}

static bool LC32RegisterScalarCallback(Class cls, SEL selector,
        const LC32ScalarCallbackSignature &signature) {
    auto &registry = LC32ScalarCallbacks();
    const std::lock_guard<std::mutex> lock(registry.mutex);
    try {
        registry.classes[cls].emplace(selector, signature);
        return true;
    } catch(const std::bad_alloc &) {
        return false;
    }
}

static bool LC32FindScalarCallback(Class cls, SEL selector,
        LC32ScalarCallbackSignature &signature) {
    auto &registry = LC32ScalarCallbacks();
    const std::lock_guard<std::mutex> lock(registry.mutex);
    for(; cls; cls = class_getSuperclass(cls)) {
        const auto owner = registry.classes.find(cls);
        if(owner == registry.classes.end()) continue;
        const auto method = owner->second.find(selector);
        if(method == owner->second.end()) continue;
        signature = method->second;
        return true;
    }
    return false;
}

static u64 LC32ScalarIntegerBits(char kind, u64 bits) {
    switch(kind) {
        case 'B': return (uint8_t)bits != 0;
        case 'c': return (u64)(int64_t)(int8_t)bits;
        case 's': return (u64)(int64_t)(int16_t)bits;
        case 'i': case 'l': return (u64)(int64_t)(int32_t)bits;
        case 'C': return (uint8_t)bits;
        case 'S': return (uint16_t)bits;
        case 'I': case 'L': return (u32)bits;
        default: return bits;
    }
}

static u64 LC32ScalarFloatingBits(char from, char to, u64 bits) {
    if(from == to) return to == 'f' ? (u32)bits : bits;
    u64 result = 0;
    if(to == 'f') {
        const float value = (float)LC32GuestDoubleReturn(bits);
        memcpy(&result, &value, sizeof(value));
    } else {
        const double value = (double)LC32GuestFloatReturn(bits);
        memcpy(&result, &value, sizeof(value));
    }
    return result;
}

extern "C" u64 LC32InvokeGuestSelectorScalarFrame(
        const LC32ScalarCallbackFrame *frame) {
    id self = (id)frame->integers[0];
    SEL selector = (SEL)frame->integers[1];
    LC32ScalarCallbackSignature signature;
    if(!LC32FindScalarCallback(object_getClass(self), selector, signature)) {
        [NSException raise:NSInternalInconsistencyException
            format:@"LC32: missing scalar callback metadata for %s", sel_getName(selector)];
    }
    LC32TraceGuestMethodCallback(self, selector);
    const bool registered = Dynarmic_guest_thread_is_registered();
    if(!registered && signature.guestReturn != 'v') {
        fprintf(stderr, "LC32: cannot relay non-void scalar callback %s on a foreign thread\n",
            sel_getName(selector));
        return 0;
    }
    if(!registered && signature.count > LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        fprintf(stderr, "LC32: too many arguments for foreign scalar callback %s\n",
            sel_getName(selector));
        return 0;
    }
    const u32 guestSelf = registered ? [self guest_self] : [self guest_selfOrNull];
    const u32 guestSelector = registered
        ? guest_sel_registerName(sel_getName(selector))
        : LC32LookupGuestSelectorMapping(selector);
    /* A mirror whose guest object was destroyed by a direct -dealloc keeps
     * receiving native callbacks; answer them like a nil receiver. */
    if(!guestSelf && LC32GuestMirrorIsRetiring(self)) return 0;
    if(!guestSelf || !guestSelector) {
        [NSException raise:NSInternalInconsistencyException
            format:@"LC32: missing guest scalar callback target for %s", sel_getName(selector)];
    }

    u32 words[14] = {guestSelf, guestSelector};
    size_t wordCount = 2, integerSlot = 2, floatingSlot = 0;
    LC32GuestBlockCallbackDescriptor callback = {};
    callback.kind = LC32GuestBlockCallbackKindSelector;
    callback.guestBlock = guestSelf;
    callback.guestInvoke = guestSelector;
    callback.resultKind = LC32GuestBlockValueVoid;
    callback.argumentCount = signature.count;
    std::array<LC32HostInvocationReceiverGuard, 7> leases;
    for(unsigned index = 0; index < signature.count; ++index) {
        const char guestKind = signature.guestArguments[index];
        const char hostKind = signature.hostArguments[index];
        const bool floating = hostKind == 'f' || hostKind == 'd';
        const u64 input = floating ? frame->floating[floatingSlot++]
            : frame->integers[integerSlot++];
        u64 bits = input;
        uint32_t valueKind = (guestKind == 'q' || guestKind == 'Q' || guestKind == 'd')
            ? LC32GuestBlockValueUnsigned64 : LC32GuestBlockValueUnsigned32;
        if(floating) {
            bits = LC32ScalarFloatingBits(hostKind, guestKind, input);
        } else if(guestKind == '@' || guestKind == '#') {
            if(registered) {
                bits = input ? [(id)input guest_self] : 0;
            } else {
                leases[index].adoptRetained(objc_retain((id)input));
                valueKind = LC32GuestBlockValueObject;
            }
        } else if(guestKind == ':') {
            bits = !input ? 0 : registered
                ? guest_sel_registerName(sel_getName((SEL)input))
                : LC32LookupGuestSelectorMapping((SEL)input);
            if(input && !bits) {
                fprintf(stderr, "LC32: unmapped selector argument in scalar callback %s\n",
                    sel_getName(selector));
                return 0;
            }
        } else {
            bits = LC32ScalarIntegerBits(guestKind,
                LC32ScalarIntegerBits(hostKind, input));
        }
        if(registered) {
            words[wordCount++] = (u32)bits;
            if(valueKind == LC32GuestBlockValueUnsigned64)
                words[wordCount++] = (u32)(bits >> 32);
        } else {
            callback.arguments[index].kind = valueKind;
            callback.arguments[index].value = bits;
        }
    }
    if(!registered) {
        leases[6].adoptRetained(objc_retain(self));
        if(!Dynarmic_submit_guest_selector_callback(&callback)) {
            fprintf(stderr, "LC32: cannot relay scalar callback %s on a foreign thread\n",
                sel_getName(selector));
        }
        return 0;
    }
    const u64 result = guest_objc_msgSend((int)wordCount, words);
    if(signature.guestReturn == 'v') return 0;
    if(signature.guestReturn == 'f' || signature.guestReturn == 'd')
        return LC32ScalarFloatingBits(signature.guestReturn, signature.hostReturn, result);
    if(signature.guestReturn == ':') return result ? LC32GetHostSelector((u32)result) : 0;
    if(signature.guestReturn == '@' || signature.guestReturn == '#') {
        char type[] = {signature.guestReturn, 0};
        return LC32GuestToHostReturnType(type, result);
    }
    return LC32ScalarIntegerBits(signature.hostReturn,
        LC32ScalarIntegerBits(signature.guestReturn, result));
}

// Aggregate callbacks use the same captured register banks as scalar callbacks.
// Unlike a typed CGRect IMP, this also handles mixed object/struct/integer
// signatures, native stack spills and structs passed indirectly by ARM64.
struct LC32AggregateCallbackValue {
    char kind = 0;
    LC32PODType pod = {};
};
struct LC32AggregateCallbackSignature {
    char guestReturn = 0, hostReturn = 0;
    std::vector<LC32AggregateCallbackValue> guest, host;
};
struct LC32AggregateCallbackRegistry {
    std::mutex mutex;
    std::unordered_map<Class,
        std::unordered_map<SEL, LC32AggregateCallbackSignature>> classes;
};
static LC32AggregateCallbackRegistry &LC32AggregateCallbacks() {
    static auto *registry = new LC32AggregateCallbackRegistry;
    return *registry;
}
extern "C" void LC32InvokeGuestSelectorAggregates(void);

static bool LC32ScanAggregateCallbackTypes(const char *types, bool native,
        char &result, std::vector<LC32AggregateCallbackValue> &arguments) {
    if(!types) return false;
    const size_t length = strnlen(types, 4096);
    if(length == 4096 || !memchr(types, '{', length)) return false;
    const char *p = types;
    unsigned index = 0;
    while(*p) {
        while(*p && strchr("rnNoORVA", *p)) ++p;
        LC32AggregateCallbackValue value;
        value.kind = *p;
        if(value.kind == '{' && index >= 3) {
            if(!LC32PODParse(&p, native, 0, &value.pod)) return false;
        } else {
            if(!*p || (!strchr("BcCsSiIlLqQfd@#:", *p) && !(index == 0 && *p == 'v')))
                return false;
            ++p;
            if(value.kind == '@') {
                if(*p == '?') return false;
                if(*p == '"') {
                    ++p;
                    while(*p && *p != '"') ++p;
                    if(*p++ != '"') return false;
                }
            }
        }
        if(index == 0) result = value.kind;
        else if(index == 1 && value.kind != '@' && value.kind != '#') return false;
        else if(index == 2 && value.kind != ':') return false;
        else if(index >= 3) {
            if(arguments.size() == 32) return false;
            arguments.push_back(value);
        }
        if(*p == '+' || *p == '-') {
            ++p;
            if(*p < '0' || *p > '9') return false;
        }
        while(*p >= '0' && *p <= '9') ++p;
        ++index;
    }
    return index >= 3;
}

static bool LC32ParseAggregateCallbackSignature(const char *guestTypes,
        const char *hostTypes, LC32AggregateCallbackSignature &output) {
    LC32AggregateCallbackSignature signature;
    if(!LC32ScanAggregateCallbackTypes(guestTypes, false, signature.guestReturn, signature.guest) ||
       !LC32ScanAggregateCallbackTypes(hostTypes, true, signature.hostReturn, signature.host) ||
       !LC32ScalarKindsMatch(signature.guestReturn, signature.hostReturn) ||
       signature.guest.size() != signature.host.size()) return false;
    for(size_t i = 0; i < signature.guest.size(); ++i) {
        const auto &guest = signature.guest[i], &host = signature.host[i];
        if(guest.kind == '{' && host.kind == '{') {
            if(guest.pod.count != host.pod.count) return false;
            for(unsigned j = 0; j < guest.pod.count; ++j)
                if(!LC32ScalarKindsMatch(guest.pod.fields[j].kind, host.pod.fields[j].kind))
                    return false;
        } else if(!LC32ScalarKindsMatch(guest.kind, host.kind)) return false;
    }
    output = std::move(signature);
    return true;
}

static u64 LC32ConvertCallbackNumber(char from, char to, u64 bits) {
    return from == 'f' || from == 'd' ? LC32ScalarFloatingBits(from, to, bits)
        : LC32ScalarIntegerBits(to, LC32ScalarIntegerBits(from, bits));
}

extern "C" u64 LC32InvokeGuestSelectorAggregateFrame(
        const LC32ScalarCallbackFrame *frame, const u8 *stack) {
    id self = (id)frame->integers[0];
    SEL selector = (SEL)frame->integers[1];
    LC32AggregateCallbackSignature signature;
    auto &registry = LC32AggregateCallbacks();
    {
        const std::lock_guard<std::mutex> lock(registry.mutex);
        for(Class cls = object_getClass(self); cls; cls = class_getSuperclass(cls)) {
            const auto owner = registry.classes.find(cls);
            if(owner == registry.classes.end()) continue;
            const auto method = owner->second.find(selector);
            if(method == owner->second.end()) continue;
            signature = method->second;
            break;
        }
    }
    if(!signature.guestReturn || !Dynarmic_guest_thread_is_registered()) {
        [NSException raise:NSInternalInconsistencyException
            format:@"LC32: aggregate callback %s requires metadata and a guest thread", sel_getName(selector)];
    }
    LC32TraceGuestMethodCallback(self, selector);
    std::vector<u32> words = {[self guest_self], guest_sel_registerName(sel_getName(selector))};
    size_t integerSlot = 2, floatingSlot = 0;
    auto readStack = [&](void *output, unsigned size, unsigned alignment) {
        stack = (const u8 *)((uintptr_t(stack) + alignment - 1) & ~(uintptr_t(alignment) - 1));
        memcpy(output, stack, size);
        stack += size;
    };
    for(size_t i = 0; i < signature.guest.size(); ++i) {
        const auto &guest = signature.guest[i], &host = signature.host[i];
        alignas(16) std::array<u8, LC32PODMaxSize> input = {}, output = {};
        unsigned guestSize = 0;
        if(host.kind == '{') {
            const char hfa = LC32PODHomogeneousFloat(&host.pod);
            if(hfa && floatingSlot + host.pod.count <= 8) {
                for(unsigned j = 0; j < host.pod.count; ++j)
                    memcpy(input.data() + host.pod.fields[j].offset,
                        &frame->floating[floatingSlot++], LC32PODScalarSize(hfa));
            } else if(hfa) {
                floatingSlot = 8;
                readStack(input.data(), host.pod.size, host.pod.alignment);
            } else if(host.pod.size > 16) {
                u64 address = 0;
                if(integerSlot < 8) address = frame->integers[integerSlot++];
                else readStack(&address, 8, 8);
                memcpy(input.data(), (const void *)address, host.pod.size);
            } else {
                const unsigned slots = (host.pod.size + 7) / 8;
                if(integerSlot + slots <= 8) {
                    memcpy(input.data(), &frame->integers[integerSlot], host.pod.size);
                    integerSlot += slots;
                } else {
                    integerSlot = 8;
                    readStack(input.data(), host.pod.size, host.pod.alignment);
                }
            }
            for(unsigned j = 0; j < guest.pod.count; ++j) {
                const auto &from = host.pod.fields[j], &to = guest.pod.fields[j];
                u64 bits = 0;
                memcpy(&bits, input.data() + from.offset, LC32PODScalarSize(from.kind));
                bits = LC32ConvertCallbackNumber(from.kind, to.kind, bits);
                memcpy(output.data() + to.offset, &bits, LC32PODScalarSize(to.kind));
            }
            guestSize = guest.pod.size;
        } else {
            const unsigned size = strchr("@#:", host.kind) ? 8 : LC32PODScalarSize(host.kind);
            const bool floating = host.kind == 'f' || host.kind == 'd';
            u64 bits = 0;
            if(floating && floatingSlot < 8) bits = frame->floating[floatingSlot++];
            else if(!floating && integerSlot < 8) bits = frame->integers[integerSlot++];
            else readStack(&bits, size, size);
            if(guest.kind == '@' || guest.kind == '#') bits = bits ? [(id)bits guest_self] : 0;
            else if(guest.kind == ':') bits = bits ? guest_sel_registerName(sel_getName((SEL)bits)) : 0;
            else bits = LC32ConvertCallbackNumber(host.kind, guest.kind, bits);
            guestSize = strchr("@#:", guest.kind) ? 4 : LC32PODScalarSize(guest.kind);
            // Standalone narrow integers occupy sign/zero-extended ARM32
            // words; narrow fields inside a struct keep their storage width.
            if(guestSize < 4) guestSize = 4;
            memcpy(output.data(), &bits, guestSize);
        }
        const size_t start = words.size();
        words.resize(start + (guestSize + 3) / 4, 0);
        memcpy(words.data() + start, output.data(), guestSize);
    }
    const u64 result = guest_objc_msgSend((int)words.size(), words.data());
    if(signature.guestReturn == 'v') return 0;
    if(signature.guestReturn == ':') return result ? LC32GetHostSelector((u32)result) : 0;
    if(signature.guestReturn == '@' || signature.guestReturn == '#') {
        char type[] = {signature.guestReturn, 0};
        return LC32GuestToHostReturnType(type, result);
    }
    return LC32ConvertCallbackNumber(signature.guestReturn, signature.hostReturn, result);
}

/*
 * Selector names are process-global, while the same selector can refer to a
 * different backing ivar in every class.  Keep each synthetic accessor bound
 * to the class where it was installed and walk the receiver's superclass
 * chain for inherited accessors.
 */
struct LC32GuestIvarBinding {
    std::string name;
    u32 offset = 0;
    char type = '\0';
};

static std::mutex LC32GuestIvarGetterMutex;
static std::unordered_map<Class,
    std::unordered_map<SEL, LC32GuestIvarBinding>>
    LC32GuestIvarBindings;

static void LC32RegisterGuestIvarAccessor(Class cls, SEL selector,
                                           const char *ivarName,
                                           u32 offset, char type) {
    if(!cls || !selector || !ivarName || !*ivarName || !type) return;
    std::lock_guard<std::mutex> lock(LC32GuestIvarGetterMutex);
    LC32GuestIvarBindings[cls][selector] = {
        std::string(ivarName), offset, type
    };
}

static bool LC32GuestIvarBindingForReceiver(
        id receiver, SEL selector, LC32GuestIvarBinding *result) {
    if(!receiver || !selector || !result) return false;
    std::lock_guard<std::mutex> lock(LC32GuestIvarGetterMutex);
    for(Class cls = object_getClass(receiver); cls;
            cls = class_getSuperclass(cls)) {
        auto classIt = LC32GuestIvarBindings.find(cls);
        if(classIt == LC32GuestIvarBindings.end()) continue;
        auto bindingIt = classIt->second.find(selector);
        if(bindingIt == classIt->second.end()) continue;
        *result = bindingIt->second;
        return true;
    }
    return false;
}

static u64 LC32ReadGuestScalarIvar(
        u32 guestObject, const LC32GuestIvarBinding &binding) {
    auto *callbacks = Dynarmic_current_user_callbacks();
    const u32 address = guestObject + binding.offset;
    switch(binding.type) {
        case 'B':
        case 'C': return callbacks->MemoryRead8(address);
        case 'c': return (u64)(int64_t)(int8_t)
            callbacks->MemoryRead8(address);
        case 'S': return callbacks->MemoryRead16(address);
        case 's': return (u64)(int64_t)(int16_t)
            callbacks->MemoryRead16(address);
        case 'I':
        case 'f':
        case 'L': return callbacks->MemoryRead32(address);
        case 'i':
        case 'l': return (u64)(int64_t)(int32_t)
            callbacks->MemoryRead32(address);
        case 'Q':
        case 'd': return callbacks->MemoryRead64(address);
        case 'q': return (u64)(int64_t)callbacks->MemoryRead64(address);
        default: return 0;
    }
}

static void LC32WriteGuestScalarIvar(
        u32 guestObject, const LC32GuestIvarBinding &binding, u64 value) {
    auto *callbacks = Dynarmic_current_user_callbacks();
    const u32 address = guestObject + binding.offset;
    switch(binding.type) {
        case 'B':
        case 'C':
        case 'c': callbacks->MemoryWrite8(address, (u8)value); break;
        case 'S':
        case 's': callbacks->MemoryWrite16(address, (u16)value); break;
        case 'I':
        case 'L':
        case 'f':
        case 'i':
        case 'l': callbacks->MemoryWrite32(address, (u32)value); break;
        case 'Q':
        case 'd':
        case 'q': callbacks->MemoryWrite64(address, value); break;
        default: break;
    }
}

/* A retired mirror (its guest object was destroyed by a direct -dealloc)
 * has no guest receiver; its synthesized ivar accessors act on nil. */
void LC32SetGuestScalarIvar(id self, SEL _cmd, u64 value) {
    LC32GuestIvarBinding binding;
    if(!LC32GuestIvarBindingForReceiver(self, _cmd, &binding)) return;
    const u32 guestSelf = [self guest_self];
    if(!guestSelf) return;
    LC32WriteGuestScalarIvar(guestSelf, binding, value);
}

void LC32SetGuestNSObjectIvar(id self, SEL _cmd, id value) {
    LC32GuestIvarBinding binding;
    if(!LC32GuestIvarBindingForReceiver(self, _cmd, &binding)) return;
    const u32 guestSelf = [self guest_self];
    if(!guestSelf) return;
    guest_object_setInstanceVariableWithStrongDefault(
        guestSelf, binding.name.c_str(), (u32)(u64)[value guest_self]);
}

id LC32GetGuestNSObjectIvar(id self, SEL _cmd) {
    LC32GuestIvarBinding binding;
    if(!LC32GuestIvarBindingForReceiver(self, _cmd, &binding)) return nil;
    const u32 guestSelf = [self guest_self];
    if(!guestSelf) return nil;
    u32 guestValue = 0;
    guest_object_getInstanceVariable(guestSelf, binding.name.c_str(),
                                     &guestValue);
    if(!guestValue) return nil;
    /* Resolve the guest object to its native peer (creating one if needed). */
    return (id)LC32GuestToHostReturnType((char *)"@", guestValue);
}

u64 LC32GetGuestScalarIvar(id self, SEL _cmd) {
    LC32GuestIvarBinding binding;
    if(!LC32GuestIvarBindingForReceiver(self, _cmd, &binding)) return 0;
    const u32 guestSelf = [self guest_self];
    if(!guestSelf) return 0;
    return LC32ReadGuestScalarIvar(guestSelf, binding);
}

// Native KVC uses FP registers for these accessors, unlike the integer IMPs.
// Copy the bits without widening guest float storage (including CGFloat).
template<typename T>
static void LC32SetGuestFloatingIvar(id self, SEL _cmd, T value) {
    u64 bits = 0;
    memcpy(&bits, &value, sizeof(value));
    LC32SetGuestScalarIvar(self, _cmd, bits);
}

template<typename T>
static T LC32GetGuestFloatingIvar(id self, SEL _cmd) {
    const u64 bits = LC32GetGuestScalarIvar(self, _cmd);
    T value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

u32 guest_dlsym(const char *host_name) {
    DynarmicGuestStackString guest_name(host_name);
    u32 args[] = {(u32)(u64)RTLD_DEFAULT, guest_name.guestPtr};
    return LC32InvokeGuestC(sharedHandle.guest_dlsym, false, sizeof(args)/sizeof(*args), args);
}

u32 guest_free(u32 guest_ptr) {
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "free");
    if(!guestPtr) {
        fprintf(stderr,
            "LC32: cannot release guest allocation because free is missing\n");
        return 0;
    }
    u32 args[] = {guest_ptr};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

// These class_copy*List shims are pretty much the same
u32 guest_class_copyIvarList(u32 guest_cls, unsigned int *outCount) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_copyIvarList");
    u32 guest_outCount = threadHandle.jit->Regs()[Reg::SP] -= sizeof(u32);
    u32 args[] = {guest_cls, guest_outCount};
    u32 result = LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
    *outCount = Dynarmic_current_user_callbacks()->MemoryRead32(guest_outCount);
    threadHandle.jit->Regs()[Reg::SP] += sizeof(u32);
    return result;
}
u32 guest_class_copyMethodList(u32 guest_cls, unsigned int *outCount) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_copyMethodList");
    u32 guest_outCount = threadHandle.jit->Regs()[Reg::SP] -= sizeof(u32);
    u32 args[] = {guest_cls, guest_outCount};
    u32 result = LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
    *outCount = Dynarmic_current_user_callbacks()->MemoryRead32(guest_outCount);
    threadHandle.jit->Regs()[Reg::SP] += sizeof(u32);
    return result;
}
u32 guest_class_copyProtocolList(u32 guest_cls, unsigned int *outCount) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_copyProtocolList");
    u32 guest_outCount = threadHandle.jit->Regs()[Reg::SP] -= sizeof(u32);
    u32 args[] = {guest_cls, guest_outCount};
    u32 result = LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
    *outCount = Dynarmic_current_user_callbacks()->MemoryRead32(guest_outCount);
    threadHandle.jit->Regs()[Reg::SP] += sizeof(u32);
    return result;
}

u32 guest_class_createInstance(u32 guest_cls, u32 extraBytes) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_createInstance");
    u32 args[] = {guest_cls, extraBytes};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

u32 guest_class_getClassMethod(u32 guest_cls, u32 guest_sel) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_getClassMethod");
    u32 args[] = {guest_cls, guest_sel};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

u32 guest_class_getInstanceMethod(u32 guest_cls, u32 guest_sel) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_getInstanceMethod");
    u32 args[] = {guest_cls, guest_sel};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

static BOOL LC32InvokeGuestRespondsToSelector(id self, SEL command, SEL selector) {
    if(LC32InvokeGuestSelector(self, command, (u64)selector, 0, 0, 0, 0, 0))
        return YES;
    if(!selector || !Dynarmic_guest_thread_is_registered()) return NO;

    Class mirrorClass = object_getClass(self);
    Class nativeClass = mirrorClass;
    while(nativeClass && [(id)nativeClass isGuestClass])
        nativeClass = class_getSuperclass(nativeClass);
    if(!nativeClass || !class_getInstanceMethod(nativeClass, selector)) return NO;

    // An old guest override commonly delegates to its old NSObject runtime,
    // which cannot see newer native superclass methods (e.g. UIKit's table
    // selection callbacks). Preserve those methods for native callers only.
    // If the guest knows the method, its deliberate NO must still win.
    const u32 guestSelector = guest_sel_registerName(sel_getName(selector));
    return !guest_class_getInstanceMethod([(id)mirrorClass guest_self], guestSelector);
}

u32 guest_class_getName(u32 guest_cls) {
    if(!threadHandle.jit) return false;
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "class_getName");
    u32 args[] = {guest_cls};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

u32 guest_class_getSuperclass(u32 guest_cls) {
    if(!guest_cls) return 0;
    return Dynarmic_current_user_callbacks()->MemoryRead32(guest_cls + 4);
}

u32 guest_ivar_getName(u32 guest_ivar) {
    return Dynarmic_current_user_callbacks()->MemoryRead32(guest_ivar + sizeof(u32[1]));
}

u32 guest_ivar_getTypeEncoding(u32 guest_ivar) {
    return Dynarmic_current_user_callbacks()->MemoryRead32(guest_ivar + sizeof(u32[2]));
}

u32 guest_object_getClass(u32 guest_obj) {
    if(!guest_obj) return 0;
    return Dynarmic_current_user_callbacks()->MemoryRead32(guest_obj);
}

u32 guest_object_setInstanceVariableWithStrongDefault(
        u32 guest_obj, const char *host_name, u32 newValue) {
    static std::atomic<u32> cache{0};
    // Synthetic accessors stand in for KVC's direct-ivar assignment. Bare
    // MRC outlets own their value; ordinary object_setInstanceVariable does
    // not retain them. The strong-default variant also respects ARC layouts
    // (including weak and unsafe-unretained ivars) and balances replacement.
    const u32 guestPtr = LC32CachedGuestSymbol(
        cache, "object_setInstanceVariableWithStrongDefault");
    DynarmicGuestStackString guest_name(host_name);
    u32 args[] = {guest_obj, guest_name.guestPtr, newValue};
    return LC32InvokeGuestC(guestPtr, false, sizeof(args)/sizeof(*args), args);
}

u32 guest_object_getInstanceVariable(u32 guest_obj, const char *host_name, u32 *outValue) {
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(
        cache, "object_getInstanceVariable");
    DynarmicGuestStackString guest_name(host_name);
    /* ARM32 object_getInstanceVariable writes one pointer-sized value; zero
     * the whole slot so unread upper bytes never leak stack garbage. */
    u32 guest_outValue = threadHandle.jit->Regs()[Reg::SP] -= sizeof(u64);
    const u64 zero = 0;
    Dynarmic_mem_1write(guest_outValue, sizeof(zero),
                        const_cast<char *>(
                            reinterpret_cast<const char *>(&zero)));
    u32 args[] = {guest_obj, guest_name.guestPtr, guest_outValue};
    const u32 result = LC32InvokeGuestC(
        guestPtr, false, sizeof(args)/sizeof(*args), args);
    if(outValue) {
        *outValue = Dynarmic_current_user_callbacks()->MemoryRead32(
            guest_outValue);
    }
    threadHandle.jit->Regs()[Reg::SP] += sizeof(u64);
    return result;
}

u32 guest_protocol_getName(u32 guest_protocol) {
    return Dynarmic_current_user_callbacks()->MemoryRead32(guest_protocol + sizeof(u32[1]));
}

namespace {

struct LC32GuestSelectorRegistry {
    std::mutex mutex;
    std::unordered_map<SEL, u32> selectors;
};

struct LC32GuestClassRegistry {
    std::mutex mutex;
    std::unordered_map<std::string, u32> classes;
};

static LC32GuestSelectorRegistry& LC32GuestSelectorRegistryInstance() {
    /* Guest and host selectors are permanent for the process.  Keep this
     * registry alive through shutdown as well: native thread teardown can
     * still release bridged objects after LC32RunGuest has returned. */
    static auto *registry = new LC32GuestSelectorRegistry;
    return *registry;
}

void LC32RegisterGuestSelectorMapping(
        SEL hostSelector, u32 guestSelector) {
    if(!hostSelector || !guestSelector) return;
    LC32GuestSelectorRegistry &registry =
        LC32GuestSelectorRegistryInstance();
    std::lock_guard<std::mutex> lock(registry.mutex);
    const auto result = registry.selectors.emplace(
        hostSelector, guestSelector);
    if(!result.second && result.first->second != guestSelector) {
        fprintf(stderr,
            "LC32: conflicting guest selectors for %s: 0x%x and 0x%x\n",
            sel_getName(hostSelector), result.first->second,
            guestSelector);
    }
}

u32 LC32LookupGuestSelectorMapping(SEL hostSelector) {
    if(!hostSelector) return 0;
    LC32GuestSelectorRegistry &registry =
        LC32GuestSelectorRegistryInstance();
    std::lock_guard<std::mutex> lock(registry.mutex);
    const auto iterator = registry.selectors.find(hostSelector);
    return iterator != registry.selectors.end()
        ? iterator->second
        : 0;
}

static LC32GuestClassRegistry& LC32GuestClassRegistryInstance() {
    /* Objective-C class objects, like selectors, are never deallocated. */
    static auto *registry = new LC32GuestClassRegistry;
    return *registry;
}

}  // namespace

u32 guest_sel_registerName(const char *host_name) {
    if(!host_name) return 0;

    const SEL hostSelector = sel_registerName(host_name);
    const u32 existing = LC32LookupGuestSelectorMapping(hostSelector);
    if(existing) return existing;
    if(!Dynarmic_guest_thread_is_registered()) return 0;

    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "sel_registerName");
    if(!guestPtr) return 0;
    DynarmicGuestStackString guest_name(host_name);
    u32 args[] = {guest_name.guestPtr};
    const u32 guestSelector = LC32InvokeGuestC(
        guestPtr, false, sizeof(args)/sizeof(*args), args);
    if(!guestSelector) return 0;

    /* Never hold the registry across guest execution: registering a selector
     * can synchronously re-enter the bridge.  Concurrent registration of the
     * same name is harmless and must resolve to the same permanent selector. */
    LC32RegisterGuestSelectorMapping(hostSelector, guestSelector);
    return LC32LookupGuestSelectorMapping(hostSelector);
}

//if(!guestPtr) guestPtr = guest_dlsym("LC32TestHostToGuestCall");
//u32 args[] = {0x40404040, 0x41414141, 0x42424242, 0x43434343, 0x44444444, 0x45454545, 0x46464646, 0x47474747};
u32 guest_objc_getClass(const char *name) {
    if(!name || !threadHandle.jit) return 0;

    LC32GuestClassRegistry &registry =
        LC32GuestClassRegistryInstance();
    {
        std::lock_guard<std::mutex> lock(registry.mutex);
        const auto iterator = registry.classes.find(name);
        if(iterator != registry.classes.end()) return iterator->second;
    }

    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "objc_getClass");
    if(!guestPtr) return 0;

    DynarmicGuestStackString guest_name(name);
    u32 args[] = {guest_name.guestPtr};
    const u32 guestClass = LC32InvokeGuestC(
        guestPtr, false, sizeof(args)/sizeof(*args), args);
    if(!guestClass) return 0;

    /* Cache only successful lookups. A class which is absent now may still be
     * registered later by a guest image or dynamic resolver. */
    std::lock_guard<std::mutex> lock(registry.mutex);
    const auto result = registry.classes.emplace(name, guestClass);
    return result.first->second;
}

static Class LC32PublishGuestMirrorClass(u32 guest_outClass,
                                         const char *name);

Class guest_objc_getClass_retHostClass(const char *name) {
    // Get the guest class pointer
    u32 guest_outClass = guest_objc_getClass(name);
    if(!guest_outClass) return nil;
    return LC32PublishGuestMirrorClass(guest_outClass, name);
}

/*
 * Guest and native classes pair by name. An old app may define a class under
 * a name that a later iOS gave to an unrelated native class: Prince of Persia
 * Classic's GCController is its Game Center UIViewController, while
 * GameController.framework's GCController is an NSObject. The guest object
 * would then be bridged as the native class (-setWantsFullScreenLayout:
 * unrecognized at launch). Classes of the guest system frameworks are shims
 * for the native classes of the same name and must keep pairing with them;
 * only a class loaded from the app's own images gets a separate native mirror
 * under a prefixed name. Results are cached per native class.
 */
static constexpr char LC32GuestAppClassAliasPrefix[] = "LC32GuestApp_";

static bool LC32GuestClassComesFromApp(u32 guestClass, std::string &image) {
    static std::atomic<u32> cache{0};
    const u32 function = LC32CachedGuestSymbol(cache, "class_getImageName");
    if(!function) return false;
    u32 args[] = {guestClass};
    const u32 guestPath = LC32InvokeGuestC(
        function, false, sizeof(args) / sizeof(*args), args);
    if(!guestPath) return false;
    DynarmicHostString path(guestPath);
    if(!path.hostPtr) return false;
    image = path.hostPtr;
    return image.find("/System/Library/") == std::string::npos &&
        image.find("/usr/lib/") == std::string::npos;
}

static Class LC32HostClassForGuestNamedClass(Class nativeClass,
                                             const char *name,
                                             u32 guestClass) {
    if(!nativeClass || !name ||
            ((NSNumber *)objc_getAssociatedObject(
                (id)nativeClass, kGuestClass)).boolValue)
        return nativeClass;

    static std::shared_mutex mutex;
    static auto *resolved = new std::unordered_map<Class, Class>;
    {
        std::shared_lock<std::shared_mutex> lock(mutex);
        const auto found = resolved->find(nativeClass);
        if(found != resolved->end()) return found->second;
    }

    if(!guestClass) guestClass = guest_objc_getClass(name);
    // Without a guest class (or a guest thread to ask) nothing is decided.
    if(!guestClass) return nativeClass;

    Class result = nativeClass;
    std::string image;
    if(LC32GuestClassComesFromApp(guestClass, image)) {
        const std::string alias =
            std::string(LC32GuestAppClassAliasPrefix) + name;
        if(Class mirror = LC32PublishGuestMirrorClass(
                guestClass, alias.c_str())) {
            fprintf(stderr,
                "LC32: app class %s (%s) shares its name with a native "
                "class; bridged as %s\n",
                name, image.c_str(), alias.c_str());
            result = mirror;
        }
    }

    std::unique_lock<std::shared_mutex> lock(mutex);
    return resolved->emplace(nativeClass, result).first->second;
}

/* For guest class names that native code resolves itself (the principal and
 * delegate class names UIApplicationMain receives). */
NSString *LC32HostClassNameForGuestClassName(NSString *name) {
    if(!name) return nil;
    const char *guestName = name.UTF8String;
    Class nativeClass = objc_getClass(guestName);
    Class hostClass = LC32HostClassForGuestNamedClass(
        nativeClass, guestName, 0);
    return hostClass && hostClass != nativeClass
        ? @(class_getName(hostClass)) : name;
}

static Class LC32PublishGuestMirrorClass(u32 guest_outClass,
                                         const char *name) {
    // Now that we will be recursively resolving subclass
    Class subclass;
    u32 guest_superclass = guest_class_getSuperclass(guest_outClass);
    DynarmicHostString superclassName(guest_class_getName(guest_superclass));
    subclass = LC32HostClassForGuestNamedClass(
        objc_getClass(superclassName.hostPtr), superclassName.hostPtr,
        guest_superclass);
    if(!subclass) return nil;

    /* allocateClassPair does not reserve the name until registerClassPair.
     * Concurrent guest threads must share one fully prepared native class.
     * Resolve the superclass first; metadata preparation may recursively
     * resolve other guest classes on this thread. lookUpClass deliberately
     * bypasses the missing-class hook when rechecking under the lock. */
    static std::recursive_mutex publicationMutex;
    std::lock_guard<std::recursive_mutex> lock(publicationMutex);
    if(Class existing = objc_lookUpClass(name)) return existing;

    // Now we can construct the class
    Class outClass = objc_allocateClassPair(subclass, name, 0);
    if(!outClass) return nil;
    /*
     * Install custom reference counting before any message can realize this
     * class. libobjc caches whether objc_retain/objc_release may use their
     * root fast paths; adding -release after realization can otherwise let a
     * native ARC release bypass LC32GuestMirrorRelease and strand a live weak
     * mapping to freed storage.
     */
    LC32InstallGuestMirrorReferenceCounting(outClass);
    Class metaClass = object_getClass(outClass);
    const u32 guest_metaClass = guest_object_getClass(guest_outClass);
    /*
     * Attach bridge metadata via the C runtime without sending ObjC messages
     * to the unregistered class pair. Messaging outClass before
     * objc_registerClassPair realizes and initializes it prematurely, before
     * its guest_self, isGuestClass, methods, and registration are ready.
     */
    objc_setAssociatedObject((id)outClass, kGuestSelf, @(guest_outClass),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32OperationTraceLiveObject("reverse-map-set", (id)outClass, guest_outClass);
    objc_setAssociatedObject((id)metaClass, kGuestSelf, @(guest_metaClass),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32OperationTraceLiveObject(
        "reverse-map-set", (id)metaClass, guest_metaClass);
    objc_setAssociatedObject((id)outClass, kGuestClass, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject((id)metaClass, kGuestClass, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // resolve methods and register a dynamic resolver
    [LC32ObjCMethodResolver registerClass:outClass
                               guestClass:guest_outClass
                           guestMetaClass:guest_metaClass];
    LC32UIKitPrepareGuestClass(outClass);
    // Publish only after all bridge metadata is ready.
    objc_registerClassPair(outClass);
    return outClass;
}

static u64 LC32GuestObjCMsgSendWithoutDeferredReleases(
        int argc, u32 *args) {
#ifdef LC32_TRACE_GUEST_OBJC_MSGSEND
    if(argc >= 2 && args != nullptr) {
        bool trace = args[1] == 0;
#ifdef LC32_TRACE_GUEST_OBJC_RECEIVER
        trace = trace || args[0] ==
            static_cast<u32>(LC32_TRACE_GUEST_OBJC_RECEIVER);
#endif
        if(trace) {
            fprintf(stderr,
                "LC32 guest objc_msgSend trace: receiver=0x%08x "
                "selector=0x%08x argc=%d host_thread=%u caller=%p\n",
                args[0], args[1], argc,
                pthread_mach_thread_np(pthread_self()),
                __builtin_return_address(0));
        }
    }
#endif
    static std::atomic<u32> cache{0};
    const u32 guestPtr = LC32CachedGuestSymbol(cache, "objc_msgSend");
    return LC32InvokeGuestC(guestPtr, true, argc, args);
}

extern "C" int LC32CoreGraphicsEnterGuestCallback(void);
extern "C" void LC32CoreGraphicsLeaveGuestCallback(int depth);

namespace {
struct LC32GuestCallbackGraphicsScope {
    const int depth = LC32CoreGraphicsEnterGuestCallback();
    ~LC32GuestCallbackGraphicsScope() {
        LC32CoreGraphicsLeaveGuestCallback(depth);
    }
};
} // namespace

u64 guest_objc_msgSend(int argc, u32 *args) {
    LC32DrainDeferredGuestPinReleases();
    LC32GuestCallbackGraphicsScope graphicsScope;
    return LC32GuestObjCMsgSendWithoutDeferredReleases(argc, args);
}

/*
 * Native collections retain a dynamically mirrored host object without
 * touching the ARM32 object's retain count. Keep one guest-only +1 alive for
 * exactly as long as the host mirror rather than trying to mirror every host
 * retain/release. Ordinary guest ownership operations continue to mirror
 * their corresponding native ownership operations.
 */
enum class LC32GuestReleaseKind : uint8_t {
    LifetimePin,
    LogicalOwnership,
    OrdinaryOwnership,
    BlockRuntime,
    GuestMirrorFinalRelease,
};

static bool LC32AdjustGuestReferenceNow(
        u32 guestObject, bool retaining,
        LC32GuestReleaseKind releaseKind =
            LC32GuestReleaseKind::LifetimePin) {
    assert(releaseKind !=
           LC32GuestReleaseKind::GuestMirrorFinalRelease);
    if(releaseKind == LC32GuestReleaseKind::BlockRuntime) {
        assert(!retaining);
        static std::atomic<u32> blockRelease{0};
        const u32 releaseFunction = LC32CachedGuestSymbol(
            blockRelease, "_Block_release");
        if(!releaseFunction) {
            fprintf(stderr,
                "LC32: guest _Block_release is unavailable for 0x%x\n",
                guestObject);
            return false;
        }
        u32 args[] = {guestObject};
        (void)LC32InvokeGuestC(releaseFunction, false,
                              sizeof(args) / sizeof(*args), args);
        return true;
    }

    if(!retaining && releaseKind == LC32GuestReleaseKind::LifetimePin) {
        static std::atomic<u32> lifetimePinRelease{0};
        const u32 releaseFunction = LC32CachedGuestSymbol(
            lifetimePinRelease, "LC32ReleaseGuestLifetimePin");
        if(!releaseFunction) {
            fprintf(stderr,
                "LC32: guest lifetime-pin release is unavailable for 0x%x\n",
                guestObject);
            return false;
        }
        u32 args[] = {guestObject};
        return LC32InvokeGuestC(releaseFunction, false,
                               sizeof(args) / sizeof(*args), args) != 0;
    }

    static std::atomic<u32> retainSelector{0};
    static std::atomic<u32> releaseSelector{0};
    static std::atomic<u32> logicalReleaseSelector{0};
    static std::atomic<u32> ordinaryReleaseSelector{0};
    u32 selector;
    if(retaining) {
        selector = LC32CachedGuestSelector(
            retainSelector, "LC32_retain");
    } else if(releaseKind == LC32GuestReleaseKind::LogicalOwnership) {
        selector = LC32CachedGuestSelector(
            logicalReleaseSelector,
            "LC32_releaseGuestOwnershipOnly");
    } else if(releaseKind == LC32GuestReleaseKind::OrdinaryOwnership) {
        // Public release is the ownership-bridging implementation after the
        // guest NSObject method exchange. It remains guest-only when no peer
        // exists, and also decrements a peer acquired since scheduling.
        selector = LC32CachedGuestSelector(
            ordinaryReleaseSelector, "release");
    } else {
        selector = LC32CachedGuestSelector(
            releaseSelector, "LC32_release");
    }
    u32 args[] = {guestObject, selector};
    /* A lifetime-pin retain can run while the guest holds its publication
     * writer gate. Draining unrelated deferred releases here may destroy an
     * object whose guest allocation hashes to that same gate stripe and
     * deadlock on the interrupted writer. Internal ownership bookkeeping
     * must not introduce unrelated teardown; public callback entries retain
     * their normal deferred-release drain. */
    LC32GuestObjCMsgSendWithoutDeferredReleases(
        sizeof(args) / sizeof(*args), args);
    return true;
}

struct LC32DeferredGuestRelease {
    u32 guestObject;
    LC32GuestReleaseKind kind;
    u64 retainedHostObject;
    u64 weakRegistryGeneration;
};

static std::mutex& LC32DeferredGuestPinReleaseMutex() {
    // Associated objects can be torn down during process shutdown. Intentionally
    // keep this synchronization state alive until the process exits.
    static std::mutex *mutex = new std::mutex;
    return *mutex;
}

static std::vector<LC32DeferredGuestRelease>&
LC32DeferredGuestPinReleases() {
    static std::vector<LC32DeferredGuestRelease> *releases =
        new std::vector<LC32DeferredGuestRelease>;
    return *releases;
}

static thread_local bool LC32DrainingGuestPinReleases;

/* Set while a host call runs inline from inside the guest JIT (Metal state
 * calls): guest code cannot run then, so a native release that would drop a
 * guest reference is queued like one from a non-guest thread and drained at
 * this thread's next host-to-guest message. */
static thread_local int LC32InlineHostCallDepth;

extern "C" void LC32EnterInlineHostCall(void) { ++LC32InlineHostCallDepth; }
extern "C" void LC32LeaveInlineHostCall(void) { --LC32InlineHostCallDepth; }

static void LC32ReleaseGuestReference(
        u32 guestObject, LC32GuestReleaseKind kind,
        id hostObjectToKeepAlive = nil,
        u64 weakRegistryGeneration = 0) {
    if(threadHandle.jit && threadHandle.cb && !LC32InlineHostCallDepth) {
        if(kind == LC32GuestReleaseKind::LifetimePin) {
            LC32RefreshHostWeakMappingRetiringOwner(
                guestObject, weakRegistryGeneration);
        }
        const bool lifetimePinWasFinal =
            LC32AdjustGuestReferenceNow(guestObject, false, kind);
        if(kind == LC32GuestReleaseKind::LifetimePin &&
           lifetimePinWasFinal) {
            /* Guest root -dealloc removed the guest key before freeing its
             * allocation. Native -dealloc may still be unwinding, so defer
             * final destruction of the detached native-address tombstone. */
            LC32DeferHostWeakMappingRetirementFinalization(
                guestObject, weakRegistryGeneration);
        }
        return;
    }
    if(kind == LC32GuestReleaseKind::BlockRuntime &&
            Dynarmic_submit_guest_block_release(guestObject)) {
        return;
    }

    u64 retainedHostObject = 0;
    if(hostObjectToKeepAlive) {
        LC32ObjCRetainWithoutARC(hostObjectToKeepAlive);
        retainedHostObject = (u64)hostObjectToKeepAlive;
    }

    // The guest reference remains held until a registered guest thread drains
    // this entry. Logical ownership releases also keep the native mirror alive
    // so they can safely clear its reverse mapping before releasing it.
    std::lock_guard<std::mutex> lock(
        LC32DeferredGuestPinReleaseMutex());
    LC32DeferredGuestPinReleases().push_back({
        guestObject, kind, retainedHostObject, weakRegistryGeneration,
    });
}

static void LC32ReleaseGuestPin(u32 guestObject,
                                u64 weakRegistryGeneration) {
    LC32ReleaseGuestReference(
        guestObject, LC32GuestReleaseKind::LifetimePin, nil,
        weakRegistryGeneration);
}

static void LC32ReleaseGuestLogicalOwnership(
        u32 guestObject, id hostObject) {
    LC32ReleaseGuestReference(
        guestObject, LC32GuestReleaseKind::LogicalOwnership,
        hostObject);
}

static void LC32ReleaseGuestOrdinaryOwnership(u32 guestObject) {
    LC32ReleaseGuestReference(
        guestObject, LC32GuestReleaseKind::OrdinaryOwnership);
}

static void LC32DeferGuestMirrorFinalRelease(id hostObject) {
    if(!hostObject) return;

    /* The caller transfers the temporary root guard which is now the mirror's
     * final native +1. Do not retain it again: a registered guest thread will
     * detach the lifetime pin first and consume this exact reference last. */
    std::lock_guard<std::mutex> lock(
        LC32DeferredGuestPinReleaseMutex());
    LC32DeferredGuestPinReleases().push_back({
        0, LC32GuestReleaseKind::GuestMirrorFinalRelease,
        (u64)hostObject, 0,
    });
}

extern "C" u32 LC32CopyGuestBlock(u32 guestBlock) {
    if(!guestBlock || !threadHandle.jit || !threadHandle.cb) return 0;

    static std::atomic<u32> blockCopy{0};
    const u32 copyFunction = LC32CachedGuestSymbol(
        blockCopy, "_Block_copy");
    if(!copyFunction) {
        fprintf(stderr,
            "LC32: guest _Block_copy is unavailable for 0x%x\n",
            guestBlock);
        return 0;
    }
    u32 args[] = {guestBlock};
    return (u32)LC32InvokeGuestC(copyFunction, false,
                                sizeof(args) / sizeof(*args), args);
}

extern "C" void LC32ReleaseGuestBlock(u32 guestBlock) {
    if(!guestBlock) return;
    LC32ReleaseGuestReference(
        guestBlock, LC32GuestReleaseKind::BlockRuntime);
}

static void LC32DrainDeferredGuestPinReleases() {
    if(LC32DrainingGuestPinReleases || LC32InlineHostCallDepth ||
            !threadHandle.jit || !threadHandle.cb) {
        return;
    }

    std::vector<LC32DeferredGuestRelease> pending;
    {
        std::lock_guard<std::mutex> lock(
            LC32DeferredGuestPinReleaseMutex());
        pending.swap(LC32DeferredGuestPinReleases());
    }
    if(pending.empty()) return;

    LC32DrainingGuestPinReleases = true;
    for(const LC32DeferredGuestRelease &release : pending) {
        if(release.kind ==
                LC32GuestReleaseKind::GuestMirrorFinalRelease) {
            LC32RetireGuestMirrorWithTransferredReference(
                (id)release.retainedHostObject);
            continue;
        }
        if(release.kind == LC32GuestReleaseKind::LifetimePin) {
            LC32RefreshHostWeakMappingRetiringOwner(
                release.guestObject, release.weakRegistryGeneration);
        }
        const bool lifetimePinWasFinal = LC32AdjustGuestReferenceNow(
            release.guestObject, false, release.kind);
        if(release.kind == LC32GuestReleaseKind::LifetimePin &&
           lifetimePinWasFinal) {
            LC32FinalizeHostWeakMappingRetirement(
                release.guestObject, release.weakRegistryGeneration);
        }
        if(release.retainedHostObject) {
            LC32ReleaseOwnedHostObject(
                (id)release.retainedHostObject);
        }
    }
    LC32DrainingGuestPinReleases = false;
}

@interface LC32GuestLifetimePin : NSObject {
@public
    u32 guestObject;
    u64 weakRegistryGeneration;
    u64 tracedHostObject;
    const char *tracedClassName;
}
@end

@implementation LC32GuestLifetimePin
- (void)dealloc {
    if(guestObject) {
        LC32MarkHostWeakMappingRetiring(
            guestObject, weakRegistryGeneration,
            LC32HostMappingRetirementProvenance::
                NativePeerDeallocating);
        if(tracedHostObject) {
            LC32OperationTraceDeallocated(
                tracedHostObject, guestObject, tracedClassName);
        }
        LC32ReleaseGuestPin(guestObject, weakRegistryGeneration);
    }
#if !__has_feature(objc_arc)
    [super dealloc];
#endif
}
@end

@interface LC32GuestAutoreleaseToken : NSObject {
@public
    u32 guestObject;
    id hostObject;
}
@end

@implementation LC32GuestAutoreleaseToken
- (void)dealloc {
    if(hostObject) {
        LC32OperationTraceLiveObject(
            "guest-autorelease-drain", hostObject, guestObject);
        // Keep hostObject strongly held while the guest removes its
        // corresponding logical +1 and, if final, clears the host's reverse
        // mapping. The token owns the paired native autorelease operation.
        LC32ReleaseGuestLogicalOwnership(guestObject, hostObject);
    } else {
        /*
         * The object was guest-only when autoreleased. Use an ordinary guest
         * release: it remains local if the object was never bridged, or also
         * decrements a peer created before this token drained.
         */
        LC32ReleaseGuestOrdinaryOwnership(guestObject);
    }
#if !__has_feature(objc_arc)
    LC32ReleaseOwnedHostObject(hostObject);
    [super dealloc];
#endif
}
@end

@interface LC32OwnedGuestObjectAnchor : NSObject {
@public
    u32 guestObject;
}
@end

@implementation LC32OwnedGuestObjectAnchor
- (void)dealloc {
    if(guestObject) {
        LC32ReleaseGuestOrdinaryOwnership(guestObject);
    }
#if !__has_feature(objc_arc)
    [super dealloc];
#endif
}
@end

@interface LC32TaggedGuestOwnership : NSObject {
@public
    std::mutex mutex;
    std::unordered_map<u64, u32> members;
    u64 mutationGeneration;
    size_t mutationsSinceReconcile;
}
@end

@implementation LC32TaggedGuestOwnership
- (void)dealloc {
    std::vector<u32> toRelease;
    {
        std::lock_guard<std::mutex> lock(mutex);
        toRelease.reserve(members.size());
        for(const auto &entry : members) {
            if(entry.second) toRelease.push_back(entry.second);
        }
        members.clear();
    }
    for(u32 guestObject : toRelease) {
        LC32ReleaseGuestOrdinaryOwnership(guestObject);
    }
#if !__has_feature(objc_arc)
    [super dealloc];
#endif
}
@end

@interface LC32WeakHostOwnerBox : NSObject {
@public
    LC32NativeWeakSlot weakOwner;
    bool forKeys;
}
@end

@implementation LC32WeakHostOwnerBox
- (void)dealloc {
#if !__has_feature(objc_arc)
    objc_destroyWeak(&weakOwner);
    [super dealloc];
#endif
}
@end

static const void *LC32TaggedGuestOwnershipKey = &LC32TaggedGuestOwnershipKey;
static const void *LC32CollectionRetainingPolicyKey =
    &LC32CollectionRetainingPolicyKey;
static const void *LC32EnumeratorOwnerKey = &LC32EnumeratorOwnerKey;
static const void *LC32CollectionViewOwnerKey = &LC32CollectionViewOwnerKey;

static void LC32AssociateWeakOwnerForKey(
        id target, const void *key, id owner, bool forKeys) {
    if(!target || !owner || object_isClass(target) ||
       LC32HostObjectIsTaggedPointer(target) ||
       object_isClass(owner) || LC32HostObjectIsTaggedPointer(owner)) {
        return;
    }
    LC32WeakHostOwnerBox *box = [LC32WeakHostOwnerBox new];
    box->forKeys = forKeys;
#if __has_feature(objc_arc)
    box->weakOwner = owner;
#else
    if(objc_initWeakOrNil(&box->weakOwner, owner) != owner) {
        [box release];
        return;
    }
#endif
    objc_setAssociatedObject(target, key, box,
        OBJC_ASSOCIATION_RETAIN);
#if !__has_feature(objc_arc)
    [box release];
#endif
}

static id LC32RetainWeakOwnerForKey(
        id target, const void *key, bool *outForKeys) {
    if(!target || object_isClass(target) ||
       LC32HostObjectIsTaggedPointer(target)) {
        return nil;
    }
    LC32WeakHostOwnerBox *box = objc_getAssociatedObject(target, key);
    if(!box) return nil;
    if(outForKeys) *outForKeys = box->forKeys;
#if __has_feature(objc_arc)
    return box->weakOwner;
#else
    return objc_loadWeakRetained(&box->weakOwner);
#endif
}

static void LC32AssociateEnumeratorOwner(
        id enumerator, id owner, bool forKeys) {
    LC32AssociateWeakOwnerForKey(
        enumerator, LC32EnumeratorOwnerKey, owner, forKeys);
}

static id LC32RetainEnumeratorOwner(id enumerator, bool *outForKeys) {
    return LC32RetainWeakOwnerForKey(
        enumerator, LC32EnumeratorOwnerKey, outForKeys);
}

static void LC32AssociateCollectionViewOwner(id view, id owner) {
    LC32AssociateWeakOwnerForKey(
        view, LC32CollectionViewOwnerKey, owner, false);
}

static id LC32RetainCollectionViewOwner(id view) {
    return LC32RetainWeakOwnerForKey(view, LC32CollectionViewOwnerKey, nullptr);
}

static void LC32ScheduleGuestAutoreleaseNow(
        id __unsafe_unretained hostObject, u32 guestObject) {
    if(!guestObject) return;

#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: schedule begin guest=0x%08x "
        "host=%p host_thread=%u\n",
        guestObject, hostObject,
        pthread_mach_thread_np(pthread_self()));
#endif

    if(hostObject) {
        LC32OperationTraceLiveObject(
            "guest-autorelease", hostObject, guestObject);
    }

    LC32GuestAutoreleaseToken *token =
        [LC32GuestAutoreleaseToken new];
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: token allocated guest=0x%08x "
        "token=%p\n",
        guestObject, token);
#endif
    token->guestObject = guestObject;
#if __has_feature(objc_arc)
    token->hostObject = hostObject;
    // Transfer a dedicated +1 to the host autorelease pool. Clearing the ARC
    // local first leaves exactly that transferred ownership outstanding.
    void *retainedToken = (__bridge_retained void *)token;
    token = nil;
    LC32ObjCAutoreleaseWithoutARC((__bridge id)retainedToken);
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: token queued guest=0x%08x "
        "token=%p\n",
        guestObject, retainedToken);
#endif
#else
    token->hostObject = LC32RetainOwnedHostObject(hostObject);
    [token autorelease];
#endif

    if(hostObject) {
        // The token now owns the mirror's existing guest-paired +1. Its
        // eventual destruction releases guest logical ownership first, then
        // this host +1.
        LC32ReleaseOwnedHostObject(hostObject);
    }
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: schedule end guest=0x%08x\n",
        guestObject);
#endif
}

extern "C" u32 LC32ScheduleGuestAutorelease(
        u32 hostLow, u32 hostHigh, u32 guestStackPointer) {
    const u64 hostAddress = hostLow | ((u64)hostHigh << 32);
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: entry host=%p guest_sp=0x%08x "
        "host_thread=%u\n",
        (void *)(uintptr_t)hostAddress, guestStackPointer,
        pthread_mach_thread_np(pthread_self()));
#endif
    // SVC 1002 forwards r2/r3 directly and passes the guest SP as its third
    // native argument. The next ARMv7 vararg (the guest object) is at [SP].
    u32 guestObject = 0;
    if(!Dynarmic_read_guest_memory_checked(
            guestStackPointer, &guestObject, sizeof(guestObject))) {
        guestObject =
            Dynarmic_current_user_callbacks()->MemoryRead32(guestStackPointer);
    }
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: decoded guest=0x%08x from "
        "guest_sp=0x%08x\n",
        guestObject, guestStackPointer);
#endif
    if(!guestObject) return 0;

    LC32HostInvocationReceiverGuard receiverGuard;
    id hostObject = nil;
    if(hostAddress && !LC32AcquireHostInvocationReceiver(
            hostAddress, receiverGuard, &hostObject, false)) {
        /* A Live registry entry can outlast a native peer whose weak slot has
         * already zeroed. Treat that guest autorelease as guest-only; the final
         * guest release will remove the stale exact generation without ever
         * retaining or releasing the former native address. */
        hostObject = nil;
    }
    LC32ScheduleGuestAutoreleaseNow(hostObject, guestObject);
#ifdef LC32_TRACE_AUTORELEASE
    fprintf(stderr,
        "LC32 autorelease trace: return guest=0x%08x\n",
        guestObject);
#endif
    return 0;
}

static void LC32PinGuestObjectToHost(id hostObject, u32 guestObject,
                                     bool retainGuestObject) {
    if(!hostObject || !guestObject) return;
    if(LC32HostObjectIsTaggedPointer(hostObject)) return;

    @synchronized(hostObject) {
        LC32GuestLifetimePin *existing = objc_getAssociatedObject(
            hostObject, LC32GuestLifetimePinKey);
        if(existing) {
            assert(existing->guestObject == guestObject);
            return;
        }

        if(retainGuestObject) {
            assert(threadHandle.jit && threadHandle.cb);
            LC32AdjustGuestReferenceNow(guestObject, true);
        }

        LC32GuestLifetimePin *pin = [LC32GuestLifetimePin new];
        pin->guestObject = guestObject;
        pin->weakRegistryGeneration =
            LC32RegisterHostWeakMapping(hostObject, guestObject);
        assert(pin->weakRegistryGeneration != 0);
        if(LC32OperationTraceEnabled() &&
           LC32HostObjectIsOperation(hostObject)) {
            pin->tracedHostObject = (u64)hostObject;
            pin->tracedClassName = class_getName(object_getClass(hostObject));
            LC32OperationTraceLiveObject(
                retainGuestObject ? "pin-create-retaining-guest"
                                  : "pin-create-adopting-guest",
                hostObject, guestObject);
        }
        objc_setAssociatedObject(hostObject, LC32GuestLifetimePinKey, pin,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
        [pin release];
#endif
    }
}

static std::mutex& LC32GuestMirrorReleaseMutex() {
    /* Native releases of the last two owners may race. Serialize the short
     * root-reference handoff so exactly one caller becomes the retirement
     * owner. Guest destruction itself runs after this lock is released. */
    static std::mutex *mutex = new std::mutex;
    return *mutex;
}

static constexpr const char *LC32GuestMirrorRetiringIvarName =
    "__lc32_host_mirror_retiring_state_7f84d2";

static u8 *LC32GuestMirrorRetiringState(id hostObject) {
    if(!hostObject) return nullptr;
    Ivar ivar = class_getInstanceVariable(
        object_getClass(hostObject), LC32GuestMirrorRetiringIvarName);
    if(!ivar) return nullptr;
    return reinterpret_cast<u8 *>(hostObject) + ivar_getOffset(ivar);
}

static u32 LC32ReleaseNativeProxyOwnership(
        u32 guestObject, u64 hostAddress, bool releaseHostOwnership) {
    std::shared_ptr<LC32HostWeakMappingEntry> entry;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator == registry.entries.end() ||
           iterator->second->expectedHostAddress != hostAddress ||
           iterator->second->state != LC32HostWeakMappingState::Live) {
            return LC32NativeProxyReleaseNotApplicable;
        }
        if(iterator->second->lifetime == LC32HostMappingLifetime::Permanent &&
           iterator->second->immortalOpaqueCF) {
            /* Immortal opaque CF/CG singletons (e.g. DeviceRGB color space)
             * ignore native CFRelease. Keep their single guest proxy alive
             * forever so excess guest releases cannot free and recycle the
             * guest address into an unrelated object. */
            return LC32NativeProxyReleaseHandled;
        }
        if(iterator->second->lifetime != LC32HostMappingLifetime::Pinned ||
           !iterator->second->weakCompatible ||
           !iterator->second->invocationRetainCompatible) {
            return LC32NativeProxyReleaseNotApplicable;
        }
        entry = iterator->second;
    }

    const auto reject = [&]() -> u32 {
        fprintf(stderr,
            "LC32: cannot release native proxy guest=0x%x host=0x%llx "
            "generation=%llu without a live matching lifetime pin\n",
            guestObject, (unsigned long long)hostAddress,
            (unsigned long long)entry->generation);
        return LC32NativeProxyReleaseRejected;
    };

    /* Never inspect a raw native address before an atomic weak promotion.
     * The lease also keeps native deallocation from consuming the guest pin
     * while we decide which part of the guest root count may be released. */
    id __unsafe_unretained hostObject = LC32LoadWeakRetainedHostObject(
        &entry->weakHostObject, (id)(uintptr_t)hostAddress);
    if(!hostObject) return reject();
    LC32HostInvocationReceiverGuard nativeGuard;
    (void)nativeGuard.adoptRetained(hostObject);

    /* Coordinated-root synthesized guest classes retain their existing
     * teardown contract. Native framework objects and native-RR mirrors
     * (such as NSManagedObject subclasses) use this pin-preserving path. */
    if(LC32HostObjectUsesCoordinatedMirrorRR(hostObject)) {
        return LC32NativeProxyReleaseNotApplicable;
    }

    static std::atomic<u32> releasePrimitive{0};
    const u32 guestRelease = LC32CachedGuestSymbol(
        releasePrimitive, "LC32ReleaseGuestNativeProxyOwnership");
    if(!guestRelease) return reject();

    const auto mappingIsCurrent = [&]() {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        return iterator != registry.entries.end() &&
            iterator->second.get() == entry.get() &&
            iterator->second->generation == entry->generation &&
            entry->expectedHostAddress == hostAddress &&
            entry->state == LC32HostWeakMappingState::Live &&
            entry->lifetime == LC32HostMappingLifetime::Pinned &&
            entry->retirementProvenance ==
                LC32HostMappingRetirementProvenance::None;
    };

    /* Use the public peer monitor only to acquire the matching pin. Taking
     * a guest SideTable lock while holding that monitor could deadlock with
     * a guest weak load whose native -retainWeakReference uses the monitor.
     * The pin lease also delays its -dealloc if an association is detached
     * while this release is in flight. Neither lease is destroyed in a lock. */
    LC32HostInvocationReceiverGuard pinGuard;
    LC32GuestLifetimePin *__unsafe_unretained pin = nil;
    @synchronized(hostObject) {
        if(!mappingIsCurrent()) return reject();
        pin = objc_getAssociatedObject(
            hostObject, LC32GuestLifetimePinKey);
        if(!pin || pin->guestObject != guestObject ||
           pin->weakRegistryGeneration != entry->generation) return reject();
        (void)pinGuard.adoptRetained(LC32RetainOwnedHostObject(pin));
    }

    const uint64_t metalMappingSeq = LC32MetalBufferMappingSeq(hostObject);
    u64 guestReleaseStatus = 0;
    {
        std::lock_guard<std::mutex> lock(entry->nativeProxyReleaseMutex);
        if(!mappingIsCurrent() || pin->guestObject != guestObject ||
           pin->weakRegistryGeneration != entry->generation) return reject();
        /* Serialize only the tiny root-counter primitive. Unlike public
         * guest_objc_msgSend, LC32InvokeGuestC does not opportunistically drain
         * unrelated releases, whose callbacks could reenter this private gate.
         * No peer monitor or registry lock spans this bounded guest call. */
        u32 args[] = {guestObject};
        guestReleaseStatus = LC32InvokeGuestC(guestRelease, false, 1, args);
        if(!guestReleaseStatus) return reject();
    }

    /* A +0 native result can have owners invisible to the guest root count.
     * An old caller's excess guest release must still reach native reference
     * counting; it must not destroy the proxy while those owners remain.
     * This does not make native over-release safe: the caller still needs a
     * real native +1 to consume. Neither native release nor final lease
     * destruction may run under the private gate above. */
    if(releaseHostOwnership) {
        LC32GuestHostCallQuiescence quiescence;
        LC32ReleaseOwnedHostObject(hostObject);
        quiescence.finish();
    }

    /* Retire a Metal buffer's guest mapping into the VM epoch queue only when
     * nativeGuard is the sole remaining reference on the host. If a native
     * owner (such as CFMutableArray or an in-flight command buffer) still
     * retains the buffer, leave its guest mapping intact; the pinned proxy
     * stays alive until native deallocation. */
    if(guestReleaseStatus == 2 && metalMappingSeq != 0 &&
       CFGetRetainCount((CFTypeRef)hostObject) == 1) {
        LC32MetalRetireBufferGuestMappingIfSeqMatches(
            hostObject, metalMappingSeq);
    }
    return LC32NativeProxyReleaseHandled;
}

static bool LC32GuestMirrorIsRetiring(id hostObject) {
    u8 *state = LC32GuestMirrorRetiringState(hostObject);
    return state && __atomic_load_n(state, __ATOMIC_ACQUIRE) != 0;
}

static void LC32SetGuestMirrorRetiring(id hostObject, bool retiring) {
    u8 *state = LC32GuestMirrorRetiringState(hostObject);
    assert(state);
    __atomic_store_n(state, retiring ? 1 : 0, __ATOMIC_RELEASE);
}

static bool LC32GuestMirrorPinSnapshot(
        id hostObject, u32 *guestObject, u64 *generation) {
    LC32GuestLifetimePin *pin = objc_getAssociatedObject(
        hostObject, LC32GuestLifetimePinKey);
    if(!pin || !pin->guestObject) return false;
    *guestObject = pin->guestObject;
    *generation = pin->weakRegistryGeneration;
    return true;
}

static bool LC32DetachGuestMirrorPin(
        id hostObject, u32 *guestObject, u64 *generation,
        u64 *tracedHostObject, const char **tracedClassName) {
    @synchronized(hostObject) {
        LC32GuestLifetimePin *pin = objc_getAssociatedObject(
            hostObject, LC32GuestLifetimePinKey);
        if(!pin || !pin->guestObject) return false;

        *guestObject = pin->guestObject;
        *generation = pin->weakRegistryGeneration;
        *tracedHostObject = pin->tracedHostObject;
        *tracedClassName = pin->tracedClassName;

        /* Disarm the associated object's ordinary -dealloc path. Its release
         * may be autorelease-delayed by objc_getAssociatedObject, whereas the
         * coordinated guest release below must finish under the host guard. */
        pin->guestObject = 0;
        pin->weakRegistryGeneration = 0;
        pin->tracedHostObject = 0;
        pin->tracedClassName = nullptr;
        objc_setAssociatedObject(hostObject, LC32GuestLifetimePinKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return true;
    }
}

static void LC32ClearGuestSelfIfEqualWhileSynchronized(
        id hostObject, u32 expectedGuestObject) {
    if(!hostObject || LC32HostObjectIsTaggedPointer(hostObject)) return;
    NSNumber *mappedGuestSelf =
        objc_getAssociatedObject(hostObject, kGuestSelf);
    if(mappedGuestSelf.unsignedLongLongValue != expectedGuestObject) {
        return;
    }
    LC32OperationTraceLiveObject(
        "reverse-map-clear", hostObject, expectedGuestObject);
    objc_setAssociatedObject(hostObject, kGuestSelf, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LC32ClearGuestSelfIfEqual(id hostObject,
                                      u32 expectedGuestObject) {
    if(!hostObject || LC32HostObjectIsTaggedPointer(hostObject)) return;
    @synchronized(hostObject) {
        LC32ClearGuestSelfIfEqualWhileSynchronized(
            hostObject, expectedGuestObject);
    }
}

/* Guest code may send -dealloc directly instead of releasing its last
 * reference: RAGE HD's -[CobaltAppDelegate MovieFinished] does this to its
 * presented movie controller, which iOS 4 tolerated. Root -dealloc then runs
 * while the pair is still Live, because no release reached zero and began a
 * coordinated teardown. The ARM32 allocation is freed as soon as this returns,
 * so forget the pair first. Otherwise the native lifetime pin later releases
 * whatever object reuses that address, and publishing a new peer there is
 * refused as a pinned replacement (an abort in setHost_self:).
 *
 * The native peer is detached, never released: it keeps the references the
 * guest had paired with it, as a dangling owner would leave a native object.
 * A synthesized mirror is also marked retiring so that it neither resolves
 * nor recreates a guest receiver, and releases natively from now on. */
static void LC32ForgetDirectlyDeallocatedGuest(u32 guestObject) {
    if(!guestObject) return;

    const auto isLiveDetachable =
            [guestObject](const std::shared_ptr<LC32HostWeakMappingEntry> &
                              candidate) {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        auto iterator = registry.entries.find(guestObject);
        return iterator != registry.entries.end() &&
            (!candidate || (iterator->second.get() == candidate.get() &&
                            iterator->second->generation ==
                                candidate->generation)) &&
            iterator->second->state == LC32HostWeakMappingState::Live &&
            iterator->second->lifetime !=
                LC32HostMappingLifetime::Permanent &&
            iterator->second->weakCompatible &&
            iterator->second->invocationRetainCompatible;
    };

    std::shared_ptr<LC32HostWeakMappingEntry> entry;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        if(!isLiveDetachable(nullptr)) return;
        entry = registry.entries.find(guestObject)->second;
    }

    /* Never touch a raw native address before an atomic weak promotion. A
     * failed promotion means native teardown already owns this pair. */
    LC32HostInvocationReceiverGuard nativeGuard;
    id __unsafe_unretained hostObject = LC32LoadWeakRetainedHostObject(
        &entry->weakHostObject, (id)(uintptr_t)entry->expectedHostAddress);
    if(!hostObject) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return;
    }
    (void)nativeGuard.adoptRetained(hostObject);
    if((u64)hostObject != entry->expectedHostAddress) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return;
    }

    /* A synthesized mirror is retired first, under the mutex which serializes
     * its release handoff. A racing release either completed its count check
     * and rollback before this, or observes the flag and releases natively;
     * it never clears the flag afterwards. While retiring, guest_self only
     * resolves the existing reverse mapping and never creates a new proxy. */
    const bool mirror = LC32GuestMirrorRetiringState(hostObject) != nullptr;
    bool retiredMirror = false;
    if(mirror) {
        std::lock_guard<std::mutex> lock(LC32GuestMirrorReleaseMutex());
        bool stillLive;
        {
            LC32HostWeakRegistry &registry = LC32HostWeakMappings();
            std::lock_guard<std::mutex> registryLock(registry.mutex);
            stillLive = isLiveDetachable(entry);
        }
        if(stillLive && !LC32GuestMirrorIsRetiring(hostObject)) {
            LC32SetGuestMirrorRetiring(hostObject, true);
            retiredMirror = true;
        }
    }
    if(mirror && !retiredMirror) {
        LC32DeferHostWeakEntryRelease(std::move(entry));
        return;
    }

    std::shared_ptr<LC32HostWeakMappingEntry> removed;
    const char *className = entry->hostClassName;
    bool detachedPin = false;
    /* Same host monitor -> registry lock order as publication and teardown. */
    @synchronized(hostObject) {
        {
            LC32HostWeakRegistry &registry = LC32HostWeakMappings();
            std::lock_guard<std::mutex> lock(registry.mutex);
            if(isLiveDetachable(entry)) {
                auto iterator = registry.entries.find(guestObject);
                iterator->second->state =
                    LC32HostWeakMappingState::Superseded;
                LC32UnindexHostMappingLocked(registry, iterator->second);
                removed = std::move(iterator->second);
                registry.entries.erase(iterator);
            }
        }
        if(removed) {
            LC32GuestLifetimePin *pin = objc_getAssociatedObject(
                hostObject, LC32GuestLifetimePinKey);
            if(pin && pin->guestObject == guestObject &&
               pin->weakRegistryGeneration == removed->generation) {
                /* Disarm first: dropping the association must not release
                 * the guest allocation which is being disposed. */
                pin->guestObject = 0;
                pin->weakRegistryGeneration = 0;
                pin->tracedHostObject = 0;
                pin->tracedClassName = nullptr;
                objc_setAssociatedObject(hostObject,
                    LC32GuestLifetimePinKey, nil,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                detachedPin = true;
            }
            LC32ClearGuestSelfIfEqualWhileSynchronized(
                hostObject, guestObject);
        }
    }
    if(retiredMirror && !removed) {
        std::lock_guard<std::mutex> lock(LC32GuestMirrorReleaseMutex());
        LC32SetGuestMirrorRetiring(hostObject, false);
    }
    if(removed) {
        /* An ordinary native-proxy release validates the mapping and makes
         * its guest decrement under this gate. Wait for one already past
         * validation before the guest allocation is freed; later ones fail
         * validation. Never wait while holding the peer monitor: the gate
         * holder takes the guest SideTable lock, whose holder may need the
         * monitor in a native -retainWeakReference. */
        std::lock_guard<std::mutex> releaseGate(
            removed->nativeProxyReleaseMutex);
    }

    if(removed) {
        fprintf(stderr,
            "LC32: guest 0x%x was sent -dealloc while still owned; "
            "detached its %s peer 0x%llx%s\n",
            guestObject, className ?: "?",
            (unsigned long long)removed->expectedHostAddress,
            detachedPin ? " and lifetime pin" : "");
    }
    LC32DeferHostWeakEntryRelease(std::move(removed));
    LC32DeferHostWeakEntryRelease(std::move(entry));
    /* nativeGuard drops the promotion last; a retired mirror releases
     * natively and never calls back into the disposed guest object. */
}

class LC32TransferredRootReference {
public:
    explicit LC32TransferredRootReference(id object) : object(object) {}
    ~LC32TransferredRootReference() {
        releaseNow();
    }

    LC32TransferredRootReference(const LC32TransferredRootReference&) = delete;
    LC32TransferredRootReference& operator=(
        const LC32TransferredRootReference&) = delete;

    id relinquish() {
        id transferred = object;
        object = nil;
        return transferred;
    }

    void releaseNow() {
        if(!object) return;
        id releasedObject = object;
        object = nil;
        LC32GuestHostCallQuiescence quiescence;
        _objc_rootRelease(releasedObject);
        quiescence.finish();
    }

private:
    id object;
};

static void LC32RetireGuestMirrorWithTransferredReference(id hostObject) {
    if(!hostObject) return;
    LC32TransferredRootReference nativeGuard(hostObject);

    u32 guestObject = 0;
    u64 generation = 0;
    id retryReference = nil;
    {
        std::lock_guard<std::mutex> lock(
            LC32GuestMirrorReleaseMutex());
        if(!LC32GuestMirrorPinSnapshot(
                hostObject, &guestObject, &generation)) {
            retryReference = nativeGuard.relinquish();
        } else if(_objc_rootRetainCount(hostObject) != 1) {
            /* A foreign-thread deferral may give an existing owner time to
             * retain the mirror. Restore publication, then drop this queued
             * reference through the coordinated release path: a racing owner
             * can otherwise disappear after this lock is released and make a
             * raw root release become the uncoordinated final release. */
            LC32SetGuestMirrorRetiring(hostObject, false);
            LC32RestoreHostWeakMappingLive(guestObject, generation);
            retryReference = nativeGuard.relinquish();
        }
    }
    if(retryReference) {
        LC32GuestMirrorReleaseImplementation(retryReference);
        return;
    }

    u64 tracedHostObject = 0;
    const char *tracedClassName = nullptr;
    if(!LC32DetachGuestMirrorPin(
            hostObject, &guestObject, &generation,
            &tracedHostObject, &tracedClassName)) {
        /* The snapshot above proved that a pin existed. If another teardown
         * path consumed it first, let native deallocation complete and leave
         * the exact generation quarantined instead of decrementing a guest
         * reference whose ownership can no longer be proven. */
        fprintf(stderr,
            "LC32: retiring guest mirror 0x%llx lost its lifetime pin\n",
            (unsigned long long)(u64)hostObject);
        LC32MarkHostWeakMappingRetiring(
            guestObject, generation,
            LC32HostMappingRetirementProvenance::NativePeerDeallocating);
        nativeGuard.releaseNow();
        return;
    }

    /* This may run arbitrary guest -dealloc code. Keep both the native root
     * guard and reverse mapping intact until it returns, so messages sent on
     * `self` during teardown still resolve to this live native mirror. The pin
     * was detached and disarmed first so its guest +1 is consumed exactly once
     * whether or not another guest owner remains. */
    LC32RefreshHostWeakMappingRetiringOwner(
        guestObject, generation);
    const bool lifetimePinWasFinal = LC32AdjustGuestReferenceNow(
        guestObject, false, LC32GuestReleaseKind::LifetimePin);
    if(tracedHostObject) {
        LC32OperationTraceDeallocated(
            tracedHostObject, guestObject, tracedClassName);
    }
    LC32ClearGuestSelfIfEqual(hostObject, guestObject);
    LC32MarkHostWeakMappingRetiring(
        guestObject, generation,
        lifetimePinWasFinal
            ? LC32HostMappingRetirementProvenance::FinalHostRelease
            : LC32HostMappingRetirementProvenance::NativePeerDeallocating);
    nativeGuard.releaseNow();
    if(lifetimePinWasFinal) {
        LC32FinalizeHostWeakMappingRetirement(guestObject, generation);
    }
}

static BOOL LC32GuestMirrorRetainWeakReference(id self, SEL) {
    /* libobjc invokes this with the object's SideTable lock held.  The root
     * helper is the no-lock try-retain primitive intended for that context;
     * do not take LC32GuestMirrorReleaseMutex here. */
    if(LC32GuestMirrorIsRetiring(self)) return NO;
    if(!_objc_rootTryRetain(self)) return NO;
    if(LC32GuestMirrorIsRetiring(self)) {
        /* Retirement may have been published between the first state load
         * and the no-lock root try-retain. Balance that +1 away from the
         * SideTable critical section and fail the weak load. */
        LC32DeferOwnedHostRelease((void *)self);
        return NO;
    }
    if(!LC32HostOwnershipObservationSuppression::consumeIfMatching(
            self, LC32HostOwnershipOperation::WeakRetain)) {
        /* A successful weak promotion returns a real native +1 whose later
         * release passes through LC32GuestMirrorRelease. Count both halves so
         * an initializer's balanced weak load cannot masquerade as consuming
         * its original receiver ownership. */
        LC32HostInitializerInvocationScope::observeNativeRetain(self);
    }
    return YES;
}

static BOOL LC32GuestMirrorAllowsWeakReference(id self, SEL) {
    /* See LC32GuestMirrorRetainWeakReference: this callback also runs under
     * libobjc's weak-reference lock. */
    if(LC32GuestMirrorIsRetiring(self)) return NO;
    return _objc_rootIsDeallocating(self) ? NO : YES;
}

static id LC32GuestMirrorRetain(id self, SEL) {
    if(!LC32HostOwnershipObservationSuppression::consumeIfMatching(
            self, LC32HostOwnershipOperation::Retain)) {
        LC32HostInitializerInvocationScope::observeNativeRetain(self);
    }
    return _objc_rootRetain(self);
}

static void LC32GuestMirrorReleaseImplementation(
        id self, unsigned ownedReferenceCount) {
    if(!self) return;
    assert(ownedReferenceCount != 0);

    std::unique_lock<std::mutex> lock(
        LC32GuestMirrorReleaseMutex());
    if(LC32GuestMirrorIsRetiring(self)) {
        /* Each transferred reference is an exact native +1. Deferred retirement
         * guards are transferred directly to Retire and never enter here. Drop
         * these references outside the global release mutex: the last may run
         * native teardown recursively. */
        lock.unlock();
        for(unsigned index = 0; index < ownedReferenceCount; index++) {
            _objc_rootRelease(self);
        }
        return;
    }

    /* Hold a temporary root reference while consuming every exact +1 supplied
     * by the caller. The special guest-release path supplies both its paired
     * native ownership and the invocation guard; ordinary callers supply one.
     * If another real owner remains, drop the temporary and finish normally. If
     * it is now the sole owner, transfer it to coordinated retirement. */
    _objc_rootRetain(self);
    for(unsigned index = 0; index < ownedReferenceCount; index++) {
        _objc_rootRelease(self);
    }
    if(_objc_rootRetainCount(self) != 1) {
        _objc_rootRelease(self);
        return;
    }

    u32 guestObject = 0;
    u64 generation = 0;
    if(!LC32GuestMirrorPinSnapshot(
            self, &guestObject, &generation)) {
        lock.unlock();
        _objc_rootRelease(self);
        return;
    }

    LC32SetGuestMirrorRetiring(self, true);
    LC32MarkHostWeakMappingRetiring(
        guestObject, generation,
        LC32HostMappingRetirementProvenance::
            GuestMirrorWithTransferredReference);
    /* A native weak load which entered before the retiring marker may have
     * completed its root try-retain. Recheck after publication while the
     * release handoff is still serialized; later weak loads are rejected by
     * the custom weak-RR methods below. */
    if(_objc_rootRetainCount(self) != 1) {
        LC32SetGuestMirrorRetiring(self, false);
        LC32RestoreHostWeakMappingLive(guestObject, generation);
        _objc_rootRelease(self);
        return;
    }
    lock.unlock();

    if(!Dynarmic_guest_thread_is_registered()) {
        LC32DeferGuestMirrorFinalRelease(self);
        return;
    }
    LC32RetireGuestMirrorWithTransferredReference(self);
}

static void LC32GuestMirrorRelease(id self, SEL) {
    LC32HostInitializerInvocationScope::observeNativeRelease(self);
    LC32GuestMirrorReleaseImplementation(self);
}

static void LC32InstallGuestMirrorReferenceCounting(Class cls) {
    if(!cls) return;
    Class superclass = class_getSuperclass(cls);
    if(!class_getInstanceVariable(
            superclass, LC32GuestMirrorRetiringIvarName)) {
        const bool added = class_addIvar(
            cls, LC32GuestMirrorRetiringIvarName, sizeof(u8), 0, "C");
        assert(added);
    }
    assert(class_getInstanceVariable(
        cls, LC32GuestMirrorRetiringIvarName));

    if(LC32ClassInheritsFromManagedObject(cls)) {
        /* Preserve Core Data's custom reference counting and context
         * unregistration; keep the retiring ivar above for direct-dealloc
         * retirement guards. */
        return;
    }

    Method retainMethod = class_getInstanceMethod(
        NSObject.class, @selector(retain));
    class_replaceMethod(cls, @selector(retain),
        (IMP)&LC32GuestMirrorRetain,
        retainMethod ? method_getTypeEncoding(retainMethod) : "@@:");

    Method releaseMethod = class_getInstanceMethod(
        NSObject.class, @selector(release));
    const char *types = releaseMethod
        ? method_getTypeEncoding(releaseMethod) : "v@:";
    class_replaceMethod(cls, @selector(release),
                        (IMP)&LC32GuestMirrorRelease, types);

    const SEL retainWeakSelector =
        sel_registerName("retainWeakReference");
    Method retainWeakMethod = class_getInstanceMethod(
        NSObject.class, retainWeakSelector);
    class_replaceMethod(cls, retainWeakSelector,
        (IMP)&LC32GuestMirrorRetainWeakReference,
        retainWeakMethod ? method_getTypeEncoding(retainWeakMethod) : "c@:");

    const SEL allowsWeakSelector =
        sel_registerName("allowsWeakReference");
    Method allowsWeakMethod = class_getInstanceMethod(
        NSObject.class, allowsWeakSelector);
    class_replaceMethod(cls, allowsWeakSelector,
        (IMP)&LC32GuestMirrorAllowsWeakReference,
        allowsWeakMethod ? method_getTypeEncoding(allowsWeakMethod) : "c@:");
}

objc_hook_getClass host_getClass;
/* Nibs compiled for iOS 6 and earlier archive rounded-rect buttons as the
 * private UIKit class UIRoundedRectButton, which modern UIKit removed:
 * UINibDecoder then throws NSInvalidUnarchiveOperationException (Tapsonic's
 * BugsDialog.nib at launch). The archive still carries UIButtonType 1, which
 * modern -[UIButton initWithCoder:] turns into a system button, so a plain
 * UIButton subclass under the old name decodes the same object. Host objects
 * of this class reach the guest as its UIButton (nearest guest superclass). */
static Class LC32LegacyUIKitClass(const char *name) {
    static const struct { const char *name, *superclass; } legacyClasses[] = {
        {"UIRoundedRectButton", "UIButton"},
    };
    if(!name) return Nil;
    for(const auto &legacy : legacyClasses) {
        if(strcmp(name, legacy.name) != 0) continue;
        static std::mutex publicationMutex;
        std::lock_guard<std::mutex> lock(publicationMutex);
        if(Class existing = objc_lookUpClass(name)) return existing;
        Class superclass = objc_lookUpClass(legacy.superclass);
        if(!superclass) return Nil;
        Class cls = objc_allocateClassPair(superclass, name, 0);
        if(!cls) return Nil;
        objc_registerClassPair(cls);
        fprintf(stderr, "LC32: provided removed UIKit class %s as a %s subclass\n",
            name, legacy.superclass);
        return cls;
    }
    return Nil;
}

BOOL host_hook_getClass(const char *name, Class *outClass) {
    if(host_getClass && host_getClass(name, outClass)) {
        return true;
    }

    /*
     * NSZombie implements diagnostics by looking up private replacement
     * classes named _NSZombie_<original class>.  Those names are host runtime
     * bookkeeping, not guest classes.  Synthesizing an ARM32-backed class for
     * them corrupts the zombie object before it can report the original
     * over-release (and can crash during early framework initialization).
     */
    if(name && strncmp(name, "_NSZombie_", 10) == 0) {
        return false;
    }

    LC32_DEBUG_PRINTF("host_hook_getClass: %s\n", name);
    *outClass = guest_objc_getClass_retHostClass(name);
    if(!*outClass) *outClass = LC32LegacyUIKitClass(name);
    return *outClass != nil;
}

static Class LC32NativeNSProxyClass;

static Class LC32NativeProxyPhysicalClass(id object) {
    Class physicalClass = object_isClass(object)
        ? (Class)object : object_getClass(object);
    for(Class cls = physicalClass; cls; cls = class_getSuperclass(cls)) {
        if(cls == LC32NativeNSProxyClass) return physicalClass;
    }
    return Nil;
}

static bool LC32HostObjectIsOpaqueCF(id object) {
    return object_getClass(object) == objc_getClass("__NSCFType");
}

static bool LC32HostObjectIsImmortalOpaqueCF(id object) {
    if(!LC32HostObjectIsOpaqueCF(object)) return false;
    /* CoreFoundation/CoreGraphics process-lifetime singletons such as
     * CGColorSpaceCreateDeviceRGB/Gray/CMYK and named color spaces report
     * sentinel retain counts (UINT32_MAX or CFIndexMax) and ignore CFRelease. */
    const CFIndex retainCount = CFGetRetainCount((CFTypeRef)object);
    return retainCount >= static_cast<CFIndex>(UINT32_MAX) || retainCount < 0;
}

static void LC32PromoteImmortalOpaqueCFMapping(id hostObject, u32 guestObject) {
    if(!hostObject || !guestObject) return;
    bool promoted = false;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        auto iterator = registry.entries.find(guestObject);
        if(iterator != registry.entries.end() &&
           iterator->second->state == LC32HostWeakMappingState::Live &&
           iterator->second->expectedHostAddress == (u64)hostObject) {
            if(iterator->second->lifetime == LC32HostMappingLifetime::Provisional) {
                iterator->second->lifetime = LC32HostMappingLifetime::Permanent;
            }
            if(iterator->second->lifetime == LC32HostMappingLifetime::Permanent) {
                iterator->second->immortalOpaqueCF = true;
                promoted = true;
            }
        }
    }
    if(!promoted) {
        (void)LC32PublishHostMapping(
            hostObject, guestObject, LC32HostMappingLifetime::Permanent, true);
    }
}

// Caller holds @synchronized(hostObject) on a tagged pointer hostObject.
// Tagged pointers never deallocate natively, so they do not carry a host
// lifetime pin or kGuestSelf association. Reuse any still-live guest proxy
// atomically via _objc_rootTryRetain, returning a +1 guest reference or 0.
static u32 LC32TryRetainExistingTaggedGuestProxy(id hostObject) {
    if(!hostObject || !LC32HostObjectIsTaggedPointer(hostObject)) return 0;
    const u64 hostAddress = (u64)hostObject;

    struct Candidate {
        u32 guestObject;
        u64 generation;
    };
    std::vector<Candidate> candidates;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        const auto consider = [&](u32 guestObject) {
            auto iterator = registry.entries.find(guestObject);
            if(iterator == registry.entries.end()) return;
            const auto &entry = iterator->second;
            if(entry->expectedHostAddress != hostAddress ||
               entry->state != LC32HostWeakMappingState::Live ||
               entry->lifetime != LC32HostMappingLifetime::Provisional) {
                return;
            }
            candidates.push_back({guestObject, entry->generation});
        };
        if(registry.hostAddressIndexUsable) {
            auto range = registry.guestObjectsByHostAddress.equal_range(
                hostAddress);
            for(auto it = range.first; it != range.second; ++it) {
                consider(it->second);
            }
        } else {
            for(const auto &mapping : registry.entries) {
                consider(mapping.first);
            }
        }
    }
    if(candidates.empty()) return 0;

    if(candidates.size() > 1) {
        std::sort(candidates.begin(), candidates.end(),
            [](const Candidate &a, const Candidate &b) {
                return a.generation > b.generation;
            });
    }

    static std::atomic<u32> tryRetainPrimitive{0};
    const u32 guestTryRetain = LC32CachedGuestSymbol(
        tryRetainPrimitive, "LC32TryRetainGuestObject");
    if(!guestTryRetain) return 0;

    for(const Candidate &candidate : candidates) {
        u32 args[] = {candidate.guestObject};
        bool retained = false;
        // Guest LC32_retainWeakReference returns NO without blocking if an
        // unrelated object sharing the 64-stripe ownership gate is briefly
        // publishing. Retry briefly while the candidate stays Live so
        // transient writer contention does not split canonical identity.
        for(int attempt = 0; attempt < 5; ++attempt) {
            if(LC32InvokeGuestC(guestTryRetain, false, 1, args) != 0) {
                retained = true;
                break;
            }
            bool stillLive = false;
            {
                LC32HostWeakRegistry &registry = LC32HostWeakMappings();
                std::lock_guard<std::mutex> lock(registry.mutex);
                auto iterator = registry.entries.find(candidate.guestObject);
                stillLive = iterator != registry.entries.end() &&
                    iterator->second->generation == candidate.generation &&
                    iterator->second->expectedHostAddress == hostAddress &&
                    iterator->second->state == LC32HostWeakMappingState::Live;
            }
            if(!stillLive) break;
            sched_yield();
        }
        if(!retained) continue;

        bool stillMatches = false;
        {
            LC32HostWeakRegistry &registry = LC32HostWeakMappings();
            std::lock_guard<std::mutex> lock(registry.mutex);
            auto iterator = registry.entries.find(candidate.guestObject);
            stillMatches = iterator != registry.entries.end() &&
                iterator->second->generation == candidate.generation &&
                iterator->second->expectedHostAddress == hostAddress &&
                iterator->second->state == LC32HostWeakMappingState::Live;
        }
        if(stillMatches) {
            return candidate.guestObject;
        }
        static std::atomic<u32> rootReleasePrimitive{0};
        const u32 guestRootRelease = LC32CachedGuestSymbol(
            rootReleasePrimitive, "_objc_rootRelease");
        if(guestRootRelease) {
            (void)LC32InvokeGuestC(guestRootRelease, false, 1, args);
        }
    }
    return 0;
}

static u32 LC32ResolveGuestClassForHostObject(id hostObject,
                                              Class *outProxyClass = nullptr) {
    /* NSProxy may forward -class to its target. Bridge bookkeeping must pair
     * the proxy itself, without invoking its application forwarding path. */
    Class proxyClass = LC32NativeProxyPhysicalClass(hostObject);
    if(outProxyClass) *outProxyClass = proxyClass;
    Class hostClass = proxyClass ?: [hostObject class];
    const char *className = class_getName(hostClass);
    Class matchedHostClass = hostClass;
    u32 ptr = 0;
    if(LC32HostObjectIsDispatchData(hostObject)) {
        /*
         * OS_dispatch_data stores its state in a private allocation made by
         * libdispatch's +allocWithZone:.  A normal bridge proxy created with
         * class_createInstance has none of that state, so guest -length and
         * -bytes read beyond the object.  Treat native dispatch data as an
         * immutable NSData peer; LC32CopyHostDataBytes flattens it natively.
         */
        matchedHostClass = [NSData class];
        ptr = guest_objc_getClass("NSData");
    } else {
        while(matchedHostClass != Nil) {
            const char *matchedName = class_getName(matchedHostClass);
            /* An aliased app class is not registered in the guest under
             * its native name; its mirror holds the guest class itself. */
            if(strncmp(matchedName, LC32GuestAppClassAliasPrefix,
                    sizeof(LC32GuestAppClassAliasPrefix) - 1) == 0 &&
                    [(id)matchedHostClass isGuestClass]) {
                ptr = [(id)matchedHostClass guest_selfOrNull];
                if(ptr) break;
            }
            ptr = guest_objc_getClass(matchedName);
            /* An app class that only shares the native class's name is not
             * its guest counterpart; keep looking at the superclasses. */
            if(ptr && LC32HostClassForGuestNamedClass(
                    matchedHostClass, matchedName, ptr) != matchedHostClass)
                ptr = 0;
            if(ptr) break;
            matchedHostClass = class_getSuperclass(matchedHostClass);
        }
        /* Native Metal objects have private classes; give them the guest
         * proxy class of the Metal protocol they implement. */
        if(ptr && matchedHostClass == [NSObject class] &&
                !object_isClass(hostObject)) {
            if(const u32 metalClass = LC32MetalGuestProxyClass(hostObject)) {
                ptr = metalClass;
            }
        }
    }
    if(!ptr) {
        printf("LC32: Error: Host required missing guest class %s\n", className);
        return 0;
    }
    if(matchedHostClass != hostClass) {
        LC32_DEBUG_PRINTF("LC32: mapping host class %s through guest superclass %s\n",
            className, class_getName(matchedHostClass));
    }
    return ptr;
}

// Caller holds the peer's monitor and guarantees its native lifetime.
// Publication remains provisional unless a lifetime pin is installed or the
// peer is an immortal opaque CF singleton promoted before reverse publication.
static u32 LC32CreateGuestProxy(id hostObject, u32 guestClass,
                                bool immortalOpaqueCF = false) {
    static std::atomic<u32> guestSetHostSelfCache{0};
    const u32 selector = LC32CachedGuestSelector(
        guestSetHostSelfCache, "initWithHostSelf:");
    u32 ptr = guest_class_createInstance(guestClass, 0);
    if(!ptr) return 0;
    u32 args[] = {ptr, selector, (u32)(u64)hostObject,
        (u32)((u64)hostObject >> 32)};
    const bool isTagged = LC32HostObjectIsTaggedPointer(hostObject);
    ptr = isTagged
        ? (u32)LC32GuestObjCMsgSendWithoutDeferredReleases(
              sizeof(args) / sizeof(*args), args)
        : (u32)guest_objc_msgSend(sizeof(args) / sizeof(*args), args);
    if(ptr) {
        if(immortalOpaqueCF) {
            LC32PromoteImmortalOpaqueCFMapping(hostObject, ptr);
        }
        if(!isTagged) {
            [hostObject setGuest_self:ptr];
        }
    }
    return ptr;
}

@implementation NSObject(LC32)
- (NSMethodSignature *)LC32_nativeMethodSignatureForSelector:(SEL)selector
                                           instanceMethods:(BOOL)instanceMethods {
    if(!selector || (instanceMethods && !object_isClass(self))) return nil;

    /* Metadata lookup must not ask the receiver for its signature again:
     * its guest override may be the forwarding proxy which led us here.
     * Likewise, synthesized guest methods describe the guest ABI, not a
     * native-only implementation. Start at the first native superclass,
     * just like normal guest-to-host super dispatch. Class receivers use
     * their metaclass unless +instanceMethodSignatureForSelector: asked for
     * the ordinary class's instance methods. */
    Class lookupClass = instanceMethods ? (Class)self : object_getClass(self);
    while(lookupClass && [(id)lookupClass isGuestClass]) {
        lookupClass = class_getSuperclass(lookupClass);
    }
    const Method method = lookupClass
        ? class_getInstanceMethod(lookupClass, selector) : nullptr;
    const char *types = method ? method_getTypeEncoding(method) : nullptr;
    return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
}

/* Native NSProxy subclasses such as NSUndoManagerProxy (returned by
 * -[NSUndoManager prepareWithInvocationTarget:]) are wrapped as plain guest
 * NSProxy instances. Guard against base NSProxy (whose default methods raise
 * NSInvalidArgumentException) and guest-defined NSProxy subclasses (which
 * forward in the guest runtime) before delegating to the native proxy. */
- (NSMethodSignature *)LC32_nativeProxyMethodSignatureForSelector:(SEL)selector {
    if(!selector || object_isClass(self)) return nil;
    Class physicalClass = LC32NativeProxyPhysicalClass(self);
    if(!physicalClass || physicalClass == LC32NativeNSProxyClass ||
            [(id)physicalClass isGuestClass]) {
        return nil;
    }
    return [self methodSignatureForSelector:selector];
}

- (BOOL)LC32_nativeProxyForwardInvocation:(NSInvocation *)invocation {
    if(!invocation || object_isClass(self)) return NO;
    Class physicalClass = LC32NativeProxyPhysicalClass(self);
    if(!physicalClass || physicalClass == LC32NativeNSProxyClass ||
            [(id)physicalClass isGuestClass]) {
        return NO;
    }
    [self forwardInvocation:invocation];
    return YES;
}

- (void)setGuestClass:(BOOL)value {
    return objc_setAssociatedObject(self, kGuestClass, @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)isGuestClass {
    return ((NSNumber *)objc_getAssociatedObject(self, kGuestClass)).boolValue;
}

// Set the equivalent guest object pointer.
// Called from guest_self if the object has not been known by guest before (eg passing UIApplication object to guest)
// Called from guest's setHost_self if the object is created by guest code (eg creating AppDelegate, UIWindow, etc)
- (void)setGuest_self:(u32)ptr {
    if(LC32HostObjectIsTaggedPointer(self)) return;
    //assert(!self.guest_selfOrNull);
    @synchronized(self) {
        objc_setAssociatedObject(self, kGuestSelf, @(ptr),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    LC32OperationTraceLiveObject("reverse-map-set", self, ptr);
}

- (u32)guest_selfOrNull {
    if(LC32HostObjectIsTaggedPointer(self)) return 0;
    return ((NSNumber *)objc_getAssociatedObject(self, kGuestSelf)).unsignedLongValue;
}

- (u32)LC32_bindGuestSelfIfAbsent:(u32)ptr {
    if(LC32HostObjectIsTaggedPointer(self)) {
        // Tagged pointers never deallocate natively; keep guest proxies on
        // guest-owned provisional lifetime without kGuestSelf or a pin.
        // Preserve canonical initializer adoption if a live proxy already
        // exists, and publish our own provisional mapping atomically under the
        // tagged monitor so concurrent identical initializers converge on one
        // canonical proxy.
        @synchronized(self) {
            const u32 existing = LC32TryRetainExistingTaggedGuestProxy(self);
            if(existing) {
                LC32ScheduleGuestAutoreleaseNow(nil, existing);
                return existing;
            }
            if(ptr) {
                (void)LC32PublishHostMapping(
                    self, ptr, LC32HostMappingLifetime::Provisional);
            }
            return ptr;
        }
    }
    u32 boundGuestObject;
    @synchronized(self) {
        const u32 existing = self.guest_selfOrNull;
        if(existing) {
            boundGuestObject = existing;
        } else {
            objc_setAssociatedObject(self, kGuestSelf, @(ptr),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            boundGuestObject = ptr;
        }
    }
    /*
     * An initializer may replace its +alloc placeholder (class clusters do
     * this routinely). Move the lifetime guarantee to the returned native
     * object as soon as it acquires the reverse mapping. The placeholder's
     * pin is released independently when that object is destroyed.
     */
    if(boundGuestObject == ptr) {
        /*
         * This is also needed when +alloc and -init return the same object:
         * +alloc installed its reverse mapping but deliberately did not pin
         * native class-cluster placeholders, which may be shared.
         */
        LC32PinGuestObjectToHost(self, ptr, true);
    }
    return boundGuestObject;
}

- (void)LC32_clearGuestSelfIfEqual:(u64)expectedGuestSelf {
    LC32ClearGuestSelfIfEqual(self, (u32)expectedGuestSelf);
}

static u32 LC32AcquireTaggedGuestProxy(id hostObject) {
    if(!hostObject || !LC32HostObjectIsTaggedPointer(hostObject)) return 0;
    LC32DrainDeferredGuestPinReleases();
    @synchronized(hostObject) {
        u32 ptr = LC32TryRetainExistingTaggedGuestProxy(hostObject);
        if(ptr) {
            LC32OperationTraceLiveObject(
                "guest-self-existing-tagged", hostObject, ptr);
            return ptr;
        }
        const u32 guestClass = LC32ResolveGuestClassForHostObject(hostObject);
        if(!guestClass) return 0;
        ptr = LC32CreateGuestProxy(hostObject, guestClass, false);
        if(ptr) {
            LC32OperationTraceLiveObject("guest-self-created", hostObject, ptr);
        }
        return ptr;
    }
}

- (u32)guest_self {
    if(LC32HostObjectIsTaggedPointer(self)) {
        // Tagged pointers (__NSTaggedDate, NSTaggedPointerString, NSNumber,
        // etc.) never deallocate in libobjc, so an associated kGuestSelf or
        // LC32GuestLifetimePin would leak permanently in AssociationsHashMap
        // and the weak registry. Reuse any live provisional guest proxy via
        // LC32TryRetainGuestObject, or create a fresh one, and supply +0
        // lifetime via a guest-owned autorelease token.
        const u32 ptr = LC32AcquireTaggedGuestProxy(self);
        if(!ptr) return 0;
        LC32ScheduleGuestAutoreleaseNow(nil, ptr);
        return ptr;
    }

    u32 ptr = self.guest_selfOrNull;
    if(ptr) {
        LC32OperationTraceLiveObject("guest-self-existing", self, ptr);
        return ptr;
    }
    if(LC32GuestMirrorIsRetiring(self)) return 0;

    @synchronized(self) {
    ptr = self.guest_selfOrNull;
    if(ptr) {
        LC32OperationTraceLiveObject(
            "guest-self-existing-locked", self, ptr);
        return ptr;
    }
    if(LC32GuestMirrorIsRetiring(self)) return 0;

    Class proxyClass = Nil;
    ptr = LC32ResolveGuestClassForHostObject(self, &proxyClass);
    if(!ptr) return 0;
    if(object_isClass(self)) {
        if(proxyClass && class_isMetaClass(proxyClass)) {
            ptr = guest_object_getClass(ptr);
        }
        return self.guest_self = ptr;
    }

    // Opaque CF objects neither support weak promotion nor reliably destroy
    // Objective-C associations. Give their proxy its own native reference;
    // a native-owned lifetime pin would survive CF deallocation indefinitely.
    // Immortal opaque CF singletons never deallocate natively and keep a
    // permanent guest proxy that ignores excess releases.
    const bool opaqueCF = LC32HostObjectIsOpaqueCF(self);
    const bool immortalOpaqueCF =
        opaqueCF && LC32HostObjectIsImmortalOpaqueCF(self);
    if(opaqueCF && !immortalOpaqueCF) CFRetain((CFTypeRef)self);
    ptr = LC32CreateGuestProxy(self, ptr, immortalOpaqueCF);

    if(!ptr) {
        if(opaqueCF && !immortalOpaqueCF) CFRelease((CFTypeRef)self);
        return 0;
    }

    if(immortalOpaqueCF) {
        LC32OperationTraceLiveObject("guest-self-created", self, ptr);
        return ptr;
    }

    if(opaqueCF) {
        // initWithHostSelf: published a provisional mapping. Its final guest
        // release clears both maps while this paired native +1 is still live.
        // Supply +0 return semantics without tying lifetime to CF associations.
        LC32ScheduleGuestAutoreleaseNow(nil, ptr);
        return ptr;
    }
    /*
     * Host-to-guest conversion is a borrowed (+0) operation.  Consume the
     * class_createInstance +1 as a lifetime pin owned by the native object,
     * so a callback argument or autoreleased method result cannot leave a
     * guest proxy containing a dangling host pointer.  Guest retain/release
     * calls made after conversion still create and remove paired ownership on
     * both sides through the LC32 NSObject swizzles.
     *
     * Dynamic guest classes already used this pin.  Ordinary native classes
     * need it too: NSBlockOperation convenience results exposed the missing
     * half when their host autorelease pool drained before later guest use.
     */
    LC32PinGuestObjectToHost(self, ptr, false);
    LC32OperationTraceLiveObject("guest-self-created", self, ptr);
    return ptr;
    }
}
@end

extern "C" u32 LC32GuestObjectForOwnedHostObject(CFTypeRef object) {
    if(!object) return 0;

    id hostObject = (id)object;
    if(LC32HostObjectIsTaggedPointer(hostObject)) {
        return LC32AcquireTaggedGuestProxy(hostObject);
    }
    u32 guestObject = 0;
    @synchronized(hostObject) {
        if(LC32HostObjectIsImmortalOpaqueCF(hostObject)) {
            guestObject = [hostObject guest_selfOrNull];
            if(!guestObject) {
                const u32 guestClass = guest_objc_getClass("__NSCFType");
                if(guestClass) {
                    guestObject = LC32CreateGuestProxy(
                        hostObject, guestClass, true);
                }
            }
        } else if(LC32HostObjectIsOpaqueCF(hostObject) &&
                ![hostObject guest_selfOrNull]) {
            // Adopt a CF Create/Copy +1 directly. An extra autoreleased
            // native reference would postpone final release callbacks.
            const u32 guestClass = guest_objc_getClass("__NSCFType");
            if(guestClass) guestObject = LC32CreateGuestProxy(hostObject, guestClass);
        } else {
            /*
             * -guest_self is a borrowed conversion whose initial guest +1
             * belongs to the native lifetime pin (or an autoreleased paired
             * reference for opaque CF objects). Add the guest half of this
             * separate Create/Copy +1, whether the proxy is new or reused.
             * Keep conversion and ownership transfer under the same object
             * lock so another thread cannot change the reverse mapping in
             * between. Public guest release decrements both halves once.
             */
            guestObject = [hostObject guest_self];
            if(guestObject) {
                LC32AdjustGuestReferenceNow(guestObject, true);
                LC32OperationTraceLiveObject(
                    "owned-result-add-guest-reference",
                    hostObject, guestObject);
            }
        }
    }

    if(!guestObject) CFRelease(object);
    return guestObject;
}

u32 LC32GuestObjectForBorrowedHostResult(id hostObject) {
    if(!hostObject) return 0;

    /*
     * The native method already supplies the autorelease lifetime required by
     * a +0 return.  The reverse-mapping lifetime pin owns the proxy's initial
     * guest reference until that native object dies.  Adding another paired
     * autorelease here duplicates the native +0 lifetime and can leave the
     * method's original autorelease-pool entry pointing at a freed object.
     */
    const u32 guestObject = [hostObject guest_self];
    LC32OperationTraceLiveObject(
        "borrowed-result", hostObject, guestObject);
    return guestObject;
}

static bool LC32OwnerSupportsTaggedAnchors(id owner) {
    if(!owner || object_isClass(owner) ||
       LC32HostObjectIsTaggedPointer(owner)) {
        return false;
    }
    return true;
}

static u8 LC32CollectionRetainingPolicyMask(id hostCollection) {
    if(!LC32OwnerSupportsTaggedAnchors(hostCollection)) return 0;
    id viewOwner = LC32RetainCollectionViewOwner(hostCollection);
    id effectiveCollection = viewOwner ?: hostCollection;
    NSNumber *policy = objc_getAssociatedObject(
        effectiveCollection, LC32CollectionRetainingPolicyKey);
    const u8 mask = policy ? static_cast<u8>(policy.unsignedCharValue) : 0x3u;
#if !__has_feature(objc_arc)
    [viewOwner release];
#endif
    return mask;
}

void LC32MarkHostCollectionRetainingPolicy(id hostCollection,
                                          bool retainsKeys,
                                          bool retainsValues) {
    if(!LC32OwnerSupportsTaggedAnchors(hostCollection)) return;
    if(retainsKeys && retainsValues) return;
    const u8 mask = (retainsKeys ? 0x1u : 0u) | (retainsValues ? 0x2u : 0u);
    objc_setAssociatedObject(hostCollection, LC32CollectionRetainingPolicyKey,
        @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LC32CopyHostCollectionRetainingPolicy(id sourceCollection,
                                          id destinationCollection) {
    if(!LC32OwnerSupportsTaggedAnchors(sourceCollection) ||
       !LC32OwnerSupportsTaggedAnchors(destinationCollection) ||
       sourceCollection == destinationCollection) {
        return;
    }
    NSNumber *policy = objc_getAssociatedObject(
        sourceCollection, LC32CollectionRetainingPolicyKey);
    if(policy) {
        objc_setAssociatedObject(destinationCollection,
            LC32CollectionRetainingPolicyKey, policy,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

bool LC32HostCollectionRetainsKeys(id hostCollection) {
    return (LC32CollectionRetainingPolicyMask(hostCollection) & 0x1u) != 0;
}

bool LC32HostCollectionRetainsValues(id hostCollection) {
    return (LC32CollectionRetainingPolicyMask(hostCollection) & 0x2u) != 0;
}

static LC32TaggedGuestOwnership *LC32RetainTaggedOwnershipTable(
        id owner, bool createIfMissing) {
    if(!LC32OwnerSupportsTaggedAnchors(owner)) return nil;
    id viewOwner = LC32RetainCollectionViewOwner(owner);
    id effectiveOwner = viewOwner ?: owner;
    LC32TaggedGuestOwnership *table = nil;
    @synchronized(effectiveOwner) {
        table = objc_getAssociatedObject(
            effectiveOwner, LC32TaggedGuestOwnershipKey);
        if(!table && createIfMissing) {
            table = [LC32TaggedGuestOwnership new];
            objc_setAssociatedObject(effectiveOwner,
                LC32TaggedGuestOwnershipKey, table,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // +1 transferred to caller
        } else {
#if !__has_feature(objc_arc)
            [table retain];
#endif
        }
    }
#if !__has_feature(objc_arc)
    [viewOwner release];
#endif
    return table;
}

u32 LC32GuestObjectForBorrowedTaggedMember(id hostOwner, id hostObject) {
    if(!hostObject) return 0;
    if(!LC32HostObjectIsTaggedPointer(hostObject) ||
       !LC32OwnerSupportsTaggedAnchors(hostOwner)) {
        return LC32GuestObjectForBorrowedHostResult(hostObject);
    }

    const u32 guestObject = LC32AcquireTaggedGuestProxy(hostObject);
    if(!guestObject) return 0;

    LC32TaggedGuestOwnership *table =
        LC32RetainTaggedOwnershipTable(hostOwner, true);
    if(table) {
        const u64 bits = (u64)hostObject;
        bool alreadyAnchored = false;
        {
            std::lock_guard<std::mutex> lock(table->mutex);
            auto it = table->members.find(bits);
            alreadyAnchored =
                it != table->members.end() && it->second == guestObject;
        }
        if(!alreadyAnchored) {
            // Retain a second +1 for the owner's durable anchor while we still
            // hold our return +1 on guestObject.
            LC32AdjustGuestReferenceNow(guestObject, true);
            u32 toRelease = 0;
            bool insertedNewMember = false;
            size_t memberCountAfterInsert = 0;
            {
                std::lock_guard<std::mutex> lock(table->mutex);
                auto [it, inserted] = table->members.emplace(bits, guestObject);
                if(inserted) {
                    ++table->mutationGeneration;
                    insertedNewMember = true;
                    memberCountAfterInsert = table->members.size();
                } else {
                    if(it->second == guestObject) {
                        toRelease = guestObject;
                    } else {
                        toRelease = it->second;
                        it->second = guestObject;
                        ++table->mutationGeneration;
                    }
                }
            }
            if(toRelease) {
                LC32ReleaseGuestOrdinaryOwnership(toRelease);
            }
            if(insertedNewMember && LC32IsHostManagedObject(hostOwner)) {
                NSDictionary *attrs =
                    LC32ManagedObjectNativeAttributesByName(hostOwner);
                if(attrs && memberCountAfterInsert > attrs.count) {
                    LC32ReconcileTaggedCollectionOwnership(hostOwner, false);
                }
            }
        }
#if !__has_feature(objc_arc)
        [table release];
#endif
    }

    // Also supply the standard borrowed autorelease reference so the returned
    // pointer stays valid through the current pool even if hostOwner mutates.
    LC32ScheduleGuestAutoreleaseNow(nil, guestObject);
    LC32OperationTraceLiveObject(
        "borrowed-tagged-member", hostObject, guestObject);
    return guestObject;
}

void LC32AnchorExistingTaggedMemberToOwner(id hostOwner, id hostObject) {
    if(!hostObject || !LC32HostObjectIsTaggedPointer(hostObject) ||
       !LC32OwnerSupportsTaggedAnchors(hostOwner)) {
        return;
    }
    if(LC32HostWeakMappings().liveTaggedProxyCount.load(
           std::memory_order_acquire) == 0) {
        return;
    }

    const u64 bits = (u64)hostObject;
    if(LC32TaggedGuestOwnership *existingTable =
           LC32RetainTaggedOwnershipTable(hostOwner, false)) {
        bool alreadyAnchored = false;
        {
            std::lock_guard<std::mutex> lock(existingTable->mutex);
            alreadyAnchored =
                existingTable->members.find(bits) != existingTable->members.end();
        }
#if !__has_feature(objc_arc)
        [existingTable release];
#endif
        if(alreadyAnchored) return;
    }

    u32 guestObject = 0;
    @synchronized(hostObject) {
        guestObject = LC32TryRetainExistingTaggedGuestProxy(hostObject);
    }
    if(!guestObject) return;

    LC32TaggedGuestOwnership *table =
        LC32RetainTaggedOwnershipTable(hostOwner, true);
    u32 toRelease = 0;
    if(table) {
        {
            std::lock_guard<std::mutex> lock(table->mutex);
            auto [it, inserted] = table->members.emplace(bits, guestObject);
            if(inserted) {
                ++table->mutationGeneration;
            } else {
                if(it->second == guestObject) {
                    toRelease = guestObject;
                } else {
                    toRelease = it->second;
                    it->second = guestObject;
                    ++table->mutationGeneration;
                }
            }
        }
#if !__has_feature(objc_arc)
        [table release];
#endif
    } else {
        toRelease = guestObject;
    }
    if(toRelease) {
        LC32ReleaseGuestOrdinaryOwnership(toRelease);
    }
}

static bool LC32CollectLiveTaggedBitsFromCollection(
        id hostCollection, std::unordered_set<u64> &outBits,
        size_t *outElementCount = nullptr) {
    if(!LC32OwnerSupportsTaggedAnchors(hostCollection)) return false;
    if(LC32IsHostManagedObject(hostCollection)) {
        if(LC32ManagedObjectNativeIsFault(hostCollection)) {
            if(outElementCount) *outElementCount = 0;
            return true;
        }
        NSDictionary *attrs =
            LC32ManagedObjectNativeAttributesByName(hostCollection);
        const size_t count = attrs ? attrs.count : 0;
        if(outElementCount) *outElementCount = count;
        for(NSString *attrName in attrs) {
            id v = LC32ManagedObjectNativePrimitiveValueForKey(
                hostCollection, attrName);
            if(LC32HostObjectIsTaggedPointer(v)) outBits.insert((u64)v);
        }
        return true;
    }
    Class cls = object_getClass(hostCollection);
    if(!cls || [(id)cls isGuestClass]) return false;

    const u8 policy = LC32CollectionRetainingPolicyMask(hostCollection);
    const bool retainsKeys = (policy & 0x1u) != 0;
    const bool retainsValues = (policy & 0x2u) != 0;
    constexpr CFIndex kMaxScanElements = 1 << 20;

    const CFTypeID typeID = CFGetTypeID((CFTypeRef)hostCollection);
    if(typeID == CFDictionaryGetTypeID()) {
        CFDictionaryRef dict = (CFDictionaryRef)hostCollection;
        const CFIndex count = CFDictionaryGetCount(dict);
        if(outElementCount) *outElementCount = count > 0 ? (size_t)count : 0;
        if(count <= 0 || count > kMaxScanElements ||
           (!retainsKeys && !retainsValues)) {
            return count >= 0 && count <= kMaxScanElements;
        }
        std::vector<const void *> keys(retainsKeys ? (size_t)count : 0);
        std::vector<const void *> values(retainsValues ? (size_t)count : 0);
        CFDictionaryGetKeysAndValues(dict,
            retainsKeys ? keys.data() : nullptr,
            retainsValues ? values.data() : nullptr);
        for(const void *k : keys) {
            if(LC32HostObjectIsTaggedPointer((id)k)) outBits.insert((u64)k);
        }
        for(const void *v : values) {
            if(LC32HostObjectIsTaggedPointer((id)v)) outBits.insert((u64)v);
        }
        return true;
    }
    if(typeID == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)hostCollection;
        const CFIndex count = CFArrayGetCount(array);
        if(outElementCount) *outElementCount = count > 0 ? (size_t)count : 0;
        if(count <= 0 || count > kMaxScanElements || !retainsValues) {
            return count >= 0 && count <= kMaxScanElements;
        }
        std::vector<const void *> values((size_t)count);
        CFArrayGetValues(array, CFRangeMake(0, count), values.data());
        for(const void *v : values) {
            if(LC32HostObjectIsTaggedPointer((id)v)) outBits.insert((u64)v);
        }
        return true;
    }
    if(typeID == CFSetGetTypeID()) {
        CFSetRef set = (CFSetRef)hostCollection;
        const CFIndex count = CFSetGetCount(set);
        if(outElementCount) *outElementCount = count > 0 ? (size_t)count : 0;
        if(count <= 0 || count > kMaxScanElements || !retainsValues) {
            return count >= 0 && count <= kMaxScanElements;
        }
        std::vector<const void *> values((size_t)count);
        CFSetGetValues(set, values.data());
        for(const void *v : values) {
            if(LC32HostObjectIsTaggedPointer((id)v)) outBits.insert((u64)v);
        }
        return true;
    }
    if([hostCollection isKindOfClass:[NSOrderedSet class]]) {
        NSOrderedSet *orderedSet = (NSOrderedSet *)hostCollection;
        const NSUInteger count = orderedSet.count;
        if(outElementCount) *outElementCount = (size_t)count;
        if(count == 0 || count > (NSUInteger)kMaxScanElements || !retainsValues) {
            return count <= (NSUInteger)kMaxScanElements;
        }
        std::vector<id> values((size_t)count);
        [orderedSet getObjects:values.data() range:NSMakeRange(0, count)];
        for(id v : values) {
            if(LC32HostObjectIsTaggedPointer(v)) outBits.insert((u64)v);
        }
        return true;
    }
    return false;
}

void LC32AnchorExistingTaggedMembersOfCollection(id hostCollection) {
    if(!LC32OwnerSupportsTaggedAnchors(hostCollection)) return;
    if(LC32HostWeakMappings().liveTaggedProxyCount.load(
           std::memory_order_acquire) == 0) {
        return;
    }

    std::unordered_set<u64> taggedBits;
    if(!LC32CollectLiveTaggedBitsFromCollection(hostCollection, taggedBits) ||
       taggedBits.empty()) {
        return;
    }

    std::vector<u64> matchingBits;
    {
        LC32HostWeakRegistry &registry = LC32HostWeakMappings();
        std::lock_guard<std::mutex> lock(registry.mutex);
        if(registry.hostAddressIndexUsable) {
            for(u64 bits : taggedBits) {
                auto range =
                    registry.guestObjectsByHostAddress.equal_range(bits);
                for(auto it = range.first; it != range.second; ++it) {
                    auto entryIt = registry.entries.find(it->second);
                    if(entryIt != registry.entries.end() &&
                       entryIt->second->state ==
                           LC32HostWeakMappingState::Live &&
                       entryIt->second->lifetime ==
                           LC32HostMappingLifetime::Provisional) {
                        matchingBits.push_back(bits);
                        break;
                    }
                }
            }
        } else {
            for(const auto &mapping : registry.entries) {
                if(mapping.second->state == LC32HostWeakMappingState::Live &&
                   mapping.second->lifetime ==
                       LC32HostMappingLifetime::Provisional &&
                   taggedBits.count(mapping.second->expectedHostAddress)) {
                    matchingBits.push_back(
                        mapping.second->expectedHostAddress);
                }
            }
        }
    }

    for(u64 bits : matchingBits) {
        LC32AnchorExistingTaggedMemberToOwner(
            hostCollection, (id)(uintptr_t)bits);
    }
}

void LC32ReconcileTaggedCollectionOwnership(id hostCollection, bool clearAll) {
    LC32TaggedGuestOwnership *table =
        LC32RetainTaggedOwnershipTable(hostCollection, false);
    if(!table) return;

    std::vector<u32> toRelease;
    if(clearAll) {
        {
            std::lock_guard<std::mutex> lock(table->mutex);
            toRelease.reserve(table->members.size());
            for(const auto &entry : table->members) {
                if(entry.second) toRelease.push_back(entry.second);
            }
            table->members.clear();
            table->mutationsSinceReconcile = 0;
            ++table->mutationGeneration;
        }
    } else {
        size_t elementCount = 0;
        Class cls = object_getClass(hostCollection);
        const bool isManagedObject = LC32IsHostManagedObject(hostCollection);
        const CFTypeID typeID = !isManagedObject && cls &&
                ![(id)cls isGuestClass]
            ? CFGetTypeID((CFTypeRef)hostCollection) : 0;
        bool knownCollection = true;
        if(isManagedObject) {
            if(LC32ManagedObjectNativeIsFault(hostCollection)) {
                elementCount = 0;
            } else {
                NSDictionary *attrs =
                    LC32ManagedObjectNativeAttributesByName(hostCollection);
                elementCount = attrs ? attrs.count : 0;
            }
        } else if(typeID == CFDictionaryGetTypeID()) {
            const CFIndex c = CFDictionaryGetCount((CFDictionaryRef)hostCollection);
            elementCount = c > 0 ? (size_t)c : 0;
        } else if(typeID == CFArrayGetTypeID()) {
            const CFIndex c = CFArrayGetCount((CFArrayRef)hostCollection);
            elementCount = c > 0 ? (size_t)c : 0;
        } else if(typeID == CFSetGetTypeID()) {
            const CFIndex c = CFSetGetCount((CFSetRef)hostCollection);
            elementCount = c > 0 ? (size_t)c : 0;
        } else if(cls && ![(id)cls isGuestClass] &&
                  [hostCollection isKindOfClass:[NSOrderedSet class]]) {
            elementCount = [(NSOrderedSet *)hostCollection count];
        } else {
            knownCollection = false;
        }

        if(knownCollection) {
            bool shouldReconcile = false;
            u64 genBefore = 0;
            {
                std::lock_guard<std::mutex> lock(table->mutex);
                if(!table->members.empty()) {
                    ++table->mutationGeneration;
                    if(elementCount == 0) {
                        toRelease.reserve(table->members.size());
                        for(const auto &entry : table->members) {
                            if(entry.second) toRelease.push_back(entry.second);
                        }
                        table->members.clear();
                        table->mutationsSinceReconcile = 0;
                    } else {
                        ++table->mutationsSinceReconcile;
                        const size_t memberCount = table->members.size();
                        const size_t expectedMax =
                            typeID == CFDictionaryGetTypeID()
                                ? elementCount * 2 : elementCount;
                        shouldReconcile =
                            elementCount <= 256 ||
                            memberCount > expectedMax + 16 ||
                            table->mutationsSinceReconcile >= elementCount;
                        genBefore = table->mutationGeneration;
                    }
                }
            }
            if(shouldReconcile) {
                std::unordered_set<u64> liveBits;
                if(LC32CollectLiveTaggedBitsFromCollection(
                       hostCollection, liveBits)) {
                    std::lock_guard<std::mutex> lock(table->mutex);
                    if(table->mutationGeneration == genBefore) {
                        for(auto it = table->members.begin();
                            it != table->members.end();) {
                            if(liveBits.find(it->first) == liveBits.end()) {
                                if(it->second) toRelease.push_back(it->second);
                                it = table->members.erase(it);
                            } else {
                                ++it;
                            }
                        }
                        table->mutationsSinceReconcile = 0;
                    }
                }
            }
        }
    }

#if !__has_feature(objc_arc)
    [table release];
#endif
    for(u32 guestObject : toRelease) {
        LC32ReleaseGuestOrdinaryOwnership(guestObject);
    }
}

extern "C" u32 LC32GuestObjectForBorrowedOpaqueCFWithOwner(
        id hostOwner, const void *key, CFTypeRef object) {
    if(!object) return 0;
    if(!hostOwner || !key) return [(id)object guest_self];

    LC32OwnedGuestObjectAnchor *replaced = nil;
    u32 guestObject = 0;
    @synchronized(hostOwner) {
        LC32OwnedGuestObjectAnchor *existing =
            objc_getAssociatedObject(hostOwner, key);
        const u32 currentGuest = [(id)object guest_selfOrNull];
        if(existing && existing->guestObject &&
                existing->guestObject == currentGuest) {
            return existing->guestObject;
        }

        guestObject = LC32GuestObjectForOwnedHostObject(CFRetain(object));
        if(!guestObject) return 0;

        LC32OwnedGuestObjectAnchor *anchor = [LC32OwnedGuestObjectAnchor new];
        anchor->guestObject = guestObject;
        replaced = existing;
#if !__has_feature(objc_arc)
        [replaced retain];
#endif
        objc_setAssociatedObject(hostOwner, key, anchor,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
        [anchor release];
#endif
    }
#if !__has_feature(objc_arc)
    [replaced release];
#else
    replaced = nil;
#endif
    return guestObject;
}

extern "C" u32 LC32GuestObjectForOwnedHostObjectAddress(u64 object) {
    return LC32GuestObjectForOwnedHostObject(
        reinterpret_cast<CFTypeRef>(static_cast<uintptr_t>(object)));
}

static const char *LC32UnqualifiedType(const char *type) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    return type;
}

static char LC32VoidSingleFloatingArgumentType(const char *types) {
    if(!types) return '\0';
    auto skipOffset = [&]() {
        while(*types >= '0' && *types <= '9') types++;
    };
    auto consume = [&](char expected) {
        types = LC32UnqualifiedType(types);
        if(*types != expected) return false;
        types++;
        skipOffset();
        return true;
    };
    // Match only void(self, _cmd, float/double), not a floating field inside
    // an aggregate or a mixed signature needing additional register capture.
    if(!consume('v') || !consume('@') || !consume(':')) return '\0';
    types = LC32UnqualifiedType(types);
    const char argumentType = *types;
    if(argumentType != 'f' && argumentType != 'd') return '\0';
    types++;
    skipOffset();
    return *types == '\0' ? argumentType : '\0';
}

using LC32ProtocolMethodMap = std::unordered_map<SEL, const char *>;

static void LC32CollectProtocolMethodTypes(Protocol *protocol,
                                           BOOL instanceMethod,
                                           LC32ProtocolMethodMap &out,
                                           unsigned int depth) {
    if(!protocol || depth > 16) return;

    for(BOOL required : {YES, NO}) {
        unsigned int count = 0;
        struct objc_method_description *descriptions =
            protocol_copyMethodDescriptionList(
                protocol, required, instanceMethod, &count);
        for(unsigned int index = 0; index < count; index++) {
            if(descriptions[index].name && descriptions[index].types) {
                out.emplace(descriptions[index].name,
                            descriptions[index].types);
            }
        }
        free(descriptions);
    }

    unsigned int adoptedCount = 0;
    Protocol *__unsafe_unretained *adoptedProtocols =
        protocol_copyProtocolList(protocol, &adoptedCount);
    for(unsigned int index = 0; index < adoptedCount; index++) {
        LC32CollectProtocolMethodTypes(
            adoptedProtocols[index], instanceMethod, out, depth + 1);
    }
    free(adoptedProtocols);
}

static const LC32ProtocolMethodMap *LC32CachedProtocolMethodTypes(
        Protocol *protocol, BOOL instanceMethod) {
    if(!protocol) return nullptr;
    struct Key {
        Protocol *protocol;
        bool instanceMethod;
        bool operator==(const Key &other) const {
            return protocol == other.protocol &&
                instanceMethod == other.instanceMethod;
        }
    };
    struct KeyHash {
        size_t operator()(const Key &k) const {
            return std::hash<const void *>{}((__bridge const void *)k.protocol) ^
                (k.instanceMethod ? size_t(0x9e3779b97f4a7c15ull) : 0);
        }
    };
    struct Cache {
        std::mutex mutex;
        std::unordered_map<Key, std::unique_ptr<LC32ProtocolMethodMap>, KeyHash>
            entries;
    };
    static auto *cache = new Cache;
    const Key key{protocol, instanceMethod != NO};
    {
        const std::lock_guard<std::mutex> lock(cache->mutex);
        const auto it = cache->entries.find(key);
        if(it != cache->entries.end()) return it->second.get();
    }
    auto map = std::make_unique<LC32ProtocolMethodMap>();
    LC32CollectProtocolMethodTypes(protocol, instanceMethod, *map, 0);
    const std::lock_guard<std::mutex> lock(cache->mutex);
    auto [it, inserted] = cache->entries.emplace(key, std::move(map));
    return it->second.get();
}

static const LC32ProtocolMethodMap *LC32CachedNativeClassProtocolMethodTypes(
        Class nativeCls, BOOL instanceMethod) {
    if(!nativeCls) return nullptr;
    struct Key {
        Class cls;
        bool instanceMethod;
        bool operator==(const Key &other) const {
            return cls == other.cls && instanceMethod == other.instanceMethod;
        }
    };
    struct KeyHash {
        size_t operator()(const Key &k) const {
            return std::hash<const void *>{}((__bridge const void *)k.cls) ^
                (k.instanceMethod ? size_t(0x9e3779b97f4a7c15ull) : 0);
        }
    };
    struct Cache {
        std::mutex mutex;
        std::unordered_map<Key, std::unique_ptr<LC32ProtocolMethodMap>, KeyHash>
            entries;
    };
    static auto *cache = new Cache;
    const Key key{nativeCls, instanceMethod != NO};
    {
        const std::lock_guard<std::mutex> lock(cache->mutex);
        const auto it = cache->entries.find(key);
        if(it != cache->entries.end()) return it->second.get();
    }
    auto map = std::make_unique<LC32ProtocolMethodMap>();
    for(Class current = nativeCls; current;
            current = class_getSuperclass(current)) {
        unsigned int protocolCount = 0;
        Protocol *__unsafe_unretained *protocols =
            class_copyProtocolList(current, &protocolCount);
        for(unsigned int index = 0; index < protocolCount; index++) {
            const LC32ProtocolMethodMap *protoMap =
                LC32CachedProtocolMethodTypes(protocols[index], instanceMethod);
            if(!protoMap) continue;
            for(const auto &entry : *protoMap) {
                map->emplace(entry.first, entry.second);
            }
        }
        free(protocols);
    }
    const std::lock_guard<std::mutex> lock(cache->mutex);
    auto [it, inserted] = cache->entries.emplace(key, std::move(map));
    return it->second.get();
}

struct LC32ClassProtocolLookup {
    std::vector<const LC32ProtocolMethodMap *> guestProtocols;
    const LC32ProtocolMethodMap *nativeHierarchy = nullptr;

    void populate(Class ownerCls, BOOL instanceMethod) {
        guestProtocols.clear();
        nativeHierarchy = nullptr;
        Class current = ownerCls;
        // ownerCls itself may be unregistered during registerClass:, so never
        // message it with isGuestClass; treat it as guest and check registered
        // superclasses from class_getSuperclass(ownerCls) upwards.
        bool firstClass = true;
        for(; current; current = class_getSuperclass(current)) {
            if(!firstClass && ![(id)current isGuestClass]) {
                nativeHierarchy = LC32CachedNativeClassProtocolMethodTypes(
                    current, instanceMethod);
                break;
            }
            firstClass = false;
            unsigned int protocolCount = 0;
            Protocol *__unsafe_unretained *protocols =
                class_copyProtocolList(current, &protocolCount);
            for(unsigned int index = 0; index < protocolCount; index++) {
                const LC32ProtocolMethodMap *protoMap =
                    LC32CachedProtocolMethodTypes(
                        protocols[index], instanceMethod);
                if(protoMap && !protoMap->empty()) {
                    guestProtocols.push_back(protoMap);
                }
            }
            free(protocols);
        }
    }

    const char *lookup(SEL selector) const {
        for(const LC32ProtocolMethodMap *protoMap : guestProtocols) {
            const auto it = protoMap->find(selector);
            if(it != protoMap->end()) return it->second;
        }
        if(nativeHierarchy) {
            const auto it = nativeHierarchy->find(selector);
            if(it != nativeHierarchy->end()) return it->second;
        }
        return nullptr;
    }
};

static const char *LC32ClassHierarchyProtocolMethodTypes(
        Class cls, SEL selector, BOOL instanceMethod) {
    if(!cls) return nullptr;
    for(Class current = cls; current;
            current = class_getSuperclass(current)) {
        if(current != cls && ![(id)current isGuestClass]) {
            const LC32ProtocolMethodMap *nativeMap =
                LC32CachedNativeClassProtocolMethodTypes(
                    current, instanceMethod);
            if(nativeMap) {
                const auto it = nativeMap->find(selector);
                if(it != nativeMap->end()) return it->second;
            }
            return nullptr;
        }
        unsigned int protocolCount = 0;
        Protocol *__unsafe_unretained *protocols =
            class_copyProtocolList(current, &protocolCount);
        for(unsigned int index = 0; index < protocolCount; index++) {
            const LC32ProtocolMethodMap *protoMap =
                LC32CachedProtocolMethodTypes(protocols[index], instanceMethod);
            if(protoMap) {
                const auto it = protoMap->find(selector);
                if(it != protoMap->end()) {
                    free(protocols);
                    return it->second;
                }
            }
        }
        free(protocols);
    }
    return nullptr;
}

// Protocol adoption belongs to the ordinary class, but class methods are
// installed on its metaclass. Keep the owner available while a newly
// allocated class is still unregistered and cannot yet be found by name.
static const void *LC32ProtocolOwnerClassKey =
    &LC32ProtocolOwnerClassKey;

static Class LC32ProtocolOwnerClass(Class cls) {
    if(!class_isMetaClass(cls)) return cls;

    Class owner = (Class)objc_getAssociatedObject(
        (id)cls, LC32ProtocolOwnerClassKey);
    if(owner) return owner;
    return objc_lookUpClass(class_getName(cls));
}

/*
 * A guest CGFloat is encoded as `f`, while the same public method is `d` in
 * the ARM64 UIKit ABI.  Prefer the native declaration inherited by the mirror
 * class, then a native protocol declaration adopted anywhere in its class
 * hierarchy.
 */
static const char *LC32ExpectedHostMethodTypes(
        Class cls, SEL selector,
        const LC32ClassProtocolLookup *protocolLookup = nullptr) {
    Class superclass = class_getSuperclass(cls);
    Method inheritedMethod = superclass
        ? class_getInstanceMethod(superclass, selector)
        : nullptr;
    if(inheritedMethod) return method_getTypeEncoding(inheritedMethod);

    if(protocolLookup) {
        return protocolLookup->lookup(selector);
    }

    const BOOL instanceMethod = !class_isMetaClass(cls);
    return LC32ClassHierarchyProtocolMethodTypes(
        LC32ProtocolOwnerClass(cls), selector, instanceMethod);
}

static id LC32NativeNilObjectGetter(id self, SEL _cmd) {
    static std::atomic<bool> logged{false};
    if(!logged.exchange(true)) {
        fprintf(stderr,
            "LC32: native caller read -[%s %s]; guest value is a C "
            "pointer, returning nil\n",
            self ? class_getName(object_getClass(self)) : "(null)",
            _cmd ? sel_getName(_cmd) : "(null)");
    }
    return nil;
}

static void LC32NativeIgnoredObjectSetter(id self, SEL _cmd, id value) {
}

/*
 * Old engines sometimes reuse a native accessor selector with an unrelated
 * C pointer type.  OpenKODE's kdUIKitAppDelegate declares
 *     @property KDWindow *window;
 * while adopting UIApplicationDelegate, whose native window is a UIWindow.
 * Modern UIKit asks the app delegate for that window on its own (overlay
 * inset changes), and a C struct pointer can neither be bridged nor used as
 * a native object.  Guest callers dispatch through the guest runtime and
 * keep the real accessor; only native callers get a nil getter / ignored
 * setter instead of aborting in the return/argument bridge.
 */
static IMP LC32NativeObjectAccessorForGuestPointer(SEL selector,
                                                   const char *guestTypes,
                                                   const char *nativeTypes) {
    // Cheap rejection first: almost every method has neither a C pointer in
    // its guest encoding nor an object in the native one.
    if(!guestTypes || !nativeTypes || !strpbrk(guestTypes, "^*") ||
       !strchr(nativeTypes, '@')) {
        return nullptr;
    }
    NSMethodSignature *guestSignature = nil;
    NSMethodSignature *nativeSignature = nil;
    @try {
        guestSignature =
            [NSMethodSignature signatureWithObjCTypes:guestTypes];
        nativeSignature =
            [NSMethodSignature signatureWithObjCTypes:nativeTypes];
    } @catch(NSException *exception) {
        return nullptr;
    }
    if(!guestSignature || !nativeSignature ||
       guestSignature.numberOfArguments !=
           nativeSignature.numberOfArguments) {
        return nullptr;
    }
    auto isCPointer = [](const char *type) {
        type = LC32UnqualifiedType(type);
        return *type == '^' || *type == '*';
    };
    auto isObject = [](const char *type) {
        return *LC32UnqualifiedType(type) == '@';
    };
    auto isVoid = [](const char *type) {
        return *LC32UnqualifiedType(type) == 'v';
    };
    if(guestSignature.numberOfArguments == 2 &&
       isCPointer(guestSignature.methodReturnType) &&
       isObject(nativeSignature.methodReturnType)) {
        return (IMP)&LC32NativeNilObjectGetter;
    }
    /*
     * Setters only: a void * argument still carries a native nil to the
     * guest (LC32HostToGuestArgument round-trips 32-bit opaque tokens), so
     * a callback such as -didFinish:(void *) must keep reaching the guest.
     */
    const char *selectorName = selector ? sel_getName(selector) : "";
    const size_t selectorLength = strlen(selectorName);
    const bool setterSelector = selectorLength > 4 &&
        !strncmp(selectorName, "set", 3) &&
        strchr(selectorName, ':') == selectorName + selectorLength - 1;
    const char *guestArgument = guestSignature.numberOfArguments == 3
        ? LC32UnqualifiedType([guestSignature getArgumentTypeAtIndex:2])
        : "";
    if(setterSelector && guestSignature.numberOfArguments == 3 &&
       isVoid(guestSignature.methodReturnType) &&
       isVoid(nativeSignature.methodReturnType) &&
       isCPointer(guestArgument) && strncmp(guestArgument, "^v", 2) &&
       isObject([nativeSignature getArgumentTypeAtIndex:2])) {
        return (IMP)&LC32NativeIgnoredObjectSetter;
    }
    return nullptr;
}

@implementation LC32ObjCMethodResolver
+ (void)addMethod:(Method)method toClass:(Class)cls {
    class_addMethod(cls, method_getName(method), method_getImplementation(method), method_getTypeEncoding(method));
}

+ (void)addGuestIvar:(u32)guest_ivar toClass:(Class)cls {
    DynarmicHostString name(guest_ivar_getName(guest_ivar));
    DynarmicHostString typeEncoding(guest_ivar_getTypeEncoding(guest_ivar));
    const char *guestType = typeEncoding.hostPtr;
    while(*guestType && strchr("rnNoORVA", *guestType)) guestType++;
    u32 guestOffsetPointer = 0;
    if(!Dynarmic_read_guest_memory_checked(
            guest_ivar, &guestOffsetPointer, sizeof(guestOffsetPointer))) {
        guestOffsetPointer =
            Dynarmic_current_user_callbacks()->MemoryRead32(guest_ivar);
    }
    u32 guestOffset = 0;
    if(guestOffsetPointer) {
        if(!Dynarmic_read_guest_memory_checked(
                guestOffsetPointer, &guestOffset, sizeof(guestOffset))) {
            guestOffset =
                Dynarmic_current_user_callbacks()->MemoryRead32(
                    guestOffsetPointer);
        }
    }

    // According to https://github.com/Quotation/LongestCocoa#longest-objective-c-property-names, the longest public property has 56 characters
    // still, we need to add an assert
    char setterName[0x50];
    char literalIvarSetterName[0x50] = {};
    assert(strlen(name.hostPtr) + 4 < sizeof(setterName));
    if(name.hostPtr[0] == '_') {
        snprintf(setterName, sizeof(setterName)-1, "_set%c%s:", toupper(name.hostPtr[1]), &name.hostPtr[2]);
        // Some older nibs archive the literal ivar name as their KVC key.
        // KVC asks for set_btnGameMode: when the key is _btnGameMode, while
        // _setBtnGameMode: above is the accessor for the logical key
        // btnGameMode. Register both spellings against the same guest ivar.
        snprintf(literalIvarSetterName, sizeof(literalIvarSetterName)-1,
                 "set%s:", name.hostPtr);
    } else {
        snprintf(setterName, sizeof(setterName)-1, "set%c%s:", toupper(name.hostPtr[0]), &name.hostPtr[1]);
    }

    char setterTypeEncoding[10];
    snprintf(setterTypeEncoding, sizeof(setterTypeEncoding)-1,
             "v@:%c", *guestType);

    IMP setterImplementation = nullptr;
    switch(*guestType) {
        case '@':
        case '#':
            setterImplementation = (IMP)&LC32SetGuestNSObjectIvar;
            break;
        case 'B':
        case 'C':
        case 'I':
        case 'L':
        case 'Q':
        case 'S':
        case 'c':
        case 'i':
        case 'l':
        case 'q':
        case 's':
            setterImplementation = (IMP)&LC32SetGuestScalarIvar;
            break;
        case 'f':
            setterImplementation = (IMP)&LC32SetGuestFloatingIvar<float>;
            break;
        case 'd':
            setterImplementation = (IMP)&LC32SetGuestFloatingIvar<double>;
            break;
        default:
            printf("LC32: skipping ivar %s with unhandled type %s\n", name.hostPtr, typeEncoding.hostPtr);
            break;
    }
    if(setterImplementation) {
        SEL setterSelector = sel_registerName(setterName);
        if(class_addMethod(cls, setterSelector, setterImplementation,
                           setterTypeEncoding)) {
            LC32RegisterGuestIvarAccessor(
                cls, setterSelector, name.hostPtr, guestOffset, *guestType);
        }
        if(literalIvarSetterName[0]) {
            SEL literalSetterSelector =
                sel_registerName(literalIvarSetterName);
            if(class_addMethod(cls, literalSetterSelector,
                               setterImplementation, setterTypeEncoding)) {
                LC32RegisterGuestIvarAccessor(
                    cls, literalSetterSelector, name.hostPtr,
                    guestOffset, *guestType);
            }
        }
    }

    /*
     * Mirror the setters with KVC-compliant getters.  Without them the host
     * proxy has no accessor for a guest ivar, so KVC falls into
     * valueForUndefinedKey: and raises NSUnknownKeyException.  Register both
     * the raw underscore spelling (the literal ivar name) and the
     * property-cased spelling for underscored ivars, matching how KVC probes
     * both when the key itself is underscored.
     */
    char getterName[0x50];
    char propertyGetterName[0x50] = {};
    if(name.hostPtr[0] == '_') {
        snprintf(getterName, sizeof(getterName)-1, "%s", name.hostPtr);
        snprintf(propertyGetterName, sizeof(propertyGetterName)-1,
                 "%c%s", tolower(name.hostPtr[1]), &name.hostPtr[2]);
    } else {
        snprintf(getterName, sizeof(getterName)-1, "%s", name.hostPtr);
    }

    char getterTypeEncoding[10];
    snprintf(getterTypeEncoding, sizeof(getterTypeEncoding)-1,
             "%c@:", *guestType);

    IMP getterImplementation = nullptr;
    switch(*guestType) {
        case '@':
        case '#':
            getterImplementation = (IMP)&LC32GetGuestNSObjectIvar;
            break;
        case 'B':
        case 'C':
        case 'I':
        case 'L':
        case 'Q':
        case 'S':
        case 'c':
        case 'i':
        case 'l':
        case 'q':
        case 's':
            getterImplementation = (IMP)&LC32GetGuestScalarIvar;
            break;
        case 'f':
            getterImplementation = (IMP)&LC32GetGuestFloatingIvar<float>;
            break;
        case 'd':
            getterImplementation = (IMP)&LC32GetGuestFloatingIvar<double>;
            break;
        default:
            break;
    }
    if(getterImplementation) {
        SEL rawGetterSelector = sel_registerName(getterName);
        if(class_addMethod(cls, rawGetterSelector, getterImplementation,
                           getterTypeEncoding)) {
            LC32RegisterGuestIvarAccessor(
                cls, rawGetterSelector, name.hostPtr,
                guestOffset, *guestType);
        }
        if(propertyGetterName[0]) {
            SEL propertyGetterSelector =
                sel_registerName(propertyGetterName);
            if(class_addMethod(cls, propertyGetterSelector,
                               getterImplementation, getterTypeEncoding)) {
                LC32RegisterGuestIvarAccessor(
                    cls, propertyGetterSelector, name.hostPtr,
                    guestOffset, *guestType);
            }
        }
    }

    // We currently don't bind setter, just leaving here for future references
    // for getter booleans, we have to register total 3 variants: name, hasName and isName, since we don't want to run a LLM here to predict which is best ¯\_(ツ)_/¯
}

+ (BOOL)addGuestMethod:(u32)guest_method selector:(SEL)sel toClass:(Class)cls {
    return [self addGuestMethod:guest_method selector:sel toClass:cls
                 protocolLookup:nullptr];
}

static const char *LC32SkipOneObjCMethodType(const char *p) {
    if(!p || !*p) return nullptr;
    p = LC32UnqualifiedType(p);
    switch(*p) {
        case 'c': case 'C': case 'i': case 'I': case 's': case 'S':
        case 'l': case 'L': case 'q': case 'Q': case 'f': case 'd':
        case 'B': case 'v': case '*': case '#': case ':':
            return p + 1;
        case '@':
            if(p[1] == '?') return p + 2;
            if(p[1] == '"') {
                const char *end = strchr(p + 2, '"');
                return end ? end + 1 : nullptr;
            }
            return p + 1;
        case '^':
            return LC32SkipOneObjCMethodType(p + 1);
        case '{': case '(': case '[': {
            const char open = *p;
            const char close = open == '{' ? '}' : (open == '(' ? ')' : ']');
            int depth = 1;
            ++p;
            while(*p && depth > 0) {
                if(*p == open) ++depth;
                else if(*p == close) --depth;
                ++p;
            }
            return depth == 0 ? p : nullptr;
        }
        case 'b': {
            ++p;
            if(*p < '0' || *p > '9') return nullptr;
            while(*p >= '0' && *p <= '9') ++p;
            return p;
        }
        default:
            return nullptr;
    }
}

/*
 * Legacy games using class_addMethod() sometimes omit the '@' for self in
 * hand-written type strings (e.g. Firemint's Cloudcell SDK registers push
 * delegate callbacks with "v:@@" instead of "v@:@@").  The ObjC runtime
 * reports one fewer argument than the selector has, so LC32InvokeGuestSelectorRaw
 * drops the final argument (NSError or NSData) and leaves garbage in r3.
 * Repair the encoding when the first argument token is ':' and inserting '@'
 * makes the argument count match 2 + colonCount(sel).
 */
static bool LC32RepairMissingSelfMethodTypes(
        const char *types, SEL sel, std::string &repaired) {
    if(!types || !sel) return false;
    const char *afterReturn = LC32SkipOneObjCMethodType(types);
    if(!afterReturn || *afterReturn != ':') return false;

    const char *selectorName = sel_getName(sel);
    size_t expectedArgs = 2;
    for(const char *s = selectorName; s && *s; ++s) {
        if(*s == ':') ++expectedArgs;
    }

    size_t argCount = 0;
    const char *p = afterReturn;
    while(*p) {
        p = LC32SkipOneObjCMethodType(p);
        if(!p) return false;
        ++argCount;
        while(*p >= '0' && *p <= '9') ++p;
    }
    if(argCount + 1 != expectedArgs) return false;

    repaired.assign(types, afterReturn);
    repaired.push_back('@');
    repaired.append(afterReturn);
    return true;
}

+ (BOOL)addGuestMethod:(u32)guest_method
              selector:(SEL)sel
               toClass:(Class)cls
        protocolLookup:(const LC32ClassProtocolLookup *)protocolLookup {
    objc_method_32 host_method_32;
    Dynarmic_mem_1read(guest_method, sizeof(host_method_32), (char *)&host_method_32);
    DynarmicHostString host_method_types(host_method_32.method_types);
    if(!sel) {
        DynarmicHostString host_sel(host_method_32.method_name);
        sel = sel_registerName(host_sel.hostPtr);
    }
    LC32RegisterGuestSelectorMapping(
        sel, host_method_32.method_name);

    // The Objective-C runtime calls .cxx_construct/.cxx_destruct as
    // id (*)(id) / void (*)(id), without a selector argument, and guest C++
    // ivars/dealloc belong to the guest runtime. Likewise, guest libobjc
    // already invokes +load at image load and +initialize on first guest use;
    // forwarding host +initialize back to guest double-runs it (breaking
    // once-per-class invariants and deadlocking if guest libobjc is already
    // initializing the class or if host initializes the mirror on a foreign
    // thread). Native superclasses still run their own host +initialize.
    const char *selectorName = sel_getName(sel);
    if(!strcmp(selectorName, ".cxx_construct") ||
            !strcmp(selectorName, ".cxx_destruct") ||
            !strcmp(selectorName, "dealloc") ||
            (class_isMetaClass(cls) &&
             (!strcmp(selectorName, "initialize") ||
              !strcmp(selectorName, "load"))) ||
            (!class_isMetaClass(cls) &&
             LC32ClassInheritsFromManagedObject(cls) &&
             LC32SelectorIsNativeOwnershipSelector(selectorName))) {
        return NO;
    }

    const char *guestMethodTypes = host_method_types.hostPtr;
    std::string repairedGuestMethodTypes;
    if(LC32RepairMissingSelfMethodTypes(
            guestMethodTypes, sel, repairedGuestMethodTypes)) {
        fprintf(stderr,
            "LC32: repaired missing self in guest method encoding for "
            "%c[%s %s]: %s -> %s\n",
            class_isMetaClass(cls) ? '+' : '-', class_getName(cls),
            selectorName, guestMethodTypes, repairedGuestMethodTypes.c_str());
        guestMethodTypes = repairedGuestMethodTypes.c_str();
    }
    const char *expectedHostTypes =
        LC32ExpectedHostMethodTypes(cls, sel, protocolLookup);
    IMP nativeAccessor = LC32NativeObjectAccessorForGuestPointer(
        sel, guestMethodTypes, expectedHostTypes);
    if(nativeAccessor) {
        fprintf(stderr,
            "LC32: guest %c[%s %s] uses C pointer types (%s); native "
            "callers expecting %s get a %s\n",
            class_isMetaClass(cls) ? '+' : '-', class_getName(cls),
            selectorName, guestMethodTypes, expectedHostTypes,
            nativeAccessor == (IMP)&LC32NativeNilObjectGetter
                ? "nil object" : "no-op setter");
        return class_addMethod(cls, sel, nativeAccessor, expectedHostTypes) ||
            class_getInstanceMethod(cls, sel) != nullptr;
    }
    const char *installedMethodTypes = guestMethodTypes;
    const char guestReturnType = *LC32UnqualifiedType(guestMethodTypes);
    char hostReturnType = guestReturnType;
    IMP floatingImplementation = nullptr;
    if(guestReturnType == 'f' || guestReturnType == 'd') {
        if(expectedHostTypes) {
            const char expectedReturnType =
                *LC32UnqualifiedType(expectedHostTypes);
            if(expectedReturnType == 'f' || expectedReturnType == 'd') {
                installedMethodTypes = expectedHostTypes;
                hostReturnType = expectedReturnType;
            }
        }

        if(guestReturnType == 'f') {
            floatingImplementation = hostReturnType == 'd'
                ? (IMP)&LC32InvokeGuestSelectorGuestFloatHostDouble
                : (IMP)&LC32InvokeGuestSelectorGuestFloatHostFloat;
        } else {
            floatingImplementation = hostReturnType == 'f'
                ? (IMP)&LC32InvokeGuestSelectorGuestDoubleHostFloat
                : (IMP)&LC32InvokeGuestSelectorGuestDoubleHostDouble;
        }
        if(hostReturnType != guestReturnType) {
            fprintf(stderr,
                "LC32: floating return ABI for %s: guest %c -> host %c\n",
                selectorName, guestReturnType, hostReturnType);
        }
    }

    IMP implementation = floatingImplementation
        ? floatingImplementation
        : (IMP)&LC32InvokeGuestSelector;
    LC32ScalarCallbackSignature scalarSignature;
    const char *scalarHostTypes = installedMethodTypes;
    if(expectedHostTypes && LC32ParseScalarCallbackSignature(
            guestMethodTypes, expectedHostTypes, scalarSignature)) {
        scalarHostTypes = expectedHostTypes;
    }
    if(LC32ParseScalarCallbackSignature(
            guestMethodTypes, scalarHostTypes, scalarSignature)) {
        if(!LC32RegisterScalarCallback(cls, sel, scalarSignature)) return NO;
        implementation = (IMP)&LC32InvokeGuestSelectorScalars;
        installedMethodTypes = scalarHostTypes;
    }
    const char guestFloatingArgument =
        LC32VoidSingleFloatingArgumentType(guestMethodTypes);
    if(guestFloatingArgument) {
        const char expectedFloatingArgument =
            LC32VoidSingleFloatingArgumentType(expectedHostTypes);
        const char hostFloatingArgument = expectedFloatingArgument
            ? expectedFloatingArgument : guestFloatingArgument;
        if(guestFloatingArgument == 'f') {
            implementation = hostFloatingArgument == 'd'
                ? (IMP)&LC32InvokeGuestSelectorFloatingArgument<float, double>
                : (IMP)&LC32InvokeGuestSelectorFloatingArgument<float, float>;
        } else {
            implementation = hostFloatingArgument == 'f'
                ? (IMP)&LC32InvokeGuestSelectorFloatingArgument<double, float>
                : (IMP)&LC32InvokeGuestSelectorFloatingArgument<double, double>;
        }
        // Do not publish ARM32 argument offsets to native NSInvocation/KVC.
        installedMethodTypes = expectedFloatingArgument ? expectedHostTypes :
            (hostFloatingArgument == 'f' ? "v@:f" : "v@:d");
    }
    if(LC32CGSizeToCGSizeSignatureMatches(guestMethodTypes, 'f') &&
       LC32CGSizeToCGSizeSignatureMatches(expectedHostTypes, 'd')) {
        implementation =
            (IMP)&LC32InvokeGuestSelectorCGSizeToCGSize;
        installedMethodTypes = expectedHostTypes;
    }
    if(LC32PointObjectSignatureMatches(guestMethodTypes, 'f') &&
       LC32PointObjectSignatureMatches(expectedHostTypes, 'd')) {
        implementation =
            (IMP)&LC32InvokeGuestSelectorPointObject;
        installedMethodTypes = expectedHostTypes;
    }
    if(!strcmp(selectorName, "getCharacters:range:") &&
       LC32UniCharRangeSignatureMatches(guestMethodTypes, 'I')) {
        if(LC32UniCharRangeSignatureMatches(expectedHostTypes, 'Q')) {
            implementation =
                (IMP)&LC32InvokeGuestSelectorUniCharRange;
            installedMethodTypes = expectedHostTypes;
        }
    }
    if(!strcmp(selectorName, "read:maxLength:") &&
       LC32InputStreamReadSignatureMatches(guestMethodTypes, false)) {
        const char *readHostTypes = expectedHostTypes;
        if(!readHostTypes) {
            // Legacy stream adapters may duck-type NSInputStream directly
            // from NSObject. The exact selector and verified ARM32 signature
            // still identify a binary read primitive; publish the canonical
            // native declaration instead of the guest's 32-bit offsets.
            Method nativeRead = class_getInstanceMethod(
                objc_getClass("NSInputStream"), sel);
            readHostTypes = nativeRead ? method_getTypeEncoding(nativeRead) :
                "q@:^CQ";
        }
        if(LC32InputStreamReadSignatureMatches(readHostTypes, true)) {
            implementation = (IMP)&LC32InvokeGuestSelectorInputStreamRead;
            installedMethodTypes = readHostTypes;
        }
    }
    if(!strcmp(selectorName, "getObjects:range:") &&
       LC32ObjectRangeSignatureMatches(guestMethodTypes, 'I') &&
       LC32ObjectRangeSignatureMatches(expectedHostTypes, 'Q')) {
        implementation =
            (IMP)&LC32InvokeGuestSelectorObjectRange;
        installedMethodTypes = expectedHostTypes;
    }
    /*
     * KVO's opaque context has the same logical register ABI on both sides,
     * and LC32HostToGuestArgument safely round-trips the zero-extended ARM32
     * token.  Install the native declaration so Foundation reflection and
     * forwarding see ARM64-sized argument offsets instead of guest metadata.
     */
    if(!strcmp(selectorName,
               "observeValueForKeyPath:ofObject:change:context:")) {
        if(expectedHostTypes) installedMethodTypes = expectedHostTypes;
    }
    if(!strcmp(selectorName,
               "countByEnumeratingWithState:objects:count:") &&
            LC32FastEnumerationSignatureMatches(guestMethodTypes) &&
            LC32FastEnumerationSignatureMatches(expectedHostTypes)) {
        implementation =
            (IMP)&LC32InvokeGuestSelectorFastEnumeration;
        installedMethodTypes = expectedHostTypes;
    }
    if(strstr(installedMethodTypes, "{CGRect=")) {
        NSMethodSignature *signature =
            [NSMethodSignature signatureWithObjCTypes:installedMethodTypes];
        if(signature.numberOfArguments == 3) {
            const char *argumentType = [signature getArgumentTypeAtIndex:2];
            while(*argumentType && strchr("rnNoORVA", *argumentType)) {
                argumentType++;
            }
            if(!strncmp(argumentType, "{CGRect=", sizeof("{CGRect=") - 1)) {
                if(floatingImplementation) {
                    if(guestReturnType == 'f') {
                        implementation = hostReturnType == 'd'
                            ? (IMP)&LC32InvokeGuestSelectorCGRectGuestFloatHostDouble
                            : (IMP)&LC32InvokeGuestSelectorCGRectGuestFloatHostFloat;
                    } else {
                        implementation = hostReturnType == 'f'
                            ? (IMP)&LC32InvokeGuestSelectorCGRectGuestDoubleHostFloat
                            : (IMP)&LC32InvokeGuestSelectorCGRectGuestDoubleHostDouble;
                    }
                } else {
                    implementation = (IMP)&LC32InvokeGuestSelectorCGRect;
                }
            }
        }
    }
    if(LC32CGRectToCGRectSignatureMatches(guestMethodTypes, 'f') &&
       LC32CGRectToCGRectSignatureMatches(expectedHostTypes, 'd')) {
        implementation =
            (IMP)&LC32InvokeGuestSelectorCGRectToCGRect;
        installedMethodTypes = expectedHostTypes;
    }
    LC32AggregateCallbackSignature aggregateSignature;
    const char *aggregateHostTypes = guestMethodTypes;
    if(expectedHostTypes && LC32ParseAggregateCallbackSignature(
            guestMethodTypes, expectedHostTypes, aggregateSignature))
        aggregateHostTypes = expectedHostTypes;
    if(LC32ParseAggregateCallbackSignature(
            guestMethodTypes, aggregateHostTypes, aggregateSignature)) {
        auto &registry = LC32AggregateCallbacks();
        const std::lock_guard<std::mutex> lock(registry.mutex);
        registry.classes[cls].emplace(sel, std::move(aggregateSignature));
        implementation = (IMP)&LC32InvokeGuestSelectorAggregates;
        installedMethodTypes = aggregateHostTypes;
    }
    if(sel == @selector(respondsToSelector:)) {
        implementation = (IMP)&LC32InvokeGuestRespondsToSelector;
        installedMethodTypes = expectedHostTypes ?: installedMethodTypes;
    }
    return class_addMethod(cls, sel, implementation, installedMethodTypes) ||
        class_getInstanceMethod(cls, sel) != nullptr;
}


+ (void)addGuestProtocol:(u32)guest_protocol toClass:(Class)cls {
    DynarmicHostString host_protocolName(guest_protocol_getName(guest_protocol));
    Protocol *protocol = objc_getProtocol(host_protocolName.hostPtr);
    if(protocol) {
        class_addProtocol(cls, protocol);
    } else {
        printf("LC32: skipping nonexistent protocol %s\n", host_protocolName.hostPtr);
    }
}

+ (void)registerClass:(Class)clsObject
           guestClass:(u32)guestClass
       guestMetaClass:(u32)guestMetaClass {
    u32 count;
    u32 list;

    Class cls = object_getClass(clsObject);
    objc_setAssociatedObject((id)cls, LC32ProtocolOwnerClassKey,
                             (id)clsObject, OBJC_ASSOCIATION_ASSIGN);
    [self addMethod:class_getClassMethod(self, @selector(resolveClassMethod:)) toClass:cls];
    [self addMethod:class_getClassMethod(self, @selector(resolveInstanceMethod:)) toClass:cls];
    /* Do not message the unregistered class or metaclass here; declared
     * methods are installed eagerly below before objc_registerClassPair. */

    auto readGuestPointerList = [](u32 listAddress, u32 itemCount,
                                   std::vector<u32> &out) {
        out.clear();
        if(!listAddress || !itemCount) return;
        out.resize(itemCount);
        const size_t totalBytes = (size_t)itemCount * sizeof(u32);
        if(Dynarmic_read_guest_memory_checked(
                listAddress, out.data(), totalBytes)) {
            return;
        }
        auto *callbacks = Dynarmic_current_user_callbacks();
        for(u32 i = 0; i < itemCount; i++) {
            out[i] = callbacks->MemoryRead32(listAddress + i * (u32)sizeof(u32));
        }
    };
    std::vector<u32> items;

    // FIXME: can't call free on copied lists
    // Register protocols
    list = guest_class_copyProtocolList(guestClass, &count);
    readGuestPointerList(list, count, items);
    for(u32 guestProto : items) {
        [self addGuestProtocol:guestProto toClass:clsObject];
    }
    //if(list) guest_free(list);

    // Register class methods. Pass metaclass (cls) here!
    list = guest_class_copyMethodList(guestMetaClass, &count);
    readGuestPointerList(list, count, items);
    if(!items.empty()) {
        LC32ClassProtocolLookup classProtocolLookup;
        classProtocolLookup.populate(clsObject, NO);
        for(u32 guestMethod : items) {
            [self addGuestMethod:guestMethod selector:nil toClass:cls
                  protocolLookup:&classProtocolLookup];
        }
    }
    //if(list) guest_free(list);

    // Register instance methods
    list = guest_class_copyMethodList(guestClass, &count);
    readGuestPointerList(list, count, items);
    if(!items.empty()) {
        LC32ClassProtocolLookup instanceProtocolLookup;
        instanceProtocolLookup.populate(clsObject, YES);
        for(u32 guestMethod : items) {
            [self addGuestMethod:guestMethod selector:nil toClass:clsObject
                  protocolLookup:&instanceProtocolLookup];
        }
    }
    //if(list) guest_free(list);

    // Add synthetic ivar setters only after real guest methods. They are a
    // fallback for nib/KVC assignment when the binary has no setter; adding
    // them first would shadow an app's retaining property implementation.
    list = guest_class_copyIvarList(guestClass, &count);
    readGuestPointerList(list, count, items);
    for(u32 guestIvar : items) {
        [self addGuestIvar:guestIvar toClass:clsObject];
    }
    //if(list) guest_free(list);
}

// FIXME: currently using class_get*Method which may return superclass's method, but I guess this shouldn't affect anything
+ (BOOL)resolveClassMethod:(SEL)sel {
    LC32_DEBUG_PRINTF("resolveClassMethod %s\n", sel_getName(sel));
    /*
     * Native frameworks may ask about an optional selector from one of their
     * own queues.  Such a thread has no ARM32 JIT or guest stack.  All methods
     * present when the mirrored class was registered were already installed
     * above, so safely decline this dynamic fallback instead of borrowing a
     * different guest thread's execution context.
     */
    if(!Dynarmic_guest_thread_is_registered()) {
        return [super resolveClassMethod:sel];
    }
    u32 guest_sel = guest_sel_registerName(sel_getName(sel));
    u32 guest_method = guest_class_getClassMethod(self.guest_self, guest_sel);
    if(guest_method) {
        // +class returns the class object, not the metaclass which owns +methods.
        return [LC32ObjCMethodResolver addGuestMethod:guest_method selector:sel
            toClass:object_getClass((id)self)];
    }
    return [super resolveClassMethod:sel];
}

+ (BOOL)resolveInstanceMethod:(SEL)sel {
    LC32_DEBUG_PRINTF("resolveInstanceMethod %s\n", sel_getName(sel));
    if(!Dynarmic_guest_thread_is_registered()) {
        return [super resolveInstanceMethod:sel];
    }
    u32 guest_sel = guest_sel_registerName(sel_getName(sel));
    u32 guest_method = guest_class_getInstanceMethod(self.guest_self, guest_sel);
    if(guest_method) {
        return [LC32ObjCMethodResolver addGuestMethod:guest_method selector:sel toClass:self];
    }
    return [super resolveInstanceMethod:sel];
}
@end

static void LC32InstallNativeNSProxyBridge() {
    Class objectClass = objc_getClass("NSObject");
    LC32NativeNSProxyClass = objc_getClass("NSProxy");
    if(!objectClass || !LC32NativeNSProxyClass) {
        fprintf(stderr, "LC32: native Foundation root classes are unavailable\n");
        abort();
    }

    /* Categories on NSObject are not inherited by NSProxy, another root
     * class. Reuse only the private bridge entry points, on both the
     * class and metaclass so instance, class, and metaclass receivers work.
     * Keep native NSProxy allocation, ownership, dealloc, and forwarding
     * untouched; synthesized subclasses receive the usual mirror RR hooks. */
    static const char *const selectors[] = {
        "setGuestClass:", "isGuestClass", "setGuest_self:",
        "LC32_nativeMethodSignatureForSelector:instanceMethods:",
        "LC32_nativeProxyMethodSignatureForSelector:",
        "LC32_nativeProxyForwardInvocation:",
        "guest_selfOrNull", "LC32_bindGuestSelfIfAbsent:",
        "LC32_clearGuestSelfIfEqual:", "guest_self",
    };
    Class destinations[] = {
        LC32NativeNSProxyClass, object_getClass(LC32NativeNSProxyClass),
    };
    for(const char *name : selectors) {
        SEL selector = sel_registerName(name);
        Method source = class_getInstanceMethod(objectClass, selector);
        if(!source) {
            fprintf(stderr, "LC32: missing NSObject bridge method %s for NSProxy\n", name);
            abort();
        }
        for(Class destination : destinations) {
            if(class_addMethod(destination, selector, method_getImplementation(source),
                    method_getTypeEncoding(source))) continue;
            Method existing = class_getInstanceMethod(destination, selector);
            if(!existing || method_getImplementation(existing) != method_getImplementation(source) ||
                    strcmp(method_getTypeEncoding(existing), method_getTypeEncoding(source))) {
                fprintf(stderr, "LC32: conflicting native NSProxy bridge method %s\n", name);
                abort();
            }
        }
    }
}

__attribute__((constructor)) void LC32InstallGetClassHook() {
    LC32InstallNativeNSProxyBridge();
    objc_setHook_getClass(host_hook_getClass, &host_getClass);
}
