@import Darwin;
@import CoreGraphics;
#include "bridge.h"
#include "LC32CoreGraphicsHost.h"
#include "../../GuestFrameworks/CoreGraphics/LC32CoreGraphicsBridge.h"

#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <cmath>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <atomic>

namespace {

constexpr size_t kMaximumBitmapBytes = 256u * 1024u * 1024u;
constexpr size_t kMaximumColorComponents = 1024;
constexpr size_t kMaximumGradientStops = 4096;
constexpr size_t kMaximumGradientComponentsPerStop = 64;
constexpr size_t kMaximumPathPoints = 1024u * 1024u;
constexpr size_t kMaximumFontGlyphs = 1024u * 1024u;

struct BitmapBacking {
    CGContextRef context = nullptr;
    u32 guestData = 0;
    size_t guestBytesPerRow = 0;
    size_t hostBytesPerRow = 0;
    size_t height = 0;
    size_t guestByteCount = 0;
    std::unique_ptr<uint8_t[]> bytes;
    /* Guest-visible mirror of a bitmap whose pixels the guest never supplied
     * (a UIKit drawRect: backing store, or CGBitmapContextCreate(NULL, ...)).
     * ownsGuestData: guestData came from guest malloc and is ours to free.
     * externalBytes: host pixels owned by someone else (drawRect: contexts).
     * scopeDepth >= 1: the mirror belongs to the host-to-guest callback at
     * that depth on scopeThread and is written back when that call returns. */
    bool ownsGuestData = false;
    uint8_t *externalBytes = nullptr;
    int scopeDepth = 0;
    pthread_t scopeThread = nullptr;
    /* The host context has no pixel memory (a modern drawRect: context is
     * not a bitmap context). The guest draws into bytes, which are composited
     * into offscreenRect (user space) of the context when the mirror
     * retires. */
    bool offscreen = false;
    size_t width = 0;
    CGRect offscreenRect = CGRectNull;

    uint8_t *HostBytes() const {
        return bytes ? bytes.get() : externalBytes;
    }
};

struct DataProviderBacking {
    CGDataProviderRef provider = nullptr;
    std::vector<uint8_t> bytes;
    u32 guestInfo = 0;
    u32 guestData = 0;
    u32 guestSize = 0;
    u32 guestRelease = 0;
    std::atomic<bool> releaseCalled{false};
};

struct SnapshotProviderBacking {
    CGDataProviderRef snapshotProvider = nullptr;
    CGDataProviderRef originalProvider = nullptr;
    std::unique_ptr<uint8_t[]> bytes;
    std::atomic<bool> releaseCalled{false};
};

std::mutex dataProviderBackingsMutex;
std::unordered_map<CGDataProviderRef, std::shared_ptr<DataProviderBacking>>
    dataProviderBackings;
std::unordered_map<CGDataProviderRef, CGDataProviderRef>
    snapshotOriginalProviders;

std::shared_ptr<DataProviderBacking> FindDataProviderBacking(
        CGDataProviderRef provider) {
    if(!provider) return nullptr;
    std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
    const auto iterator = dataProviderBackings.find(provider);
    return iterator == dataProviderBackings.end() ? nullptr : iterator->second;
}

void ReleaseDataProviderBacking(void *info, const void *, size_t) {
    std::unique_ptr<std::shared_ptr<DataProviderBacking>> owner(
        static_cast<std::shared_ptr<DataProviderBacking> *>(info));
    const auto backing = *owner;
    backing->releaseCalled.store(true, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
        if(backing->provider) {
            const auto iterator = dataProviderBackings.find(backing->provider);
            if(iterator != dataProviderBackings.end() &&
                    iterator->second == backing) {
                dataProviderBackings.erase(iterator);
            }
            backing->provider = nullptr;
        }
    }
    if(!backing->guestRelease) return;
    u32 arguments[] = {
        backing->guestInfo, backing->guestData, backing->guestSize,
    };
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(backing->guestRelease, false, 3, arguments);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = backing->guestRelease;
    descriptor.argumentCount = 3;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    for(size_t index = 0; index < 3; ++index) {
        descriptor.arguments[index].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[index].value = arguments[index];
    }
    if(!Dynarmic_submit_guest_function_callback(&descriptor)) {
        std::fprintf(stderr,
            "LC32: could not deliver data-provider release callback\n");
    }
}

void ReleaseSnapshotProviderBacking(void *info, const void *, size_t) {
    std::unique_ptr<std::shared_ptr<SnapshotProviderBacking>> owner(
        static_cast<std::shared_ptr<SnapshotProviderBacking> *>(info));
    const auto snapshot = *owner;
    snapshot->releaseCalled.store(true, std::memory_order_release);
    CGDataProviderRef original = nullptr;
    {
        std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
        if(snapshot->snapshotProvider) {
            const auto iterator = snapshotOriginalProviders.find(
                snapshot->snapshotProvider);
            if(iterator != snapshotOriginalProviders.end() &&
                    iterator->second == snapshot->originalProvider) {
                snapshotOriginalProviders.erase(iterator);
            }
            snapshot->snapshotProvider = nullptr;
        }
        original = snapshot->originalProvider;
        snapshot->originalProvider = nullptr;
    }
    if(original) CGDataProviderRelease(original);
}

/* CGDataProviderCreateWithData references live caller-owned memory rather than
 * freezing a copy at creation time (e.g. The Quest creates one provider over
 * its software framebuffer and calls CGImageCreate each drawRect:). Snapshot
 * mutated guest bytes into a per-consumer provider while retaining the original
 * provider so releaseData timing and deferred drawRect: display lists both stay
 * sound, and reuse the original provider when the bytes have not changed. */
CGDataProviderRef SnapshotGuestDataProvider(CGDataProviderRef provider) {
    if(!provider) return nullptr;
    const auto backing = FindDataProviderBacking(provider);
    if(!backing || !backing->guestData || !backing->guestSize)
        return CGDataProviderRetain(provider);
    std::unique_ptr<uint8_t[]> live(new uint8_t[backing->guestSize]);
    if(Dynarmic_mem_1read(backing->guestData, backing->guestSize,
            reinterpret_cast<char *>(live.get())) != 0) {
        return CGDataProviderRetain(provider);
    }
    if(memcmp(live.get(), backing->bytes.data(), backing->guestSize) == 0) {
        return CGDataProviderRetain(provider);
    }
    auto snapshot = std::make_shared<SnapshotProviderBacking>();
    snapshot->bytes = std::move(live);
    snapshot->originalProvider = CGDataProviderRetain(provider);
    auto *owner = new std::shared_ptr<SnapshotProviderBacking>(snapshot);
    CGDataProviderRef snapshotProvider = CGDataProviderCreateWithData(
        owner, snapshot->bytes.get(), backing->guestSize,
        ReleaseSnapshotProviderBacking);
    if(!snapshotProvider) {
        if(!snapshot->releaseCalled.load(std::memory_order_acquire)) {
            CGDataProviderRelease(snapshot->originalProvider);
            snapshot->originalProvider = nullptr;
            delete owner;
        }
        return CGDataProviderRetain(provider);
    }
    {
        std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
        snapshot->snapshotProvider = snapshotProvider;
        snapshotOriginalProviders[snapshotProvider] = provider;
    }
    return snapshotProvider;
}

std::mutex bitmapBackingsMutex;
std::unordered_map<CGContextRef, BitmapBacking *> bitmapBackings;

/* Host-to-guest Objective-C callback nesting on this thread; see
 * LC32CoreGraphicsEnterGuestCallback. */
thread_local int guestCallbackDepth = 0;
std::atomic<int> scopedMirrorCount{0};

u32 AllocateGuestBitmapBytes(size_t byteCount) {
    if(!byteCount || byteCount > kMaximumBitmapBytes ||
            !Dynarmic_guest_thread_is_registered()) return 0;
    static std::atomic<u32> guestMalloc{0};
    u32 function = guestMalloc.load(std::memory_order_acquire);
    if(!function) {
        function = guest_dlsym("malloc");
        if(!function) return 0;
        guestMalloc.store(function, std::memory_order_release);
    }
    u32 arguments[] = {static_cast<u32>(byteCount)};
    const u32 address = static_cast<u32>(
        LC32InvokeGuestC(function, false, 1, arguments));
    if(address && static_cast<uint64_t>(address) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        guest_free(address);
        return 0;
    }
    return address;
}

/* Scoped drawRect: mirrors are requested every frame with the same size; keep
 * one freed buffer per thread instead of a multi-megabyte guest malloc/free
 * pair per frame. */
thread_local u32 cachedMirrorData = 0;
thread_local size_t cachedMirrorBytes = 0;

u32 TakeGuestMirrorBytes(size_t byteCount) {
    if(cachedMirrorData && cachedMirrorBytes == byteCount) {
        const u32 address = cachedMirrorData;
        cachedMirrorData = 0;
        cachedMirrorBytes = 0;
        return address;
    }
    return AllocateGuestBitmapBytes(byteCount);
}

void ReturnGuestMirrorBytes(u32 address, size_t byteCount) {
    if(!address || !Dynarmic_guest_thread_is_registered()) return;
    if(cachedMirrorData) guest_free(cachedMirrorData);
    cachedMirrorData = address;
    cachedMirrorBytes = byteCount;
}

bool TraceBitmapMirrors() {
    static const bool enabled = getenv("LC32_CG_MIRROR_LOG") != nullptr;
    return enabled;
}

using CGContextGetFillColorSpaceFunction =
    CGColorSpaceRef (*)(CGContextRef);

CGContextGetFillColorSpaceFunction GetContextFillColorSpaceFunction() {
    static const auto function =
        reinterpret_cast<CGContextGetFillColorSpaceFunction>(
            dlsym(RTLD_DEFAULT, "CGContextGetFillColorSpace"));
    return function;
}

void ReportMissingContextFillColorSpaceFunction() {
    static std::once_flag once;
    std::call_once(once, [] {
        std::fprintf(stderr,
            "LC32: CGContextSetFillColor is unavailable because the host "
            "does not export CGContextGetFillColorSpace\n");
    });
}

using CGContextGetStrokeColorSpaceFunction =
    CGColorSpaceRef (*)(CGContextRef);

CGContextGetStrokeColorSpaceFunction GetContextStrokeColorSpaceFunction() {
    static const auto function =
        reinterpret_cast<CGContextGetStrokeColorSpaceFunction>(
            dlsym(RTLD_DEFAULT, "CGContextGetStrokeColorSpace"));
    return function;
}

void ReportMissingContextStrokeColorSpaceFunction() {
    static std::once_flag once;
    std::call_once(once, [] {
        std::fprintf(stderr,
            "LC32: CGContextSetStrokeColor is unavailable because the host "
            "does not export CGContextGetStrokeColorSpace\n");
    });
}

bool ReadCoreGraphicsCall(u32 guestAddress, LC32CoreGraphicsCall &call) {
    struct {
        uint32_t version;
        uint32_t slotCount;
    } header = {};
    if(!guestAddress ||
       Dynarmic_mem_1read(guestAddress, sizeof(header),
           reinterpret_cast<char *>(&header)) != 0 ||
       header.version != LC32CoreGraphicsABIVersion ||
       header.slotCount > LC32CoreGraphicsMaxSlots) {
        return false;
    }

    call = {};
    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    const uint64_t slotsAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32CoreGraphicsCall, slots);
    if(slotsAddress > UINT32_MAX ||
       slotsAddress + byteCount > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    if(byteCount && Dynarmic_mem_1read(
            static_cast<u32>(slotsAddress),
            byteCount, reinterpret_cast<char *>(call.slots)) != 0) {
        return false;
    }
    return true;
}

bool RequireCoreGraphicsSlots(const LC32CoreGraphicsCall &call,
                              uint32_t count) {
    return call.slotCount == count;
}

u32 SlotU32(const LC32CoreGraphicsCall &call, size_t index) {
    return static_cast<u32>(call.slots[index]);
}

template<typename T>
T SlotHostObject(const LC32CoreGraphicsCall &call, size_t index) {
    return reinterpret_cast<T>(
        static_cast<uintptr_t>(call.slots[index]));
}

CGFloat SlotCGFloat(const LC32CoreGraphicsCall &call, size_t index) {
    const uint32_t bits = SlotU32(call, index);
    float value;
    memcpy(&value, &bits, sizeof(value));
    return static_cast<CGFloat>(value);
}

u32 ReturnCGFloat(CGFloat value) {
    const float narrowed = static_cast<float>(value);
    u32 bits;
    memcpy(&bits, &narrowed, sizeof(bits));
    return bits;
}

bool ReadGuestCGFloatArray(u32 guestAddress, size_t count,
                           bool nullable,
                           std::vector<CGFloat> &hostValues,
                           const CGFloat *&hostPointer) {
    hostPointer = nullptr;
    hostValues.clear();
    if(!guestAddress) return nullable;
    if(!count || count >
            (kMaximumGradientComponentsPerStop + 1) *
                kMaximumGradientStops ||
       count > SIZE_MAX / sizeof(float)) {
        return false;
    }

    const size_t byteCount = count * sizeof(float);
    if(static_cast<uint64_t>(guestAddress) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }

    std::vector<float> guestValues(count);
    if(Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(guestValues.data())) != 0) {
        return false;
    }
    hostValues.resize(count);
    for(size_t index = 0; index < count; ++index)
        hostValues[index] = static_cast<CGFloat>(guestValues[index]);
    hostPointer = hostValues.data();
    return true;
}

bool ReadGuestGradientLocations(u32 guestAddress, size_t count,
                                std::vector<CGFloat> &hostValues,
                                const CGFloat *&hostPointer) {
    if(!ReadGuestCGFloatArray(guestAddress, count, true,
            hostValues, hostPointer)) {
        return false;
    }
    if(!hostPointer) return true;

    CGFloat previous = 0;
    for(size_t index = 0; index < count; ++index) {
        const CGFloat location = hostPointer[index];
        if(!std::isfinite(location) || location < 0 || location > 1 ||
           (index && location < previous)) {
            return false;
        }
        previous = location;
    }
    return true;
}

bool ReadGuestPoints(u32 guestAddress, size_t count,
                     std::vector<CGPoint> &hostPoints) {
    hostPoints.clear();
    if(!guestAddress || !count || count > kMaximumPathPoints) {
        return false;
    }

    const size_t componentCount = count * 2;
    const size_t byteCount = componentCount * sizeof(float);
    if(static_cast<uint64_t>(guestAddress) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }

    std::vector<float> guestValues(componentCount);
    if(Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(guestValues.data())) != 0) {
        return false;
    }

    hostPoints.resize(count);
    for(size_t index = 0; index < count; ++index) {
        hostPoints[index] = CGPointMake(
            static_cast<CGFloat>(guestValues[index * 2]),
            static_cast<CGFloat>(guestValues[index * 2 + 1]));
    }
    return true;
}

// Geometry is CGFloat/double on the host and tightly packed float on ARM32.
bool WriteGuestGeometry(u32 address, const CGFloat *values, size_t count) {
    if(!address || count > 6 || static_cast<uint64_t>(address) +
            count * sizeof(float) > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    float narrowed[6];
    for(size_t i = 0; i < count; ++i) narrowed[i] = static_cast<float>(values[i]);
    return Dynarmic_mem_1write(address, count * sizeof(float),
        reinterpret_cast<char *>(narrowed)) == 0;
}

bool WriteGuestRect(u32 guestAddress, CGRect rect) {
    if(!guestAddress || static_cast<uint64_t>(guestAddress) +
            4 * sizeof(float) > static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    float guestRect[] = {
        static_cast<float>(rect.origin.x),
        static_cast<float>(rect.origin.y),
        static_cast<float>(rect.size.width),
        static_cast<float>(rect.size.height),
    };
    return Dynarmic_mem_1write(guestAddress, sizeof(guestRect),
        reinterpret_cast<char *>(guestRect)) == 0;
}

CGRect SlotRect(const LC32CoreGraphicsCall &call, size_t first) {
    return CGRectMake(SlotCGFloat(call, first),
        SlotCGFloat(call, first + 1), SlotCGFloat(call, first + 2),
        SlotCGFloat(call, first + 3));
}

bool SlotOptionalTransform(const LC32CoreGraphicsCall &call,
                           size_t presenceIndex, size_t first,
                           CGAffineTransform &storage,
                           const CGAffineTransform *&transform) {
    const u32 present = SlotU32(call, presenceIndex);
    if(!present) {
        transform = nullptr;
        return true;
    }
    if(present != 1) return false;
    storage = CGAffineTransformMake(
        SlotCGFloat(call, first), SlotCGFloat(call, first + 1),
        SlotCGFloat(call, first + 2), SlotCGFloat(call, first + 3),
        SlotCGFloat(call, first + 4), SlotCGFloat(call, first + 5));
    transform = &storage;
    return true;
}

BitmapBacking *FindBitmapBacking(CGContextRef context) {
    std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
    const auto iterator = bitmapBackings.find(context);
    return iterator == bitmapBackings.end() ? nullptr : iterator->second;
}

void SyncBitmapBacking(CGContextRef context,
                       BitmapBacking *backing) {
    if(!backing || !backing->guestData || !backing->guestByteCount) return;
    CGContextFlush(context);
    auto *data = static_cast<uint8_t *>(CGBitmapContextGetData(context));
    if(!data) return;
    if(backing->guestBytesPerRow == backing->hostBytesPerRow) {
        (void)Dynarmic_mem_1write(backing->guestData,
            backing->guestByteCount, reinterpret_cast<char *>(data));
        return;
    }
    for(size_t row = 0; row < backing->height; ++row) {
        const u32 guestRow = backing->guestData +
            static_cast<u32>(row * backing->guestBytesPerRow);
        (void)Dynarmic_mem_1write(guestRow, backing->guestBytesPerRow,
            reinterpret_cast<char *>(data + row * backing->hostBytesPerRow));
    }
}

/* The guest owns the buffer it passed to CGBitmapContextCreate and may write
 * it directly between calls: Gamevil's glyph cache (Zenonia 4/5) clears its
 * bitmap with memset before drawing each glyph. Bring those writes into the
 * host copy before Core Graphics composites over it, or every glyph lands on
 * all the previous ones and SyncBitmapBacking pushes the pile back. */
void PullBitmapBacking(BitmapBacking *backing) {
    uint8_t *hostBytes = backing ? backing->HostBytes() : nullptr;
    if(!backing || !backing->guestData || !backing->guestByteCount ||
            !hostBytes) return;
    if(backing->guestBytesPerRow == backing->hostBytesPerRow) {
        (void)Dynarmic_mem_1read(backing->guestData, backing->guestByteCount,
            reinterpret_cast<char *>(hostBytes));
        return;
    }
    for(size_t row = 0; row < backing->height; ++row) {
        const u32 guestRow = backing->guestData +
            static_cast<u32>(row * backing->guestBytesPerRow);
        (void)Dynarmic_mem_1read(guestRow, backing->guestBytesPerRow,
            reinterpret_cast<char *>(hostBytes +
                row * backing->hostBytesPerRow));
    }
}

bool OpcodeWritesBitmap(LC32CoreGraphicsOpcode opcode) {
    switch(opcode) {
        /* Not a write, but it reads pixels the guest may have stored
         * directly into its buffer since the last synchronization. */
        case LC32CoreGraphicsOpBitmapContextCreateImage:
        case LC32CoreGraphicsOpBitmapContextGetData:
        case LC32CoreGraphicsOpContextClearRect:
        case LC32CoreGraphicsOpContextDrawLayerAtPoint:
        case LC32CoreGraphicsOpContextDrawLayerInRect:
        case LC32CoreGraphicsOpContextDrawLinearGradient:
        case LC32CoreGraphicsOpContextDrawPath:
        case LC32CoreGraphicsOpContextDrawRadialGradient:
        case LC32CoreGraphicsOpContextDrawTiledImage:
        case LC32CoreGraphicsOpContextEndTransparencyLayer:
        case LC32CoreGraphicsOpContextFillEllipseInRect:
        case LC32CoreGraphicsOpContextFillPath:
        case LC32CoreGraphicsOpContextFillRect:
        case LC32CoreGraphicsOpContextFlush:
        case LC32CoreGraphicsOpContextShowGlyphsAtPoint:
        case LC32CoreGraphicsOpContextShowGlyphsAtPositions:
        case LC32CoreGraphicsOpContextStrokeEllipseInRect:
        case LC32CoreGraphicsOpContextStrokeLineSegments:
        case LC32CoreGraphicsOpContextStrokePath:
        case LC32CoreGraphicsOpContextStrokeRect:
            return true;
        default:
            return false;
    }
}

void ReleaseBitmapBacking(void *releaseInfo, void *) {
    auto *backing = static_cast<BitmapBacking *>(releaseInfo);
    if(!backing) return;
#ifdef LC32_TRACE_COREGRAPHICS
    {
        std::fprintf(stderr,
            "LC32 CG: release bitmap backing=%p context=%p guest=0x%08x bytes=%zu\n",
            backing, backing->context, backing->guestData,
            backing->guestByteCount);
    }
#endif
    /* A failed CGBitmapContextCreateWithData can synchronously invoke the
     * release callback before returning NULL. The creator still owns the
     * bookkeeping object until it has observed that return value. */
    if(!backing->context) return;
    /*
     * Do not copy pixels back here. Core Graphics invokes this callback only
     * while destroying the context, after the guest is allowed to have freed
     * the buffer supplied to CGBitmapContextCreate. Mutating operations and
     * CGBitmapContextGetData synchronize while that guest buffer is live.
     */
    if(backing->context) {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        const auto iterator = bitmapBackings.find(backing->context);
        if(iterator != bitmapBackings.end() && iterator->second == backing)
            bitmapBackings.erase(iterator);
    }
    if(backing->ownsGuestData && backing->guestData) {
        /* The mirror was allocated for CGBitmapContextGetData on a context
         * created without guest pixels. Off a guest thread it is leaked
         * rather than freed from the wrong allocator context. */
        if(Dynarmic_guest_thread_is_registered())
            guest_free(backing->guestData);
    }
    delete backing;
}

void RegisterHostMirror(CGContextRef context, BitmapBacking *backing) {
    backing->context = CGContextRetain(context);
    backing->scopeDepth = guestCallbackDepth;
    backing->scopeThread = pthread_self();
    {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        bitmapBackings[context] = backing;
    }
    scopedMirrorCount.fetch_add(1, std::memory_order_relaxed);
}

extern "C" CGFloat LC32UIKitGuestMainScreenScale(void);

/* iOS 3/4 drew UIView content into a CPU bitmap (unpadded 32-bit BGRx rows of
 * the layer's device size), and games wrote it directly. Recreate that for a
 * drawRect: context that has no pixels: the clip box in backing pixels,
 * capped at the screen scale the guest sees (the host context may be at a
 * higher native scale, e.g. 3x vs 2x in Wild Frontier, or lowered by the game
 * via setContentScaleFactor:1.0f, as in Inotia 1 / feanor2i), opaque little-endian xRGB. */
u32 MirrorOffscreen(CGContextRef context) {
    if(guestCallbackDepth <= 0) return 0;
    const CGRect clip = CGContextGetClipBoundingBox(context);
    if(CGRectIsNull(clip) || CGRectIsInfinite(clip) || CGRectIsEmpty(clip))
        return 0;
    const CGAffineTransform ctm = CGContextGetCTM(context);
    const CGFloat det = ctm.a * ctm.d - ctm.b * ctm.c;
    if(!(std::fabs(det) > 1e-6) || !std::isfinite(det)) return 0;
    const CGRect backingRect = CGRectApplyAffineTransform(clip, ctm);
    if(CGRectIsNull(backingRect) || CGRectIsInfinite(backingRect) ||
            CGRectIsEmpty(backingRect))
        return 0;
    CGFloat guestScale = LC32UIKitGuestMainScreenScale();
    if(!(guestScale >= 1) || !std::isfinite(guestScale)) guestScale = 1;
    const CGFloat ctmScale = std::min(
        std::hypot(ctm.a, ctm.b), std::hypot(ctm.c, ctm.d));
    const CGFloat scaleFactor =
        (ctmScale > guestScale && std::isfinite(ctmScale))
            ? (guestScale / ctmScale) : 1.0;
    const size_t width = static_cast<size_t>(
        std::lround(backingRect.size.width * scaleFactor));
    const size_t height = static_cast<size_t>(
        std::lround(backingRect.size.height * scaleFactor));
    if(TraceBitmapMirrors()) {
        std::fprintf(stderr,
            "LC32 CG mirror: offscreen clip=(%.1f,%.1f %.1fx%.1f) "
            "backing=(%.1f,%.1f %.1fx%.1f) guestScale=%.1f ctmScale=%.2f "
            "pixels=%zux%zu\n",
            clip.origin.x, clip.origin.y, clip.size.width, clip.size.height,
            backingRect.origin.x, backingRect.origin.y,
            backingRect.size.width, backingRect.size.height,
            guestScale, ctmScale, width, height);
    }
    if(!width || !height || width > 16384 || height > 16384) return 0;
    const size_t bytesPerRow = width * 4;
    if(bytesPerRow > kMaximumBitmapBytes / height) return 0;
    const size_t byteCount = bytesPerRow * height;
    const u32 guestData = TakeGuestMirrorBytes(byteCount);
    if(!guestData) return 0;
    auto *backing = new BitmapBacking();
    backing->bytes = std::make_unique<uint8_t[]>(byteCount);
    memset(backing->bytes.get(), 0, byteCount);
    (void)Dynarmic_mem_1write(guestData, byteCount,
        reinterpret_cast<char *>(backing->bytes.get()));
    backing->guestData = guestData;
    backing->guestBytesPerRow = bytesPerRow;
    backing->hostBytesPerRow = bytesPerRow;
    backing->width = width;
    backing->height = height;
    backing->guestByteCount = byteCount;
    backing->ownsGuestData = true;
    backing->offscreen = true;
    backing->offscreenRect = backingRect;
    RegisterHostMirror(context, backing);
    return guestData;
}

void CompositeOffscreen(BitmapBacking *backing) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    /* drawRect: contexts record a display list and decode the image later,
     * so the image owns the pixels. */
    uint8_t *pixels = backing->bytes.release();
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr,
        pixels, backing->guestByteCount,
        [](void *, const void *data, size_t) {
            delete[] static_cast<const uint8_t *>(data);
        });
    if(!provider) delete[] pixels;
    CGImageRef image = space && provider ? CGImageCreate(backing->width,
        backing->height, 8, 32, backing->hostBytesPerRow, space,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, provider,
        nullptr, false, kCGRenderingIntentDefault) : nullptr;
    if(image) {
        /* CGBitmapContextGetData writes raw backing pixels independent of the
         * guest's CTM (Inotia 1 / feanor2i flips CTM before calling GetData
         * and leaves it flipped). Invert the current CTM back to Y-up backing
         * space so CGContextDrawImage always places row 0 at the top of the
         * view. */
        const CGAffineTransform currentCTM = CGContextGetCTM(backing->context);
        const CGFloat det =
            currentCTM.a * currentCTM.d - currentCTM.b * currentCTM.c;
        if(std::fabs(det) > 1e-6 && std::isfinite(det)) {
            CGContextSaveGState(backing->context);
            CGContextConcatCTM(backing->context,
                CGAffineTransformInvert(currentCTM));
            CGContextSetBlendMode(backing->context, kCGBlendModeCopy);
            CGContextSetInterpolationQuality(backing->context,
                kCGInterpolationNone);
            CGContextDrawImage(backing->context, backing->offscreenRect, image);
            CGContextRestoreGState(backing->context);
        }
        CGImageRelease(image);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
}

/* Give the guest a pointer it can write for a context whose pixels live only
 * in host memory. Old games (Wild Frontier) call
 * CGBitmapContextGetData(UIGraphicsGetCurrentContext()) inside drawRect: and
 * blit their framebuffer into it directly. */
u32 MirrorHostBitmap(CGContextRef context) {
    CGContextFlush(context);
    auto *hostBytes = static_cast<uint8_t *>(CGBitmapContextGetData(context));
    const size_t bytesPerRow = CGBitmapContextGetBytesPerRow(context);
    const size_t height = CGBitmapContextGetHeight(context);
    if(TraceBitmapMirrors()) {
        std::fprintf(stderr,
            "LC32 CG mirror: request context=%p data=%p %zux%zu bpr=%zu bpc=%zu bpp=%zu info=0x%x depth=%d\n",
            context, hostBytes, CGBitmapContextGetWidth(context), height,
            bytesPerRow, CGBitmapContextGetBitsPerComponent(context),
            CGBitmapContextGetBitsPerPixel(context),
            static_cast<unsigned>(CGBitmapContextGetBitmapInfo(context)),
            guestCallbackDepth);
    }
    if(!hostBytes) return MirrorOffscreen(context);
    if(!bytesPerRow || !height ||
            bytesPerRow > kMaximumBitmapBytes / height) return 0;
    const size_t byteCount = bytesPerRow * height;
    const bool scoped = guestCallbackDepth > 0;
    const u32 guestData = scoped ? TakeGuestMirrorBytes(byteCount)
        : AllocateGuestBitmapBytes(byteCount);
    if(!guestData) return 0;
    if(Dynarmic_mem_1write(guestData, byteCount,
            reinterpret_cast<char *>(hostBytes)) != 0) {
        guest_free(guestData);
        return 0;
    }
    auto *backing = new BitmapBacking();
    backing->guestData = guestData;
    backing->guestBytesPerRow = bytesPerRow;
    backing->hostBytesPerRow = bytesPerRow;
    backing->width = CGBitmapContextGetWidth(context);
    backing->height = height;
    backing->guestByteCount = byteCount;
    backing->ownsGuestData = true;
    backing->externalBytes = hostBytes;
    RegisterHostMirror(context, backing);
    return guestData;
}

/* Write a host-context mirror back into the host pixels and drop it. */
void RetireHostMirror(BitmapBacking *backing) {
    PullBitmapBacking(backing);
    if(backing->offscreen) CompositeOffscreen(backing);
    {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        const auto iterator = bitmapBackings.find(backing->context);
        if(iterator != bitmapBackings.end() && iterator->second == backing)
            bitmapBackings.erase(iterator);
    }
    scopedMirrorCount.fetch_sub(1, std::memory_order_relaxed);
    if(backing->scopeDepth > 0)
        ReturnGuestMirrorBytes(backing->guestData, backing->guestByteCount);
    else if(Dynarmic_guest_thread_is_registered())
        guest_free(backing->guestData);
    CGContextRelease(backing->context);
    delete backing;
}

} // namespace

__BEGIN_DECLS

void LC32CoreGraphicsSyncBitmapBacking(CGContextRef context) {
    if(context) SyncBitmapBacking(context, FindBitmapBacking(context));
}

void LC32CoreGraphicsPrepareBitmapBacking(CGContextRef context) {
    if(context) PullBitmapBacking(FindBitmapBacking(context));
}

int LC32CoreGraphicsEnterGuestCallback(void) {
    return ++guestCallbackDepth;
}

void LC32CoreGraphicsLeaveGuestCallback(int depth) {
    guestCallbackDepth = depth - 1;
    if(!scopedMirrorCount.load(std::memory_order_relaxed)) return;
    const pthread_t thread = pthread_self();
    std::vector<BitmapBacking *> finished;
    {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        for(const auto &entry : bitmapBackings) {
            BitmapBacking *backing = entry.second;
            if((backing->externalBytes || backing->offscreen) &&
                    backing->scopeDepth >= depth &&
                    pthread_equal(backing->scopeThread, thread))
                finished.push_back(backing);
        }
    }
    for(BitmapBacking *backing : finished) RetireHostMirror(backing);
}

void LC32CoreGraphicsReleaseHostedMirror(CGContextRef context) {
    if(!context || !scopedMirrorCount.load(std::memory_order_relaxed)) return;
    BitmapBacking *backing = FindBitmapBacking(context);
    if(backing && (backing->externalBytes || backing->offscreen))
        RetireHostMirror(backing);
}

u32 LC32_CoreGraphics_Dispatch(u32 opcode, u32 guestCall, u32) {
    LC32CoreGraphicsCall call;
    if(!ReadCoreGraphicsCall(guestCall, call)) return 0;
    if(call.slotCount && OpcodeWritesBitmap(
            static_cast<LC32CoreGraphicsOpcode>(opcode))) {
        PullBitmapBacking(FindBitmapBacking(
            SlotHostObject<CGContextRef>(call, 0)));
    }

    switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
        case LC32CoreGraphicsOpBitmapContextCreate: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            const size_t width = SlotU32(call, 1);
            const size_t height = SlotU32(call, 2);
            const size_t bytesPerRow = SlotU32(call, 4);
            if(height && bytesPerRow > kMaximumBitmapBytes / height)
                return 0;
            const size_t byteCount = bytesPerRow * height;
            if(byteCount > kMaximumBitmapBytes) return 0;
            const u32 guestData = SlotU32(call, 0);
#ifdef LC32_TRACE_COREGRAPHICS
            {
                std::fprintf(stderr,
                    "LC32 CG: bitmap create guest=0x%08x size=%zux%zu bpc=%u bpr=%zu cs=%p info=0x%08x bytes=%zu\n",
                    guestData, width, height, SlotU32(call, 3), bytesPerRow,
                    SlotHostObject<CGColorSpaceRef>(call, 5),
                    SlotU32(call, 6), byteCount);
            }
#endif
            if(guestData && static_cast<uint64_t>(guestData) + byteCount >
                    static_cast<uint64_t>(UINT32_MAX) + 1)
                return 0;

            BitmapBacking *backing = nullptr;
            void *hostData = nullptr;
            CGColorSpaceRef colorSpace =
                SlotHostObject<CGColorSpaceRef>(call, 5);
            size_t hostBytesPerRow = bytesPerRow;
            const u32 alphaInfo = SlotU32(call, 6) &
                static_cast<u32>(kCGBitmapAlphaInfoMask);
            const bool isEightBitRGBA = SlotU32(call, 3) == 8 &&
                colorSpace &&
                CGColorSpaceGetModel(colorSpace) == kCGColorSpaceModelRGB &&
                alphaInfo >= kCGImageAlphaPremultipliedLast &&
                alphaInfo <= kCGImageAlphaNoneSkipFirst &&
                bytesPerRow >= width * 4;
            if(guestData && isEightBitRGBA && hostBytesPerRow % 16) {
                hostBytesPerRow = (hostBytesPerRow + 15) & ~size_t(15);
            }
            if(height && hostBytesPerRow > kMaximumBitmapBytes / height)
                return 0;
            const size_t hostByteCount = hostBytesPerRow * height;
            if(!guestData) {
                /* No guest pixels: let Core Graphics validate the format and
                 * pick the row size, then own the pixels here so that
                 * CGBitmapContextGetData can later expose them to the guest
                 * (the guest mirror is created lazily, and freed with the
                 * context by ReleaseBitmapBacking). */
                CGContextRef probe = CGBitmapContextCreate(nullptr, width,
                    height, SlotU32(call, 3), bytesPerRow, colorSpace,
                    SlotU32(call, 6));
                if(!probe) return 0;
                hostBytesPerRow = CGBitmapContextGetBytesPerRow(probe);
                CGContextRelease(probe);
                if(!height || !hostBytesPerRow ||
                        hostBytesPerRow > kMaximumBitmapBytes / height)
                    return 0;
                backing = new BitmapBacking();
                backing->guestBytesPerRow = hostBytesPerRow;
                backing->hostBytesPerRow = hostBytesPerRow;
                backing->height = height;
                backing->guestByteCount = hostBytesPerRow * height;
                backing->bytes = std::make_unique<uint8_t[]>(
                    backing->guestByteCount);
                memset(backing->bytes.get(), 0, backing->guestByteCount);
                hostData = backing->bytes.get();
            } else if(guestData) {
                backing = new BitmapBacking();
                backing->guestData = guestData;
                backing->guestBytesPerRow = bytesPerRow;
                backing->hostBytesPerRow = hostBytesPerRow;
                backing->height = height;
                backing->guestByteCount = byteCount;
                if(hostByteCount) {
                    backing->bytes = std::make_unique<uint8_t[]>(hostByteCount);
                    memset(backing->bytes.get(), 0, hostByteCount);
                    bool copied = true;
                    for(size_t row = 0; row < height; ++row) {
                        const u32 guestRow = guestData +
                            static_cast<u32>(row * bytesPerRow);
                        if(Dynarmic_mem_1read(guestRow, bytesPerRow,
                                reinterpret_cast<char *>(backing->bytes.get() +
                                    row * hostBytesPerRow)) != 0) {
                            copied = false;
                            break;
                        }
                    }
                    if(!copied) {
                            delete backing;
                            return 0;
                    }
                    hostData = backing->bytes.get();
                }
            }

            CGContextRef context = backing
                ? CGBitmapContextCreateWithData(hostData, width, height,
                    SlotU32(call, 3), hostBytesPerRow, colorSpace,
                    SlotU32(call, 6), ReleaseBitmapBacking, backing)
                : CGBitmapContextCreate(nullptr, width, height,
                    SlotU32(call, 3), bytesPerRow, colorSpace,
                    SlotU32(call, 6));
#ifdef LC32_TRACE_COREGRAPHICS
            {
                std::fprintf(stderr,
                    "LC32 CG: bitmap result context=%p backing=%p guest-bpr=%zu host-bpr=%zu\n",
                    context, backing, bytesPerRow, hostBytesPerRow);
            }
#endif
            if(!context) {
                delete backing;
                return 0;
            }
            if(backing) {
                backing->context = context;
                std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
                bitmapBackings.emplace(context, backing);
            }
            return LC32GuestObjectForOwnedHostObject(context);
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceRGB: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
            if(!colorSpace) return 0;
            return LC32GuestObjectForOwnedHostObject(colorSpace);
        }
        case LC32CoreGraphicsOpColorSpaceCreateWithName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFStringRef name = SlotHostObject<CFStringRef>(call, 0);
            CGColorSpaceRef colorSpace = name ? CGColorSpaceCreateWithName(name) : nullptr;
            return colorSpace ? LC32GuestObjectForOwnedHostObject(colorSpace) : 0;
        }
        case LC32CoreGraphicsOpColorSpaceRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            return 0;
        }
        case LC32CoreGraphicsOpContextClearRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextClearRect(context, SlotRect(call, 1));
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 0;
        }
        case LC32CoreGraphicsOpContextDrawImage:
        case LC32CoreGraphicsOpContextDrawTiledImage: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGImageRef image = SlotHostObject<CGImageRef>(call, 5);
            if(!context || !image) return 0;
            if(opcode == LC32CoreGraphicsOpContextDrawTiledImage)
                CGContextDrawTiledImage(context, SlotRect(call, 1), image);
            else
                CGContextDrawImage(context, SlotRect(call, 1), image);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 0;
        }
        case LC32CoreGraphicsOpContextRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            /* The guest backing may already have been freed before release. */
            return 0;
        }
        case LC32CoreGraphicsOpContextTranslateCTM: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(context) CGContextTranslateCTM(context,
                SlotCGFloat(call, 1), SlotCGFloat(call, 2));
            return 0;
        }
        case LC32CoreGraphicsOpImageGetHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetHeight(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetWidth: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetWidth(image)) : 0;
        }
        case LC32CoreGraphicsOpImageRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            return 0;
        }
        case LC32CoreGraphicsOpColorGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            CGColorSpaceRef space = color
                ? CGColorGetColorSpace(color) : nullptr;
            return space ? [(id)space guest_self] : 0;
        }
        case LC32CoreGraphicsOpColorGetNumberOfComponents: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            if(!color) return 0;
            const size_t count = CGColorGetNumberOfComponents(color);
            return count <= kMaximumColorComponents
                ? static_cast<u32>(count) : 0;
        }
        case LC32CoreGraphicsOpColorCopyComponents: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            const size_t capacity = SlotU32(call, 2);
            if(!color || !guestComponents ||
               capacity > kMaximumColorComponents) return 0;

            const size_t count = CGColorGetNumberOfComponents(color);
            const CGFloat *components = CGColorGetComponents(color);
            if(!components || count == 0 || count > capacity ||
               count > kMaximumColorComponents ||
               static_cast<uint64_t>(guestComponents) +
                   count * sizeof(float) >
                       static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }
            std::vector<float> guestValues(count);
            for(size_t index = 0; index < count; ++index)
                guestValues[index] = static_cast<float>(components[index]);
            return Dynarmic_mem_1write(guestComponents,
                guestValues.size() * sizeof(guestValues[0]),
                reinterpret_cast<char *>(guestValues.data())) == 0;
        }
        case LC32CoreGraphicsOpColorSpaceGetModel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            return static_cast<u32>(space
                ? CGColorSpaceGetModel(space)
                : kCGColorSpaceModelUnknown);
        }
        case LC32CoreGraphicsOpContextSetAlpha: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetAlpha(context, SlotCGFloat(call, 1));
            return 1;
        }
        case LC32CoreGraphicsOpColorSpaceGetNumberOfComponents: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            return space ? static_cast<u32>(CGColorSpaceGetNumberOfComponents(space)) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithFilename: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            const u32 guestFilename = SlotU32(call, 0);
            const size_t length = SlotU32(call, 1);
            if(!guestFilename ||
               length > LC32CoreGraphicsMaximumFilenameBytes ||
               static_cast<uint64_t>(guestFilename) + length + 1 >
                   static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }

            std::vector<char> filename(length + 1);
            if(Dynarmic_mem_1read(guestFilename, filename.size(),
                    filename.data()) != 0 || filename[length] != '\0' ||
               memchr(filename.data(), '\0', length) != nullptr) {
                return 0;
            }

            CGDataProviderRef provider =
                CGDataProviderCreateWithFilename(filename.data());
            if(!provider) return 0;
            return LC32GuestObjectForOwnedHostObject(provider);
        }
        case LC32CoreGraphicsOpDataProviderCreateWithURL: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
            if(!url || CFGetTypeID(url) != CFURLGetTypeID()) return 0;
            CGDataProviderRef provider = CGDataProviderCreateWithURL(url);
            return provider
                ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithCFData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFDataRef data = SlotHostObject<CFDataRef>(call, 0);
            if(!data || CFGetTypeID(data) != CFDataGetTypeID()) return 0;
            CGDataProviderRef provider =
                CGDataProviderCreateWithCFData(data);
            return provider
                ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithData: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            const u32 guestData = SlotU32(call, 1);
            const size_t size = SlotU32(call, 2);
            if(size > kMaximumBitmapBytes || (size && !guestData) ||
               static_cast<uint64_t>(guestData) + size >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            auto backing = std::make_shared<DataProviderBacking>();
            backing->bytes.resize(size ? size : 1);
            if(size && Dynarmic_mem_1read(guestData, size,
                    reinterpret_cast<char *>(backing->bytes.data())) != 0)
                return 0;
            backing->guestInfo = SlotU32(call, 0);
            backing->guestData = guestData;
            backing->guestSize = static_cast<u32>(size);
            backing->guestRelease = SlotU32(call, 3);
            auto *owner = new std::shared_ptr<DataProviderBacking>(backing);
            CGDataProviderRef provider = CGDataProviderCreateWithData(owner,
                backing->bytes.data(), size, ReleaseDataProviderBacking);
            /* CoreGraphics may invoke its release callback synchronously
             * when creation fails. The creator keeps its own reference so
             * either failure path can dispose the backing exactly once. */
            if(!provider) {
                if(!backing->releaseCalled.load(std::memory_order_acquire))
                    delete owner;
                return 0;
            }
            {
                std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
                backing->provider = provider;
                dataProviderBackings[provider] = backing;
            }
            return LC32GuestObjectForOwnedHostObject(provider);
        }
        case LC32CoreGraphicsOpDataProviderRelease:
        case LC32CoreGraphicsOpDataProviderRetain: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            if(opcode == LC32CoreGraphicsOpDataProviderRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGDataProviderRetain(provider));
            CGDataProviderRelease(provider);
            return 0;
        }
        case LC32CoreGraphicsOpDataProviderCopyData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            if(const auto backing = FindDataProviderBacking(provider)) {
                if(backing->guestData && backing->guestSize) {
                    std::vector<uint8_t> live(backing->guestSize);
                    if(Dynarmic_mem_1read(backing->guestData,
                            backing->guestSize,
                            reinterpret_cast<char *>(live.data())) == 0) {
                        CFDataRef data = CFDataCreate(kCFAllocatorDefault,
                            live.data(), static_cast<CFIndex>(live.size()));
                        return data
                            ? LC32GuestObjectForOwnedHostObject(data) : 0;
                    }
                }
            }
            CFDataRef data = CGDataProviderCopyData(provider);
            return data ? LC32GuestObjectForOwnedHostObject(data) : 0;
        }
        case LC32CoreGraphicsOpFontCreateWithDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            CGDataProviderRef liveProvider =
                SnapshotGuestDataProvider(provider);
            CGFontRef font = CGFontCreateWithDataProvider(
                liveProvider ? liveProvider : provider);
            if(liveProvider) CGDataProviderRelease(liveProvider);
            return font ? LC32GuestObjectForOwnedHostObject(font) : 0;
        }
        case LC32CoreGraphicsOpFontCopyTableForTag: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID()) return 0;
            CFDataRef table = CGFontCopyTableForTag(font, SlotU32(call, 1));
            if(!table) return 0;
            /* CoreGraphics can return a no-copy view into the font's mapped
             * provider. Keep the guest's Copy result valid even after the
             * guest releases its font before accessing the table bytes. */
            CFDataRef data = CFDataCreate(kCFAllocatorDefault,
                CFDataGetBytePtr(table), CFDataGetLength(table));
            CFRelease(table);
            return data ? LC32GuestObjectForOwnedHostObject(data) : 0;
        }
        case LC32CoreGraphicsOpFontCreateWithFontName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFStringRef name = SlotHostObject<CFStringRef>(call, 0);
            CGFontRef font = name ? CGFontCreateWithFontName(name) : nullptr;
            return font ? LC32GuestObjectForOwnedHostObject(font) : 0;
        }
        case LC32CoreGraphicsOpFontGetItalicAngle: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            return font ? ReturnCGFloat(CGFontGetItalicAngle(font)) : 0;
        }
        case LC32CoreGraphicsOpFontGetUnitsPerEm:
        case LC32CoreGraphicsOpFontGetAscent:
        case LC32CoreGraphicsOpFontGetDescent:
        case LC32CoreGraphicsOpFontGetCapHeight:
        case LC32CoreGraphicsOpFontGetLeading:
        case LC32CoreGraphicsOpFontGetNumberOfGlyphs:
        case LC32CoreGraphicsOpFontGetXHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID()) return 0;
            int value;
            switch(opcode) {
                case LC32CoreGraphicsOpFontGetUnitsPerEm:
                    value = CGFontGetUnitsPerEm(font); break;
                case LC32CoreGraphicsOpFontGetAscent:
                    value = CGFontGetAscent(font); break;
                case LC32CoreGraphicsOpFontGetDescent:
                    value = CGFontGetDescent(font); break;
                case LC32CoreGraphicsOpFontGetCapHeight:
                    value = CGFontGetCapHeight(font); break;
                case LC32CoreGraphicsOpFontGetLeading:
                    value = CGFontGetLeading(font); break;
                case LC32CoreGraphicsOpFontGetNumberOfGlyphs:
                    return static_cast<u32>(CGFontGetNumberOfGlyphs(font));
                default:
                    value = CGFontGetXHeight(font); break;
            }
            return static_cast<u32>(value);
        }
        case LC32CoreGraphicsOpFontGetGlyphAdvances:
        case LC32CoreGraphicsOpFontGetGlyphBBoxes: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, 1);
            const size_t count = SlotU32(call, 2);
            const u32 guestAdvances = SlotU32(call, 3);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID() ||
               count > kMaximumFontGlyphs) return 0;
            if(!count) return 1;
            static_assert(sizeof(CGGlyph) == 2 && sizeof(int) == 4,
                "CGFont glyphs and advances must match the ARM32 ABI");
            const size_t glyphBytes = count * sizeof(CGGlyph);
            const bool wantsBounds = opcode == LC32CoreGraphicsOpFontGetGlyphBBoxes;
            const size_t advanceBytes = count * (wantsBounds ? 4 * sizeof(float) : sizeof(int));
            if(!guestGlyphs || !guestAdvances ||
               static_cast<uint64_t>(guestGlyphs) + glyphBytes >
                   static_cast<uint64_t>(UINT32_MAX) + 1 ||
               static_cast<uint64_t>(guestAdvances) + advanceBytes >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;

            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, glyphBytes,
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
            if(wantsBounds) {
                std::vector<CGRect> bounds(count);
                if(!CGFontGetGlyphBBoxes(font, glyphs.data(), count, bounds.data())) return 0;
                std::vector<float> narrowed(count * 4);
                for(size_t i = 0; i < count; ++i) {
                    narrowed[i * 4] = bounds[i].origin.x;
                    narrowed[i * 4 + 1] = bounds[i].origin.y;
                    narrowed[i * 4 + 2] = bounds[i].size.width;
                    narrowed[i * 4 + 3] = bounds[i].size.height;
                }
                return Dynarmic_mem_1write(guestAdvances, advanceBytes,
                    reinterpret_cast<char *>(narrowed.data())) == 0;
            }
            std::vector<int> advances(count);
            if(!CGFontGetGlyphAdvances(font, glyphs.data(), count, advances.data())) return 0;
            return Dynarmic_mem_1write(guestAdvances, advanceBytes,
                reinterpret_cast<char *>(advances.data())) == 0;
        }
        case LC32CoreGraphicsOpImageCreate: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            const size_t width = SlotU32(call, 0);
            const size_t height = SlotU32(call, 1);
            const size_t bitsPerComponent = SlotU32(call, 2);
            const size_t bitsPerPixel = SlotU32(call, 3);
            const size_t bytesPerRow = SlotU32(call, 4);
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 5);
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 7);
            const u32 guestDecode = SlotU32(call, 8);
            const u32 shouldInterpolate = SlotU32(call, 9);
            const u32 intentValue = SlotU32(call, 10);

            if(!width || !height || !bitsPerComponent || !bitsPerPixel ||
               !bytesPerRow || !provider || shouldInterpolate > 1 ||
               intentValue > kCGRenderingIntentSaturation ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID() ||
               (space && CFGetTypeID(space) != CGColorSpaceGetTypeID())) {
                return 0;
            }

            /* Keep pathological guest metadata from making CoreGraphics
             * reserve an unbounded image. The row must contain every pixel,
             * and the represented backing remains within the same limit as
             * the bitmap-context bridge. */
            if(width > (SIZE_MAX - 7) / bitsPerPixel) return 0;
            const size_t minimumBytesPerRow =
                (width * bitsPerPixel + 7) / 8;
            if(bytesPerRow < minimumBytesPerRow ||
               bytesPerRow > kMaximumBitmapBytes / height) {
                return 0;
            }

            std::vector<CGFloat> decodeValues;
            const CGFloat *decode = nullptr;
            if(guestDecode) {
                if(!space) return 0;
                const size_t componentCount =
                    CGColorSpaceGetNumberOfComponents(space);
                if(!componentCount ||
                   componentCount > kMaximumColorComponents ||
                   componentCount > SIZE_MAX / 2 ||
                   !ReadGuestCGFloatArray(guestDecode,
                       componentCount * 2, false,
                       decodeValues, decode)) {
                    return 0;
                }
            }

            CGDataProviderRef liveProvider =
                SnapshotGuestDataProvider(provider);
            CGImageRef image = CGImageCreate(width, height,
                bitsPerComponent, bitsPerPixel, bytesPerRow, space,
                static_cast<CGBitmapInfo>(SlotU32(call, 6)),
                liveProvider ? liveProvider : provider,
                decode, shouldInterpolate != 0,
                static_cast<CGColorRenderingIntent>(intentValue));
            if(liveProvider) CGDataProviderRelease(liveProvider);
            return image ? LC32GuestObjectForOwnedHostObject(image) : 0;
        }
        case LC32CoreGraphicsOpImageCreateWithJPEGDataProvider:
        case LC32CoreGraphicsOpImageCreateWithPNGDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            /* A CGFloat decode array has no length in this API.  Never pass
             * the guest address to CoreGraphics; reject it until the required
             * component count can be established safely. */
            if(!provider || SlotU32(call, 1) != 0) return 0;

            const bool shouldInterpolate = SlotU32(call, 2) != 0;
            const auto intent = static_cast<CGColorRenderingIntent>(
                SlotU32(call, 3));
            CGDataProviderRef liveProvider =
                SnapshotGuestDataProvider(provider);
            CGDataProviderRef sourceProvider =
                liveProvider ? liveProvider : provider;
            CGImageRef image =
                static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                        LC32CoreGraphicsOpImageCreateWithJPEGDataProvider
                    ? CGImageCreateWithJPEGDataProvider(sourceProvider,
                        nullptr, shouldInterpolate, intent)
                    : CGImageCreateWithPNGDataProvider(sourceProvider,
                        nullptr, shouldInterpolate, intent);
            if(liveProvider) CGDataProviderRelease(liveProvider);
            if(!image) return 0;
            return LC32GuestObjectForOwnedHostObject(image);
        }
        case LC32CoreGraphicsOpLayerCreateWithContext: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef auxiliaryInfo = SlotHostObject<CFDictionaryRef>(call, 3);
            if(!context || (auxiliaryInfo &&
                CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID())) return 0;
            CGLayerRef layer = CGLayerCreateWithContext(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)), auxiliaryInfo);
            return layer ? LC32GuestObjectForOwnedHostObject(layer) : 0;
        }
        case LC32CoreGraphicsOpLayerGetContext: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 0);
            CGContextRef context = layer ? CGLayerGetContext(layer) : nullptr;
            return context ? [(id)context guest_self] : 0;
        }
        case LC32CoreGraphicsOpContextDrawLayerAtPoint: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 3);
            if(!context || !layer) return 0;
            CGContextDrawLayerAtPoint(context,
                CGPointMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)), layer);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawLayerInRect: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 5);
            if(!context || !layer) return 0;
            CGContextDrawLayerInRect(context, SlotRect(call, 1), layer);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpPathCreateMutable: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGMutablePathRef path = CGPathCreateMutable();
            if(!path) return 0;
            /* CGPathCreateMutable returns +1. Keep that ownership paired with
             * the +1 guest proxy returned by -guest_self. */
            return LC32GuestObjectForOwnedHostObject(path);
        }
        case LC32CoreGraphicsOpPathAddLineToPoint:
        case LC32CoreGraphicsOpPathMoveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 10)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpPathAddLineToPoint) {
                CGPathAddLineToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            } else {
                CGPathMoveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            }
            return 1;
        }
        case LC32CoreGraphicsOpPathContainsPoint: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            const CGPoint point = CGPointMake(
                SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            return CGPathContainsPoint(path, transform, point,
                SlotU32(call, 10) != 0);
        }
        case LC32CoreGraphicsOpPathCloseSubpath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGPathCloseSubpath(path);
            return 1;
        }
        case LC32CoreGraphicsOpPathRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            /* Guest CFRelease performs the paired proxy/native decrement.
             * This opcode deliberately validates without releasing again. */
            return SlotHostObject<CGPathRef>(call, 0) != nullptr;
        }
        case LC32CoreGraphicsOpColorCreate: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!space || !guestComponents) return 0;

            const size_t colorComponents =
                CGColorSpaceGetNumberOfComponents(space);
            if(colorComponents >= kMaximumColorComponents) return 0;
            const size_t count = colorComponents + 1;
            const size_t byteCount = count * sizeof(float);
            if(static_cast<uint64_t>(guestComponents) + byteCount >
                    static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }

            std::vector<float> guestValues(count);
            if(Dynarmic_mem_1read(guestComponents, byteCount,
                    reinterpret_cast<char *>(guestValues.data())) != 0) {
                return 0;
            }
            std::vector<CGFloat> hostValues(count);
            for(size_t index = 0; index < count; ++index)
                hostValues[index] = guestValues[index];
            CGColorRef color = CGColorCreate(space, hostValues.data());
            return color ? LC32GuestObjectForOwnedHostObject(color) : 0;
        }
        case LC32CoreGraphicsOpColorEqualToColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorRef color1 = SlotHostObject<CGColorRef>(call, 0);
            CGColorRef color2 = SlotHostObject<CGColorRef>(call, 1);
            return CGColorEqualToColor(color1, color2);
        }
        case LC32CoreGraphicsOpColorGetAlpha: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            return color ? ReturnCGFloat(CGColorGetAlpha(color)) : 0;
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceGray: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceGray();
            return colorSpace
                ? LC32GuestObjectForOwnedHostObject(colorSpace) : 0;
        }
        case LC32CoreGraphicsOpGradientCreateWithColorComponents: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            const size_t stopCount = SlotU32(call, 3);
            if(!stopCount || stopCount > kMaximumGradientStops) return 0;

            /* CoreGraphics uses Generic RGB when the space is NULL. Every
             * stop contains the color-space components followed by alpha. */
            size_t colorComponentCount = space
                ? CGColorSpaceGetNumberOfComponents(space) : 3;
            if(!colorComponentCount ||
               colorComponentCount > kMaximumGradientComponentsPerStop ||
               colorComponentCount + 1 > SIZE_MAX / stopCount) {
                return 0;
            }
            if(space) {
                const CGColorSpaceModel model = CGColorSpaceGetModel(space);
                if(model == kCGColorSpaceModelIndexed ||
                   model == kCGColorSpaceModelPattern) {
                    return 0;
                }
            }

            const size_t componentCount =
                (colorComponentCount + 1) * stopCount;
            std::vector<CGFloat> components;
            const CGFloat *componentPointer;
            if(!ReadGuestCGFloatArray(SlotU32(call, 1), componentCount,
                    false, components, componentPointer)) {
                return 0;
            }
            std::vector<CGFloat> locations;
            const CGFloat *locationPointer;
            if(!ReadGuestGradientLocations(SlotU32(call, 2), stopCount,
                    locations, locationPointer)) {
                return 0;
            }

            CGGradientRef gradient = CGGradientCreateWithColorComponents(
                space, componentPointer, locationPointer, stopCount);
            return gradient
                ? LC32GuestObjectForOwnedHostObject(gradient) : 0;
        }
        case LC32CoreGraphicsOpGradientCreateWithColors: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            CFArrayRef colors = SlotHostObject<CFArrayRef>(call, 1);
            if(!colors || CFGetTypeID(colors) != CFArrayGetTypeID()) return 0;
            const CFIndex signedCount = CFArrayGetCount(colors);
            if(signedCount <= 0 ||
               static_cast<uint64_t>(signedCount) > kMaximumGradientStops) {
                return 0;
            }
            const size_t stopCount = static_cast<size_t>(signedCount);
            for(CFIndex index = 0; index < signedCount; ++index) {
                CFTypeRef color = static_cast<CFTypeRef>(
                    CFArrayGetValueAtIndex(colors, index));
                if(!color || CFGetTypeID(color) != CGColorGetTypeID())
                    return 0;
            }

            std::vector<CGFloat> locations;
            const CGFloat *locationPointer;
            if(!ReadGuestGradientLocations(SlotU32(call, 2), stopCount,
                    locations, locationPointer)) {
                return 0;
            }
            CGGradientRef gradient = CGGradientCreateWithColors(
                space, colors, locationPointer);
            return gradient
                ? LC32GuestObjectForOwnedHostObject(gradient) : 0;
        }
        case LC32CoreGraphicsOpBitmapContextCreateImage: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGImageRef image = CGBitmapContextCreateImage(context);
            return image ? LC32GuestObjectForOwnedHostObject(image) : 0;
        }
        case LC32CoreGraphicsOpBitmapContextGetWidth:
        case LC32CoreGraphicsOpBitmapContextGetHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            if(backing && backing->offscreen)
                return static_cast<u32>(opcode ==
                    LC32CoreGraphicsOpBitmapContextGetWidth
                    ? backing->width : backing->height);
            return static_cast<u32>(opcode == LC32CoreGraphicsOpBitmapContextGetWidth
                ? CGBitmapContextGetWidth(context) : CGBitmapContextGetHeight(context));
        }
        case LC32CoreGraphicsOpBitmapContextGetBytesPerRow: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            BitmapBacking *backing = context
                ? FindBitmapBacking(context) : nullptr;
            return backing ? static_cast<u32>(backing->guestBytesPerRow)
                : context ? static_cast<u32>(CGBitmapContextGetBytesPerRow(context))
                : 0;
        }
        case LC32CoreGraphicsOpBitmapContextGetData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            BitmapBacking *backing = context
                ? FindBitmapBacking(context) : nullptr;
            if(!context) return 0;
            if(!backing) return MirrorHostBitmap(context);
            if(!backing->guestData && backing->bytes) {
                /* CGBitmapContextCreate(NULL, ...): the host owns the pixels
                 * until the guest first asks for them. */
                const u32 guestData =
                    AllocateGuestBitmapBytes(backing->guestByteCount);
                if(!guestData) return 0;
                backing->guestData = guestData;
                backing->ownsGuestData = true;
            }
            SyncBitmapBacking(context, backing);
            return backing->guestData;
        }
        case LC32CoreGraphicsOpContextSetFont: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFontRef font = SlotHostObject<CGFontRef>(call, 1);
            if(context && font && CFGetTypeID(font) == CGFontGetTypeID())
                CGContextSetFont(context, font);
            return 0;
        }
        case LC32CoreGraphicsOpContextSetCharacterSpacing:
        case LC32CoreGraphicsOpContextSetFontSize: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            if(opcode == LC32CoreGraphicsOpContextSetFontSize)
                CGContextSetFontSize(context, SlotCGFloat(call, 1));
            else CGContextSetCharacterSpacing(context, SlotCGFloat(call, 1));
            return 0;
        }
        case LC32CoreGraphicsOpContextSetTextDrawingMode: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 mode = SlotU32(call, 1);
            if(context && mode <= kCGTextClip)
                CGContextSetTextDrawingMode(context,
                    static_cast<CGTextDrawingMode>(mode));
            return 0;
        }
        case LC32CoreGraphicsOpContextShowGlyphsAtPoint:
        case LC32CoreGraphicsOpContextShowGlyphs: {
            const bool atPoint = opcode ==
                LC32CoreGraphicsOpContextShowGlyphsAtPoint;
            if(!RequireCoreGraphicsSlots(call, atPoint ? 5 : 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, atPoint ? 3 : 1);
            const size_t count = SlotU32(call, atPoint ? 4 : 2);
            if(!context || !guestGlyphs || !count ||
               count > kMaximumFontGlyphs ||
               static_cast<uint64_t>(guestGlyphs) + count * sizeof(CGGlyph) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, count * sizeof(CGGlyph),
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if(atPoint) {
                CGContextShowGlyphsAtPoint(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), glyphs.data(), count);
            } else {
                CGContextShowGlyphs(context, glyphs.data(), count);
            }
#pragma clang diagnostic pop
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextShowGlyphsAtPositions: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, 1);
            const size_t count = SlotU32(call, 3);
            std::vector<CGPoint> positions;
            if(!context || !guestGlyphs || count > kMaximumFontGlyphs ||
               static_cast<uint64_t>(guestGlyphs) + count * sizeof(CGGlyph) >
                   static_cast<uint64_t>(UINT32_MAX) + 1 ||
               !ReadGuestPoints(SlotU32(call, 2), count, positions)) return 0;
            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, count * sizeof(CGGlyph),
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
            CGContextShowGlyphsAtPositions(context, glyphs.data(), positions.data(), count);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextBeginTransparencyLayer: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef auxiliaryInfo =
                SlotHostObject<CFDictionaryRef>(call, 1);
            if(!context || (auxiliaryInfo &&
                CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID()))
                return 0;
            CGContextBeginTransparencyLayer(context, auxiliaryInfo);
            return 1;
        }
        case LC32CoreGraphicsOpContextEndTransparencyLayer: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextEndTransparencyLayer(context);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextSaveGState:
        case LC32CoreGraphicsOpContextRestoreGState:
        case LC32CoreGraphicsOpContextBeginPath:
        case LC32CoreGraphicsOpContextClosePath:
        case LC32CoreGraphicsOpContextClip:
        case LC32CoreGraphicsOpContextFlush:
        case LC32CoreGraphicsOpContextFillPath:
        case LC32CoreGraphicsOpContextStrokePath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextSaveGState:
                    CGContextSaveGState(context);
                    break;
                case LC32CoreGraphicsOpContextRestoreGState:
                    CGContextRestoreGState(context);
                    break;
                case LC32CoreGraphicsOpContextBeginPath:
                    CGContextBeginPath(context);
                    break;
                case LC32CoreGraphicsOpContextClosePath:
                    CGContextClosePath(context);
                    break;
                case LC32CoreGraphicsOpContextClip:
                    CGContextClip(context);
                    break;
                case LC32CoreGraphicsOpContextFlush:
                    CGContextFlush(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextFillPath:
                    CGContextFillPath(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokePath:
                    CGContextStrokePath(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextDrawPath(context,
                static_cast<CGPathDrawingMode>(SlotU32(call, 1)));
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextMoveToPoint:
        case LC32CoreGraphicsOpContextAddLineToPoint:
        case LC32CoreGraphicsOpContextScaleCTM:
        case LC32CoreGraphicsOpContextSetGrayFillColor:
        case LC32CoreGraphicsOpContextSetGrayStrokeColor:
        case LC32CoreGraphicsOpContextSetTextPosition: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGFloat first = SlotCGFloat(call, 1);
            const CGFloat second = SlotCGFloat(call, 2);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextMoveToPoint:
                    CGContextMoveToPoint(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextAddLineToPoint:
                    CGContextAddLineToPoint(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextScaleCTM:
                    CGContextScaleCTM(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetGrayFillColor:
                    CGContextSetGrayFillColor(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetGrayStrokeColor:
                    CGContextSetGrayStrokeColor(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetTextPosition:
                    CGContextSetTextPosition(context, first, second);
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextGetTextPosition: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestAddress = SlotU32(call, 1);
            if(!context || !guestAddress ||
               static_cast<uint64_t>(guestAddress) + 2 * sizeof(float) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            const CGPoint position = CGContextGetTextPosition(context);
            float guestPosition[] = {
                static_cast<float>(position.x),
                static_cast<float>(position.y),
            };
            return Dynarmic_mem_1write(guestAddress, sizeof(guestPosition),
                reinterpret_cast<char *>(guestPosition)) == 0;
        }
        case LC32CoreGraphicsOpContextAddCurveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddCurveToPoint(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6));
            return 1;
        }
        case LC32CoreGraphicsOpContextAddLines: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGPoint> points;
            if(!context || !ReadGuestPoints(SlotU32(call, 1),
                    SlotU32(call, 2), points)) {
                return 0;
            }
            CGContextAddLines(context, points.data(), points.size());
            return 1;
        }
        case LC32CoreGraphicsOpContextRotateCTM: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(context) CGContextRotateCTM(context, SlotCGFloat(call, 1));
            return context ? 1 : 0;
        }
        case LC32CoreGraphicsOpContextAddArc: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddArc(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                SlotCGFloat(call, 4), SlotCGFloat(call, 5),
                SlotU32(call, 6) != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextAddArcToPoint: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddArcToPoint(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            return 1;
        }
        case LC32CoreGraphicsOpContextAddRect:
        case LC32CoreGraphicsOpContextFillRect:
        case LC32CoreGraphicsOpContextStrokeRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGRect rect = SlotRect(call, 1);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextAddRect:
                    CGContextAddRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextFillRect:
                    CGContextFillRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokeRect:
                    CGContextStrokeRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextAddPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGPathRef path = SlotHostObject<CGPathRef>(call, 1);
            if(!context || !path) return 0;
            CGContextAddPath(context, path);
            return 1;
        }
        case LC32CoreGraphicsOpContextClipToMask: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGImageRef mask = SlotHostObject<CGImageRef>(call, 5);
            if(!context || !mask) return 0;
            CGContextClipToMask(context, SlotRect(call, 1), mask);
            return 1;
        }
        case LC32CoreGraphicsOpContextConcatCTM: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextConcatCTM(context, CGAffineTransformMake(
                SlotCGFloat(call, 1), SlotCGFloat(call, 2),
                SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6)));
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawLinearGradient: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGGradientRef gradient =
                SlotHostObject<CGGradientRef>(call, 1);
            const u32 options = SlotU32(call, 6);
            const u32 validOptions = kCGGradientDrawsBeforeStartLocation |
                kCGGradientDrawsAfterEndLocation;
            if(!context || !gradient || (options & ~validOptions)) return 0;
            CGContextDrawLinearGradient(context, gradient,
                CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3)),
                CGPointMake(SlotCGFloat(call, 4), SlotCGFloat(call, 5)),
                static_cast<CGGradientDrawingOptions>(options));
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawRadialGradient: {
            if(!RequireCoreGraphicsSlots(call, 9)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGGradientRef gradient =
                SlotHostObject<CGGradientRef>(call, 1);
            if(!context || !gradient) return 0;
            const u32 options = SlotU32(call, 8);
            const u32 validOptions = kCGGradientDrawsBeforeStartLocation |
                kCGGradientDrawsAfterEndLocation;
            if(options & ~validOptions) return 0;
            CGContextDrawRadialGradient(context, gradient,
                CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3)),
                SlotCGFloat(call, 4),
                CGPointMake(SlotCGFloat(call, 5), SlotCGFloat(call, 6)),
                SlotCGFloat(call, 7),
                static_cast<CGGradientDrawingOptions>(options));
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextAddEllipseInRect:
        case LC32CoreGraphicsOpContextClipToRect:
        case LC32CoreGraphicsOpContextFillEllipseInRect:
        case LC32CoreGraphicsOpContextStrokeEllipseInRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGRect rect = SlotRect(call, 1);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextAddEllipseInRect:
                    CGContextAddEllipseInRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextClipToRect:
                    CGContextClipToRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextFillEllipseInRect:
                    CGContextFillEllipseInRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokeEllipseInRect:
                    CGContextStrokeEllipseInRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColorWithColor:
        case LC32CoreGraphicsOpContextSetStrokeColorWithColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRef color = SlotHostObject<CGColorRef>(call, 1);
            if(!context || !color) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpContextSetFillColorWithColor) {
                CGContextSetFillColorWithColor(context, color);
            } else {
                CGContextSetStrokeColorWithColor(context, color);
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetRGBFillColor:
        case LC32CoreGraphicsOpContextSetRGBStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpContextSetRGBFillColor) {
                CGContextSetRGBFillColor(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                    SlotCGFloat(call, 4));
            } else {
                CGContextSetRGBStrokeColor(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                    SlotCGFloat(call, 4));
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShadowWithColor: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRef color = SlotHostObject<CGColorRef>(call, 4);
            if(!context) return 0;
            CGContextSetShadowWithColor(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                SlotCGFloat(call, 3), color);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShadow: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetShadow(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                SlotCGFloat(call, 3));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!context || !guestComponents) return 0;

            const auto getFillColorSpace =
                GetContextFillColorSpaceFunction();
            if(!getFillColorSpace) {
                ReportMissingContextFillColorSpaceFunction();
                return 0;
            }

            CGColorSpaceRef space = getFillColorSpace(context);
            if(!space ||
               CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                return 0;
            }
            const size_t colorComponentCount =
                CGColorSpaceGetNumberOfComponents(space);
            if(!colorComponentCount ||
               colorComponentCount >= kMaximumColorComponents) {
                return 0;
            }

            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadGuestCGFloatArray(guestComponents,
                    colorComponentCount + 1, false,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetFillColor(context, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetBlendMode: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 mode = SlotU32(call, 1);
            if(!context || mode > kCGBlendModePlusLighter) return 0;
            CGContextSetBlendMode(context, static_cast<CGBlendMode>(mode));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetInterpolationQuality: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 quality = SlotU32(call, 1);
            if(!context || quality > kCGInterpolationMedium) return 0;
            CGContextSetInterpolationQuality(context,
                static_cast<CGInterpolationQuality>(quality));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineCap: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 cap = SlotU32(call, 1);
            if(!context || cap > kCGLineCapSquare) return 0;
            CGContextSetLineCap(context, static_cast<CGLineCap>(cap));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineJoin: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 join = SlotU32(call, 1);
            if(!context || join > kCGLineJoinBevel) return 0;
            CGContextSetLineJoin(context, static_cast<CGLineJoin>(join));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineWidth: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetLineWidth(context, SlotCGFloat(call, 1));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineDash: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGFloat phase = SlotCGFloat(call, 1);
            const u32 lengthsAddress = SlotU32(call, 2);
            const u32 count = SlotU32(call, 3);
            if(!count || !lengthsAddress) {
                CGContextSetLineDash(context, phase, nullptr, 0);
                return 1;
            }
            if(count > 4096) return 0;
            std::vector<float> guestLengths(count);
            if(Dynarmic_mem_1read(lengthsAddress,
                    static_cast<size_t>(count) * sizeof(float),
                    reinterpret_cast<char *>(guestLengths.data())) != 0) {
                return 0;
            }
            std::vector<CGFloat> hostLengths(count);
            for(u32 i = 0; i < count; i++) hostLengths[i] = guestLengths[i];
            CGContextSetLineDash(context, phase, hostLengths.data(), count);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetAllowsAntialiasing: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 allowsAntialiasing = SlotU32(call, 1);
            if(!context || allowsAntialiasing > 1) return 0;
            CGContextSetAllowsAntialiasing(context, allowsAntialiasing != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetAllowsFontSubpixelPositioning:
        case LC32CoreGraphicsOpContextSetAllowsFontSmoothing:
        case LC32CoreGraphicsOpContextSetAllowsFontSubpixelQuantization:
        case LC32CoreGraphicsOpContextSetShouldSmoothFonts:
        case LC32CoreGraphicsOpContextSetShouldSubpixelPositionFonts:
        case LC32CoreGraphicsOpContextSetShouldSubpixelQuantizeFonts: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 enabled = SlotU32(call, 1);
            if(!context || enabled > 1) return 0;
            switch(opcode) {
                case LC32CoreGraphicsOpContextSetAllowsFontSubpixelPositioning:
                    CGContextSetAllowsFontSubpixelPositioning(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetAllowsFontSmoothing:
                    CGContextSetAllowsFontSmoothing(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetAllowsFontSubpixelQuantization:
                    CGContextSetAllowsFontSubpixelQuantization(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetShouldSmoothFonts:
                    CGContextSetShouldSmoothFonts(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetShouldSubpixelPositionFonts:
                    CGContextSetShouldSubpixelPositionFonts(context, enabled != 0); break;
                default: CGContextSetShouldSubpixelQuantizeFonts(context, enabled != 0); break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShouldAntialias: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 shouldAntialias = SlotU32(call, 1);
            if(!context || shouldAntialias > 1) return 0;
            CGContextSetShouldAntialias(context, shouldAntialias != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetTextMatrix: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetTextMatrix(context, CGAffineTransformMake(
                SlotCGFloat(call, 1), SlotCGFloat(call, 2),
                SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6)));
            return 1;
        }
        case LC32CoreGraphicsOpImageCreateWithImageInRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            if(!image) return 0;
            CGImageRef result = CGImageCreateWithImageInRect(
                image, SlotRect(call, 1));
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageCreateWithMask: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGImageRef mask = SlotHostObject<CGImageRef>(call, 1);
            if(!image || !mask) return 0;
            CGImageRef result = CGImageCreateWithMask(image, mask);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageCreateCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            if(!image) return 0;
            CGImageRef result = CGImageCreateCopy(image);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageGetAlphaInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetAlphaInfo(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBitmapInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBitmapInfo(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBitsPerComponent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image
                ? static_cast<u32>(CGImageGetBitsPerComponent(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGColorSpaceRef space = image
                ? CGImageGetColorSpace(image) : nullptr;
            return space ? [(id)space guest_self] : 0;
        }
        case LC32CoreGraphicsOpImageGetDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGDataProviderRef provider = image
                ? CGImageGetDataProvider(image) : nullptr;
            if(provider) {
                std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
                const auto iterator = snapshotOriginalProviders.find(provider);
                if(iterator != snapshotOriginalProviders.end())
                    provider = iterator->second;
            }
            return provider ? [(id)provider guest_self] : 0;
        }
        case LC32CoreGraphicsOpPathAddArc: {
            if(!RequireCoreGraphicsSlots(call, 14)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            CGPathAddArc(path, transform,
                SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                SlotCGFloat(call, 12), SlotU32(call, 13) != 0);
            return 1;
        }
        case LC32CoreGraphicsOpPathCreateWithRect: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 0, 1, transformStorage,
                    transform)) return 0;
            const CGRect rect = CGRectMake(
                SlotCGFloat(call, 7), SlotCGFloat(call, 8),
                SlotCGFloat(call, 9), SlotCGFloat(call, 10));
            CGPathRef path = CGPathCreateWithRect(rect, transform);
            return path ? LC32GuestObjectForOwnedHostObject(path) : 0;
        }
        case LC32CoreGraphicsOpPathAddArcToPoint:
        case LC32CoreGraphicsOpPathAddCurveToPoint:
        case LC32CoreGraphicsOpPathAddRect:
        case LC32CoreGraphicsOpPathAddEllipseInRect:
        case LC32CoreGraphicsOpPathAddQuadCurveToPoint: {
            const auto operation =
                static_cast<LC32CoreGraphicsOpcode>(opcode);
            const u32 expectedSlots =
                operation == LC32CoreGraphicsOpPathAddArcToPoint ? 13 :
                operation == LC32CoreGraphicsOpPathAddCurveToPoint ? 14 : 12;
            if(!RequireCoreGraphicsSlots(call, expectedSlots)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            if(operation == LC32CoreGraphicsOpPathAddArcToPoint) {
                CGPathAddArcToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                    SlotCGFloat(call, 12));
            } else if(operation ==
                    LC32CoreGraphicsOpPathAddCurveToPoint) {
                CGPathAddCurveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                    SlotCGFloat(call, 12), SlotCGFloat(call, 13));
            } else if(operation == LC32CoreGraphicsOpPathAddQuadCurveToPoint) {
                CGPathAddQuadCurveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11));
            } else {
                if(operation == LC32CoreGraphicsOpPathAddEllipseInRect)
                    CGPathAddEllipseInRect(path, transform, SlotRect(call, 8));
                else
                    CGPathAddRect(path, transform, SlotRect(call, 8));
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetStrokeColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!context || !space) return 0;
            CGContextSetStrokeColorSpace(context, space);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!context || !guestComponents) return 0;

            const auto getStrokeColorSpace =
                GetContextStrokeColorSpaceFunction();
            if(!getStrokeColorSpace) {
                ReportMissingContextStrokeColorSpaceFunction();
                return 0;
            }

            CGColorSpaceRef space = getStrokeColorSpace(context);
            if(!space ||
               CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                return 0;
            }
            const size_t colorComponentCount =
                CGColorSpaceGetNumberOfComponents(space);
            if(!colorComponentCount ||
               colorComponentCount >= kMaximumColorComponents) {
                return 0;
            }

            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadGuestCGFloatArray(guestComponents,
                    colorComponentCount + 1, false,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetStrokeColor(context, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextStrokeLineSegments: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGPoint> points;
            if(!context || !ReadGuestPoints(SlotU32(call, 1),
                    SlotU32(call, 2), points)) {
                return 0;
            }
            CGContextStrokeLineSegments(
                context, points.data(), points.size());
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpImageGetBitsPerPixel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBitsPerPixel(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBytesPerRow: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBytesPerRow(image)) : 0;
        }
        case LC32CoreGraphicsOpPathCreateCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            if(!path) return 0;
            CGPathRef result = CGPathCreateCopy(path);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpColorGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGColorGetTypeID());
        }
        case LC32CoreGraphicsOpColorSpaceGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGColorSpaceGetTypeID());
        }
        case LC32CoreGraphicsOpContextGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGContextGetTypeID());
        }
        case LC32CoreGraphicsOpPathGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGPathGetTypeID());
        }
        case LC32CoreGraphicsOpImageGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGImageGetTypeID());
        }
        case LC32CoreGraphicsOpLayerGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGLayerGetTypeID());
        }
        case LC32CoreGraphicsOpFontGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGFontGetTypeID());
        }
        case LC32CoreGraphicsOpGradientGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGGradientGetTypeID());
        }
        case LC32CoreGraphicsOpDataProviderGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGDataProviderGetTypeID());
        }
        case LC32CoreGraphicsOpBitmapContextGetAlphaInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetAlphaInfo(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitmapInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitmapInfo(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitsPerComponent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitsPerComponent(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitsPerPixel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitsPerPixel(object));
        }
        case LC32CoreGraphicsOpContextGetInterpolationQuality: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGContextGetInterpolationQuality(object));
        }
        case LC32CoreGraphicsOpContextIsPathEmpty: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGContextIsPathEmpty(object));
        }
        case LC32CoreGraphicsOpPathIsEmpty: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGPathIsEmpty(object));
        }
        case LC32CoreGraphicsOpImageIsMask: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageIsMask(object));
        }
        case LC32CoreGraphicsOpImageGetShouldInterpolate: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageGetShouldInterpolate(object));
        }
        case LC32CoreGraphicsOpImageGetRenderingIntent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageGetRenderingIntent(object));
        }
        case LC32CoreGraphicsOpColorSpaceGetColorTableCount: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceGetColorTableCount(object));
        }
        case LC32CoreGraphicsOpColorSpaceSupportsOutput: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceSupportsOutput(object));
        }
        case LC32CoreGraphicsOpColorSpaceIsWideGamutRGB: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceIsWideGamutRGB(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGColorSpaceRef result = CGBitmapContextGetColorSpace(object);
            return result ? [(id)result guest_self] : 0;
        }
        case LC32CoreGraphicsOpColorSpaceGetBaseColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            CGColorSpaceRef result = CGColorSpaceGetBaseColorSpace(object);
            return result ? [(id)result guest_self] : 0;
        }
        case LC32CoreGraphicsOpFontCopyFullName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyFullName(object));
        }
        case LC32CoreGraphicsOpFontCopyPostScriptName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyPostScriptName(object));
        }
        case LC32CoreGraphicsOpFontCopyTableTags: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyTableTags(object));
        }
        case LC32CoreGraphicsOpFontCopyVariationAxes: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyVariationAxes(object));
        }
        case LC32CoreGraphicsOpFontCopyVariations: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyVariations(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyName(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyICCData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyICCData(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyICCProfile: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyICCData(object));
        }
        case LC32CoreGraphicsOpPathCreateMutableCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGPathCreateMutableCopy(object));
        }
        case LC32CoreGraphicsOpContextCopyPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGContextCopyPath(object));
        }
        case LC32CoreGraphicsOpColorSpaceCreateWithICCProfile: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFDataRef object = SlotHostObject<CFDataRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreateWithICCData(object));
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceCMYK: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreateDeviceCMYK());
        }
        case LC32CoreGraphicsOpColorSpaceCreatePattern: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef base = SlotHostObject<CGColorSpaceRef>(call, 0);
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreatePattern(base));
        }
        case LC32CoreGraphicsOpColorCreateCopyWithAlpha: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            CGFloat alpha = SlotCGFloat(call, 1);
            if(!color) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorCreateCopyWithAlpha(color, alpha));
        }
        case LC32CoreGraphicsOpImageCreateCopyWithColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!image || !space) return 0;
            return LC32GuestObjectForOwnedHostObject(CGImageCreateCopyWithColorSpace(image, space));
        }
        case LC32CoreGraphicsOpFontCreateCopyWithVariations: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CFDictionaryRef variations = SlotHostObject<CFDictionaryRef>(call, 1);
            if(!font) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCreateCopyWithVariations(font, variations));
        }
        case LC32CoreGraphicsOpPathEqualToPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef first = SlotHostObject<CGPathRef>(call, 0);
            CGPathRef second = SlotHostObject<CGPathRef>(call, 1);
            if(!first || !second) return 0;
            return static_cast<u32>(CGPathEqualToPath(first, second));
        }
        case LC32CoreGraphicsOpFontCopyGlyphNameForGlyph: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CGGlyph glyph = static_cast<CGGlyph>(SlotU32(call, 1));
            if(!font) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyGlyphNameForGlyph(font, glyph));
        }
        case LC32CoreGraphicsOpFontGetGlyphWithGlyphName: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CFStringRef name = SlotHostObject<CFStringRef>(call, 1);
            if(!font || !name) return 0;
            return static_cast<u32>(CGFontGetGlyphWithGlyphName(font, name));
        }
        case LC32CoreGraphicsOpContextEOClip: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextEOClip(context);
            return 1;
        }
        case LC32CoreGraphicsOpContextEOFillPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextEOFillPath(context);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextReplacePathWithStrokedPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextReplacePathWithStrokedPath(context);
            return 1;
        }
        case LC32CoreGraphicsOpContextSynchronize: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSynchronize(context);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFlatness: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat value = SlotCGFloat(call, 1);
            if(!context) return 0;
            CGContextSetFlatness(context, value);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetMiterLimit: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat value = SlotCGFloat(call, 1);
            if(!context) return 0;
            CGContextSetMiterLimit(context, value);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!context || !space) return 0;
            CGContextSetFillColorSpace(context, space);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetRenderingIntent: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRenderingIntent intent = static_cast<CGColorRenderingIntent>(SlotU32(call, 1));
            if(!context) return 0;
            CGContextSetRenderingIntent(context, intent);
            return 1;
        }
        case LC32CoreGraphicsOpContextAddQuadCurveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cpx = SlotCGFloat(call, 1);
            CGFloat cpy = SlotCGFloat(call, 2);
            CGFloat x = SlotCGFloat(call, 3);
            CGFloat y = SlotCGFloat(call, 4);
            if(!context) return 0;
            CGContextAddQuadCurveToPoint(context, cpx, cpy, x, y);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetCMYKFillColor: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cyan = SlotCGFloat(call, 1);
            CGFloat magenta = SlotCGFloat(call, 2);
            CGFloat yellow = SlotCGFloat(call, 3);
            CGFloat black = SlotCGFloat(call, 4);
            CGFloat alpha = SlotCGFloat(call, 5);
            if(!context) return 0;
            CGContextSetCMYKFillColor(context, cyan, magenta, yellow, black, alpha);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetCMYKStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cyan = SlotCGFloat(call, 1);
            CGFloat magenta = SlotCGFloat(call, 2);
            CGFloat yellow = SlotCGFloat(call, 3);
            CGFloat black = SlotCGFloat(call, 4);
            CGFloat alpha = SlotCGFloat(call, 5);
            if(!context) return 0;
            CGContextSetCMYKStrokeColor(context, cyan, magenta, yellow, black, alpha);
            return 1;
        }
        case LC32CoreGraphicsOpContextGetCTM: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetCTM(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetTextMatrix: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetTextMatrix(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetUserSpaceToDeviceSpaceTransform: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetUserSpaceToDeviceSpaceTransform(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetClipBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGContextGetClipBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextGetPathBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGContextGetPathBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpPathGetPathBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGPathGetPathBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpFontGetFontBBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGFontGetFontBBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextGetPathCurrentPoint: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint result = CGContextGetPathCurrentPoint(object);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpPathGetCurrentPoint: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            CGPoint result = CGPathGetCurrentPoint(object);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpLayerGetSize: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGLayerRef object = SlotHostObject<CGLayerRef>(call, 0);
            if(!object) return 0;
            CGSize result = CGLayerGetSize(object);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertPointToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint input = CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGPoint result = CGContextConvertPointToUserSpace(object, input);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertPointToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint input = CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGPoint result = CGContextConvertPointToDeviceSpace(object, input);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertSizeToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGSize input = CGSizeMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGSize result = CGContextConvertSizeToUserSpace(object, input);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertSizeToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGSize input = CGSizeMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGSize result = CGContextConvertSizeToDeviceSpace(object, input);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertRectToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect input = CGRectMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            CGRect result = CGContextConvertRectToUserSpace(object, input);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextConvertRectToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect input = CGRectMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            CGRect result = CGContextConvertRectToDeviceSpace(object, input);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpPathGetBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            return path && WriteGuestRect(
                SlotU32(call, 1), CGPathGetBoundingBox(path));
        }
    }
    return 0;
}

CGDataProviderRef LC32CoreGraphicsCopyLiveDataProvider(
        CGDataProviderRef provider) {
    return SnapshotGuestDataProvider(provider);
}

__END_DECLS
