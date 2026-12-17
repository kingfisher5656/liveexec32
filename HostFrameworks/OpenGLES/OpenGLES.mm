#define GLES_SILENCE_DEPRECATION 1

#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES1/gl.h>
#import <OpenGLES/ES1/glext.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <QuartzCore/CAEAGLLayer.h>
#import <QuartzCore/CATransaction.h>
#import <objc/runtime.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "bridge.h"
#include "../LC32/lc32_profile.h"
#include "../LC32/jit_launch.h"
#include "../LC32/guest_yield_backoff.h"
#include "../../GuestFrameworks/OpenGLES/LC32OpenGLESBridge.h"
#include "../../include/LC32GameProfile.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@interface EAGLContext (LC32EAGLCompatibility)
- (BOOL)lc32_renderbufferStorage:(NSUInteger)target
                    fromDrawable:(id<EAGLDrawable>)drawable;
@end

struct LC32ClientArrayContextState;

@interface LC32EAGLContextStateLifetime : NSObject {
@public
    uintptr_t _contextKey;
    uintptr_t _sharegroupKey;
    EAGLRenderingAPI _api;
    GLint _maxVertexAttribs;
    LC32ClientArrayContextState *_clientArrays;
}
@end

@interface LC32EAGLSharegroupStateLifetime : NSObject {
@public
    uintptr_t _sharegroupKey;
}
@end

namespace {

constexpr size_t kMaximumTransfer = 256u * 1024u * 1024u;
constexpr size_t kMaximumString = 16u * 1024u * 1024u;

thread_local GLenum bridgeError = GL_NO_ERROR;
thread_local uint32_t bridgeOpcode = 0;
std::atomic<bool> bridgeErrorLogged[1024];

void SetBridgeError(GLenum error) {
    // Calls the bridge refuses never reach GL, so a host GL probe cannot see
    // them; name each refused opcode once.
    if(bridgeOpcode < 1024 && !bridgeErrorLogged[bridgeOpcode].exchange(true))
        fprintf(stderr, "LC32GL: bridge refused opcode %u (error 0x%x)\n",
                bridgeOpcode, error);
    if(bridgeError == GL_NO_ERROR) bridgeError = error;
}

bool GuestRangeValid(uint32_t guestAddress, size_t byteCount) {
    return static_cast<uint64_t>(byteCount) <=
        (UINT64_C(1) << 32) - static_cast<uint64_t>(guestAddress);
}

bool ReadCall(uint32_t guestAddress, LC32OpenGLESCall &call) {
    constexpr uint32_t slotsOffset =
        static_cast<uint32_t>(offsetof(LC32OpenGLESCall, slots));
    static_assert(slotsOffset == 8, "unexpected LC32OpenGLESCall header size");
    if(!guestAddress) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }

    // Fast path: single epoch-protected ordinary page lookup. Check header
    // bounds BEFORE reading header, then check payload bounds against the
    // validated slotCount so a 0-slot packet at the end of a page never faults.
    size_t spanBytes = 0;
    if(const char *span = Dynarmic_direct_read_page_span(guestAddress, &spanBytes)) {
        if(spanBytes >= slotsOffset) {
            uint32_t version = 0;
            uint32_t slotCount = 0;
            memcpy(&version, span, sizeof(version));
            memcpy(&slotCount, span + sizeof(version), sizeof(slotCount));
            if(version != LC32OpenGLESABIVersion ||
               slotCount > LC32OpenGLESMaxSlots) {
                SetBridgeError(GL_INVALID_OPERATION);
                return false;
            }
            const size_t byteCount = slotCount * sizeof(call.slots[0]);
            if(spanBytes >= slotsOffset + byteCount) {
                call.version = version;
                call.slotCount = slotCount;
                if(byteCount) {
                    memcpy(call.slots, span + slotsOffset, byteCount);
                }
                return true;
            }
        }
    }

    struct {
        uint32_t version;
        uint32_t slotCount;
    } header = {};
    if(!GuestRangeValid(guestAddress, sizeof(header)) ||
       !Dynarmic_read_guest_memory_checked(guestAddress, &header, sizeof(header)) ||
       header.version != LC32OpenGLESABIVersion ||
       header.slotCount > LC32OpenGLESMaxSlots) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }

    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    if(byteCount &&
       (!GuestRangeValid(guestAddress, slotsOffset + byteCount) ||
        !Dynarmic_read_guest_memory_checked(
            static_cast<uint64_t>(guestAddress) + slotsOffset,
            call.slots, byteCount))) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool RequireSlots(const LC32OpenGLESCall &call, uint32_t count) {
    if(call.slotCount == count) return true;
    SetBridgeError(GL_INVALID_OPERATION);
    return false;
}

uint32_t SlotU32(const LC32OpenGLESCall &call, size_t index) {
    return static_cast<uint32_t>(call.slots[index]);
}

uint64_t SlotU64(const LC32OpenGLESCall &call, size_t index) {
    return call.slots[index];
}

int32_t SlotI32(const LC32OpenGLESCall &call, size_t index) {
    return static_cast<int32_t>(call.slots[index]);
}

GLfloat SlotFloat(const LC32OpenGLESCall &call, size_t index) {
    uint32_t bits = SlotU32(call, index);
    GLfloat value;
    static_assert(sizeof(value) == sizeof(bits));
    memcpy(&value, &bits, sizeof(value));
    return value;
}

bool CheckedByteCount(size_t count, size_t elementSize, size_t &bytes) {
    if(elementSize && count > kMaximumTransfer / elementSize) return false;
    bytes = count * elementSize;
    return bytes <= kMaximumTransfer;
}

template<typename T, size_t InlineCapacity>
struct SmallBuffer {
    static_assert(std::is_trivially_copyable_v<T>,
                  "SmallBuffer requires trivially copyable elements");
    alignas(T) T inlineStorage[InlineCapacity];
    std::vector<T> heapStorage;
    size_t count = 0;

    bool ResizeUninitialized(size_t n) {
        count = n;
        if(n <= InlineCapacity) {
            heapStorage.clear();
            return true;
        }
        try {
            heapStorage.resize(n);
            return true;
        } catch(const std::bad_alloc &) {
            count = 0;
            return false;
        }
    }

    bool ResizeZeroed(size_t n) {
        count = n;
        if(n <= InlineCapacity) {
            heapStorage.clear();
            if(n) memset(inlineStorage, 0, n * sizeof(T));
            return true;
        }
        try {
            heapStorage.assign(n, T{});
            return true;
        } catch(const std::bad_alloc &) {
            count = 0;
            return false;
        }
    }

    T *Data() {
        if(!count) return nullptr;
        return count <= InlineCapacity ? inlineStorage : heapStorage.data();
    }
    const T *Data() const {
        if(!count) return nullptr;
        return count <= InlineCapacity ? inlineStorage : heapStorage.data();
    }
};

template<typename T, size_t InlineCapacity>
bool ReadGuestArray(uint32_t guestAddress, size_t count,
                    SmallBuffer<T, InlineCapacity> &values) {
    size_t byteCount;
    if(!CheckedByteCount(count, sizeof(T), byteCount) ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(!values.ResizeUninitialized(count)) {
        SetBridgeError(GL_OUT_OF_MEMORY);
        return false;
    }
    if(byteCount &&
       !Dynarmic_read_guest_memory_checked(guestAddress, values.Data(),
                                           byteCount)) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

template<typename T>
bool ReadGuestArray(uint32_t guestAddress, size_t count,
                    std::vector<T> &values) {
    size_t byteCount;
    if(!CheckedByteCount(count, sizeof(T), byteCount) ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    values.resize(count);
    if(byteCount && Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(values.data())) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

template<typename T>
bool WriteGuestArray(uint32_t guestAddress, const T *values, size_t count) {
    size_t byteCount;
    if(!CheckedByteCount(count, sizeof(T), byteCount) ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(byteCount && Dynarmic_mem_1write(guestAddress, byteCount,
            reinterpret_cast<char *>(const_cast<T *>(values))) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool ReadGuestBytes(uint32_t guestAddress, size_t byteCount,
                    std::vector<uint8_t> &bytes) {
    if(byteCount > kMaximumTransfer ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    bytes.resize(byteCount);
    if(byteCount && Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(bytes.data())) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool GLZeroCopyClientArraysEnabled() {
    static const bool enabled = []() {
        const char *env = getenv("LC32_GL_ZERO_COPY");
        return !env || strcmp(env, "0") != 0;
    }();
    return enabled;
}

class UninitializedByteBuffer {
public:
    static constexpr size_t kMaxRetainedBytes = 256u * 1024u;

    UninitializedByteBuffer() = default;
    ~UninitializedByteBuffer() { free(data_); }
    UninitializedByteBuffer(const UninitializedByteBuffer &) = delete;
    UninitializedByteBuffer &operator=(const UninitializedByteBuffer &) = delete;
    UninitializedByteBuffer(UninitializedByteBuffer &&other) noexcept
        : data_(other.data_), size_(other.size_), capacity_(other.capacity_) {
        other.data_ = nullptr;
        other.size_ = 0;
        other.capacity_ = 0;
    }
    UninitializedByteBuffer &operator=(UninitializedByteBuffer &&other) noexcept {
        if(this != &other) {
            free(data_);
            data_ = other.data_;
            size_ = other.size_;
            capacity_ = other.capacity_;
            other.data_ = nullptr;
            other.size_ = 0;
            other.capacity_ = 0;
        }
        return *this;
    }

    bool ResizeUninitialized(size_t n, bool &oversizedOut) {
        size_ = n;
        if(n <= capacity_) return true;
        size_t newCapacity = capacity_ ? capacity_ : 4096u;
        while(newCapacity < n) {
            if(newCapacity >= (SIZE_MAX >> 1)) {
                newCapacity = n;
                break;
            }
            newCapacity <<= 1;
        }
        // Avoid doubling way past the retention cap for huge one-off draws.
        if(newCapacity > kMaxRetainedBytes && n > kMaxRetainedBytes) {
            newCapacity = n;
        }
        uint8_t *grown = static_cast<uint8_t *>(malloc(newCapacity));
        if(!grown) {
            size_ = 0;
            return false;
        }
        free(data_);
        data_ = grown;
        capacity_ = newCapacity;
        if(capacity_ > kMaxRetainedBytes) oversizedOut = true;
        return true;
    }

    void TrimIfOversized() {
        if(capacity_ > kMaxRetainedBytes) {
            free(data_);
            data_ = nullptr;
            size_ = 0;
            capacity_ = 0;
        }
    }

    uint8_t *Data() { return size_ ? data_ : nullptr; }
    const uint8_t *Data() const { return size_ ? data_ : nullptr; }
    size_t Size() const { return size_; }

private:
    uint8_t *data_ = nullptr;
    size_t size_ = 0;
    size_t capacity_ = 0;
};

struct DrawStagingScratch {
    static constexpr size_t kInlineArraySlots = 16;
    UninitializedByteBuffer indexBytes;
    std::array<UninitializedByteBuffer, kInlineArraySlots> arrayBuffers;
    std::vector<UninitializedByteBuffer> extraArrayBuffers;
    bool inUse = false;
    bool hasOversized = false;

    UninitializedByteBuffer &ArrayBufferAt(size_t slot) {
        if(slot < kInlineArraySlots) return arrayBuffers[slot];
        const size_t extra = slot - kInlineArraySlots;
        if(extra >= extraArrayBuffers.size()) {
            extraArrayBuffers.resize(extra + 1);
        }
        return extraArrayBuffers[extra];
    }

    void TrimOversized() {
        if(__builtin_expect(!hasOversized, 1)) return;
        indexBytes.TrimIfOversized();
        for(auto &buf : arrayBuffers) buf.TrimIfOversized();
        extraArrayBuffers.clear();
        extraArrayBuffers.shrink_to_fit();
        hasOversized = false;
    }
};

struct ScopedDrawStagingScratch {
    DrawStagingScratch *claimed = nullptr;
    std::unique_ptr<DrawStagingScratch> overflow;
    GLuint disabledUnusedInline[16];
    uint8_t disabledUnusedCount = 0;
    std::vector<GLuint> disabledUnusedExtra;

    void DisableUnusedVertexAttrib(GLuint index) {
        glDisableVertexAttribArray(index);
        if(disabledUnusedCount < 16) {
            disabledUnusedInline[disabledUnusedCount++] = index;
        } else {
            disabledUnusedExtra.push_back(index);
        }
    }

    DrawStagingScratch &Ensure() {
        if(!claimed) {
            thread_local DrawStagingScratch tlsScratch;
            if(!tlsScratch.inUse) {
                tlsScratch.inUse = true;
                claimed = &tlsScratch;
            } else {
                overflow.reset(new DrawStagingScratch());
                claimed = overflow.get();
            }
        }
        return *claimed;
    }

    ~ScopedDrawStagingScratch() {
        for(uint8_t i = 0; i < disabledUnusedCount; ++i) {
            glEnableVertexAttribArray(disabledUnusedInline[i]);
        }
        for(GLuint index : disabledUnusedExtra) {
            glEnableVertexAttribArray(index);
        }
        if(claimed && !overflow) {
            claimed->TrimOversized();
            claimed->inUse = false;
        }
    }
};

bool ReadGuestBytesUninitialized(uint32_t guestAddress, size_t byteCount,
                                 UninitializedByteBuffer &bytes,
                                 bool &oversizedFlag) {
    if(byteCount > kMaximumTransfer ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(!bytes.ResizeUninitialized(byteCount, oversizedFlag)) {
        SetBridgeError(GL_OUT_OF_MEMORY);
        return false;
    }
    if(byteCount && !Dynarmic_read_guest_memory_checked(
            guestAddress, bytes.Data(), byteCount)) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool WriteGuestBytes(uint32_t guestAddress, const void *bytes,
                     size_t byteCount) {
    if(byteCount > kMaximumTransfer ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(byteCount && Dynarmic_mem_1write(guestAddress, byteCount,
            reinterpret_cast<char *>(const_cast<void *>(bytes))) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool ReadGuestCString(uint32_t guestAddress, std::string &string) {
    if(!guestAddress) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }

    string.clear();
    char chunk[256];
    while(string.size() < kMaximumString) {
        if(string.size() > UINT32_MAX - guestAddress) {
            SetBridgeError(GL_INVALID_OPERATION);
            return false;
        }
        const uint32_t currentAddress =
            guestAddress + static_cast<uint32_t>(string.size());
        size_t amount = std::min(sizeof(chunk),
            kMaximumString - string.size());
        size_t pageRemaining = DYN_PAGE_SIZE -
            (currentAddress & DYN_PAGE_MASK);
        amount = std::min(amount, pageRemaining);
        if(Dynarmic_mem_1read(currentAddress, amount, chunk) != 0) {
            SetBridgeError(GL_INVALID_OPERATION);
            return false;
        }
        const char *terminator = static_cast<const char *>(
            memchr(chunk, '\0', amount));
        size_t used = terminator ? static_cast<size_t>(terminator - chunk)
                                 : amount;
        string.append(chunk, used);
        if(terminator) return true;
    }
    SetBridgeError(GL_INVALID_VALUE);
    return false;
}

size_t StateElementCount(GLenum pname) {
    switch(pname) {
        case GL_MODELVIEW_MATRIX:
        case GL_PROJECTION_MATRIX:
        case GL_TEXTURE_MATRIX:
#ifdef GL_MODELVIEW_MATRIX_FLOAT_AS_INT_BITS_OES
        case GL_MODELVIEW_MATRIX_FLOAT_AS_INT_BITS_OES:
        case GL_PROJECTION_MATRIX_FLOAT_AS_INT_BITS_OES:
        case GL_TEXTURE_MATRIX_FLOAT_AS_INT_BITS_OES:
#endif
            return 16;
        case GL_CURRENT_NORMAL:
        case GL_POINT_DISTANCE_ATTENUATION:
            return 3;
        case GL_CURRENT_COLOR:
        case GL_CURRENT_TEXTURE_COORDS:
        case GL_FOG_COLOR:
        case GL_LIGHT_MODEL_AMBIENT:
            return 4;
        case GL_SMOOTH_LINE_WIDTH_RANGE:
        case GL_SMOOTH_POINT_SIZE_RANGE:
            return 2;
        case GL_ALIASED_LINE_WIDTH_RANGE:
        case GL_ALIASED_POINT_SIZE_RANGE:
        case GL_DEPTH_RANGE:
        case GL_MAX_VIEWPORT_DIMS:
            return 2;
        case GL_BLEND_COLOR:
        case GL_COLOR_CLEAR_VALUE:
        case GL_COLOR_WRITEMASK:
        case GL_SCISSOR_BOX:
        case GL_VIEWPORT:
            return 4;
        case GL_COMPRESSED_TEXTURE_FORMATS: {
            GLint count = 0;
            glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &count);
            return count >= 0 && count < 4096
                ? static_cast<size_t>(count)
                : std::numeric_limits<size_t>::max();
        }
        case GL_SHADER_BINARY_FORMATS: {
            GLint count = 0;
            glGetIntegerv(GL_NUM_SHADER_BINARY_FORMATS, &count);
            return count >= 0 && count < 4096
                ? static_cast<size_t>(count)
                : std::numeric_limits<size_t>::max();
        }
#ifdef GL_PROGRAM_BINARY_FORMATS
        case GL_PROGRAM_BINARY_FORMATS: {
            GLint count = 0;
            glGetIntegerv(GL_NUM_PROGRAM_BINARY_FORMATS, &count);
            return count >= 0 && count < 4096
                ? static_cast<size_t>(count)
                : std::numeric_limits<size_t>::max();
        }
#endif
        case GL_ACTIVE_TEXTURE:
        case GL_ALPHA_TEST:
        case GL_ALPHA_TEST_FUNC:
        case GL_ALPHA_TEST_REF:
        case GL_ALPHA_BITS:
        case GL_ARRAY_BUFFER_BINDING:
        case GL_BLEND:
        case GL_BLEND_DST:
        case GL_BLEND_DST_ALPHA:
        case GL_BLEND_DST_RGB:
        case GL_BLEND_EQUATION_ALPHA:
        case GL_BLEND_EQUATION_RGB:
        case GL_BLEND_SRC_ALPHA:
        case GL_BLEND_SRC_RGB:
        case GL_BLEND_SRC:
        case GL_BLUE_BITS:
        case GL_CLIENT_ACTIVE_TEXTURE:
        case GL_CLIP_PLANE0:
        case GL_CLIP_PLANE1:
        case GL_CLIP_PLANE2:
        case GL_CLIP_PLANE3:
        case GL_CLIP_PLANE4:
        case GL_CLIP_PLANE5:
        case GL_COLOR_ARRAY:
        case GL_COLOR_ARRAY_BUFFER_BINDING:
        case GL_COLOR_ARRAY_SIZE:
        case GL_COLOR_ARRAY_STRIDE:
        case GL_COLOR_ARRAY_TYPE:
        case GL_COLOR_LOGIC_OP:
        case GL_COLOR_MATERIAL:
        case GL_CULL_FACE:
        case GL_CULL_FACE_MODE:
        case GL_CURRENT_PROGRAM:
        case GL_DEPTH_BITS:
        case GL_DEPTH_CLEAR_VALUE:
        case GL_DEPTH_FUNC:
        case GL_DEPTH_TEST:
        case GL_DEPTH_WRITEMASK:
        case GL_DITHER:
        case GL_ELEMENT_ARRAY_BUFFER_BINDING:
        case GL_FRAMEBUFFER_BINDING:
        case GL_FRONT_FACE:
        case GL_FOG:
        case GL_FOG_DENSITY:
        case GL_FOG_END:
        case GL_FOG_HINT:
        case GL_FOG_MODE:
        case GL_FOG_START:
        case GL_GENERATE_MIPMAP_HINT:
        case GL_GREEN_BITS:
        case GL_IMPLEMENTATION_COLOR_READ_FORMAT:
        case GL_IMPLEMENTATION_COLOR_READ_TYPE:
        case GL_LINE_WIDTH:
        case GL_LINE_SMOOTH:
        case GL_LINE_SMOOTH_HINT:
        case GL_LIGHTING:
        case GL_LIGHT_MODEL_TWO_SIDE:
        case GL_LIGHT0:
        case GL_LIGHT1:
        case GL_LIGHT2:
        case GL_LIGHT3:
        case GL_LIGHT4:
        case GL_LIGHT5:
        case GL_LIGHT6:
        case GL_LIGHT7:
        case GL_LOGIC_OP_MODE:
        case GL_MATRIX_MODE:
        case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS:
        case GL_MAX_CLIP_PLANES:
        case GL_MAX_CUBE_MAP_TEXTURE_SIZE:
        case GL_MAX_FRAGMENT_UNIFORM_VECTORS:
        case GL_MAX_RENDERBUFFER_SIZE:
        case GL_MAX_LIGHTS:
        case GL_MAX_MODELVIEW_STACK_DEPTH:
        case GL_MAX_PROJECTION_STACK_DEPTH:
#ifdef GL_MAX_SAMPLES_APPLE
        case GL_MAX_SAMPLES_APPLE:
#endif
        case GL_MAX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_TEXTURE_SIZE:
        case GL_MAX_TEXTURE_STACK_DEPTH:
        case GL_MAX_TEXTURE_UNITS:
        case GL_MAX_VARYING_VECTORS:
        case GL_MAX_VERTEX_ATTRIBS:
        case GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_VERTEX_UNIFORM_VECTORS:
        case GL_NUM_COMPRESSED_TEXTURE_FORMATS:
        case GL_NUM_SHADER_BINARY_FORMATS:
        case GL_MODELVIEW_STACK_DEPTH:
        case GL_PROJECTION_STACK_DEPTH:
        case GL_MULTISAMPLE:
        case GL_NORMAL_ARRAY:
        case GL_NORMAL_ARRAY_BUFFER_BINDING:
        case GL_NORMAL_ARRAY_STRIDE:
        case GL_NORMAL_ARRAY_TYPE:
        case GL_NORMALIZE:
        case GL_PACK_ALIGNMENT:
        case GL_PERSPECTIVE_CORRECTION_HINT:
        case GL_POINT_FADE_THRESHOLD_SIZE:
        case GL_POINT_SIZE:
        case GL_POINT_SIZE_MAX:
        case GL_POINT_SIZE_MIN:
        case GL_POINT_SMOOTH:
        case GL_POINT_SMOOTH_HINT:
        case GL_POLYGON_OFFSET_FACTOR:
        case GL_POLYGON_OFFSET_FILL:
        case GL_POLYGON_OFFSET_UNITS:
        case GL_RED_BITS:
        case GL_RENDERBUFFER_BINDING:
        case GL_RESCALE_NORMAL:
        case GL_SAMPLE_ALPHA_TO_COVERAGE:
        case GL_SAMPLE_ALPHA_TO_ONE:
        case GL_SAMPLE_BUFFERS:
        case GL_SAMPLE_COVERAGE:
        case GL_SAMPLE_COVERAGE_INVERT:
        case GL_SAMPLE_COVERAGE_VALUE:
        case GL_SAMPLES:
        case GL_SCISSOR_TEST:
        case GL_SHADE_MODEL:
        case GL_SHADER_COMPILER:
        case GL_STENCIL_BACK_FAIL:
        case GL_STENCIL_BACK_FUNC:
        case GL_STENCIL_BACK_PASS_DEPTH_FAIL:
        case GL_STENCIL_BACK_PASS_DEPTH_PASS:
        case GL_STENCIL_BACK_REF:
        case GL_STENCIL_BACK_VALUE_MASK:
        case GL_STENCIL_BACK_WRITEMASK:
        case GL_STENCIL_BITS:
        case GL_STENCIL_CLEAR_VALUE:
        case GL_STENCIL_FAIL:
        case GL_STENCIL_FUNC:
        case GL_STENCIL_PASS_DEPTH_FAIL:
        case GL_STENCIL_PASS_DEPTH_PASS:
        case GL_STENCIL_REF:
        case GL_STENCIL_TEST:
        case GL_STENCIL_VALUE_MASK:
        case GL_STENCIL_WRITEMASK:
        case GL_SUBPIXEL_BITS:
        case GL_TEXTURE_BINDING_2D:
        case GL_TEXTURE_BINDING_CUBE_MAP:
        case GL_TEXTURE_2D:
        case GL_TEXTURE_COORD_ARRAY:
        case GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING:
        case GL_TEXTURE_COORD_ARRAY_SIZE:
        case GL_TEXTURE_COORD_ARRAY_STRIDE:
        case GL_TEXTURE_COORD_ARRAY_TYPE:
        case GL_TEXTURE_STACK_DEPTH:
        case GL_UNPACK_ALIGNMENT:
        case GL_VERTEX_ARRAY:
        case GL_VERTEX_ARRAY_BUFFER_BINDING:
        case GL_VERTEX_ARRAY_SIZE:
        case GL_VERTEX_ARRAY_STRIDE:
        case GL_VERTEX_ARRAY_TYPE:
#ifdef GL_POINT_SPRITE_OES
        case GL_POINT_SPRITE_OES:
#endif
#ifdef GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
#ifdef GL_VERTEX_ARRAY_BINDING_OES
        case GL_VERTEX_ARRAY_BINDING_OES:
#endif
#ifdef GL_DRAW_FRAMEBUFFER_BINDING_APPLE
        case GL_READ_FRAMEBUFFER_BINDING_APPLE:
#endif
#ifdef GL_POINT_SIZE_ARRAY_OES
        case GL_POINT_SIZE_ARRAY_OES:
        case GL_POINT_SIZE_ARRAY_BUFFER_BINDING_OES:
        case GL_POINT_SIZE_ARRAY_STRIDE_OES:
        case GL_POINT_SIZE_ARRAY_TYPE_OES:
#endif
#ifdef GL_MATRIX_PALETTE_OES
        case GL_MATRIX_PALETTE_OES:
        case GL_MAX_PALETTE_MATRICES_OES:
        case GL_MAX_VERTEX_UNITS_OES:
        case GL_CURRENT_PALETTE_MATRIX_OES:
        case GL_MATRIX_INDEX_ARRAY_OES:
        case GL_MATRIX_INDEX_ARRAY_SIZE_OES:
        case GL_MATRIX_INDEX_ARRAY_TYPE_OES:
        case GL_MATRIX_INDEX_ARRAY_STRIDE_OES:
        case GL_MATRIX_INDEX_ARRAY_BUFFER_BINDING_OES:
        case GL_WEIGHT_ARRAY_OES:
        case GL_WEIGHT_ARRAY_SIZE_OES:
        case GL_WEIGHT_ARRAY_TYPE_OES:
        case GL_WEIGHT_ARRAY_STRIDE_OES:
        case GL_WEIGHT_ARRAY_BUFFER_BINDING_OES:
#endif
#ifdef GL_CLIP_DISTANCE6_APPLE
        case GL_CLIP_DISTANCE6_APPLE:
        case GL_CLIP_DISTANCE7_APPLE:
#endif
#ifdef GL_PROGRAM_PIPELINE_BINDING_EXT
        case GL_PROGRAM_PIPELINE_BINDING_EXT:
#endif
#ifdef GL_FRAGMENT_SHADER_DISCARDS_SAMPLES_EXT
        case GL_FRAGMENT_SHADER_DISCARDS_SAMPLES_EXT:
#endif
#ifdef GL_PRIMITIVE_RESTART_FIXED_INDEX
        case GL_PRIMITIVE_RESTART_FIXED_INDEX:
        case GL_TRANSFORM_FEEDBACK_BINDING:
        case GL_RASTERIZER_DISCARD:
        case GL_TEXTURE_BINDING_3D:
        case GL_TEXTURE_BINDING_2D_ARRAY:
        case GL_SAMPLER_BINDING:
        case GL_READ_BUFFER:
        case GL_DRAW_BUFFER0:
        case GL_DRAW_BUFFER1:
        case GL_DRAW_BUFFER2:
        case GL_DRAW_BUFFER3:
        case GL_DRAW_BUFFER4:
        case GL_DRAW_BUFFER5:
        case GL_DRAW_BUFFER6:
        case GL_DRAW_BUFFER7:
        case GL_DRAW_BUFFER8:
        case GL_DRAW_BUFFER9:
        case GL_DRAW_BUFFER10:
        case GL_DRAW_BUFFER11:
        case GL_DRAW_BUFFER12:
        case GL_DRAW_BUFFER13:
        case GL_DRAW_BUFFER14:
        case GL_DRAW_BUFFER15:
        case GL_UNPACK_IMAGE_HEIGHT:
        case GL_UNPACK_SKIP_IMAGES:
        case GL_UNPACK_ROW_LENGTH:
        case GL_UNPACK_SKIP_ROWS:
        case GL_UNPACK_SKIP_PIXELS:
        case GL_PACK_ROW_LENGTH:
        case GL_PACK_SKIP_ROWS:
        case GL_PACK_SKIP_PIXELS:
        case GL_PIXEL_PACK_BUFFER_BINDING:
        case GL_PIXEL_UNPACK_BUFFER_BINDING:
        case GL_TRANSFORM_FEEDBACK_BUFFER_BINDING:
        case GL_TRANSFORM_FEEDBACK_PAUSED:
        case GL_TRANSFORM_FEEDBACK_ACTIVE:
        case GL_UNIFORM_BUFFER_BINDING:
        case GL_FRAGMENT_SHADER_DERIVATIVE_HINT:
        case GL_MAX_ELEMENT_INDEX:
        case GL_MAX_3D_TEXTURE_SIZE:
        case GL_MAX_ARRAY_TEXTURE_LAYERS:
        case GL_MAX_TEXTURE_LOD_BIAS:
        case GL_MAX_DRAW_BUFFERS:
        case GL_MAX_COLOR_ATTACHMENTS:
        case GL_MAX_ELEMENTS_INDICES:
        case GL_MAX_ELEMENTS_VERTICES:
        case GL_NUM_PROGRAM_BINARY_FORMATS:
        case GL_MAX_SERVER_WAIT_TIMEOUT:
        case GL_NUM_EXTENSIONS:
        case GL_MAJOR_VERSION:
        case GL_MINOR_VERSION:
        case GL_MAX_VERTEX_UNIFORM_COMPONENTS:
        case GL_MAX_VERTEX_UNIFORM_BLOCKS:
        case GL_MAX_VERTEX_OUTPUT_COMPONENTS:
        case GL_MAX_FRAGMENT_UNIFORM_COMPONENTS:
        case GL_MAX_FRAGMENT_UNIFORM_BLOCKS:
        case GL_MAX_FRAGMENT_INPUT_COMPONENTS:
        case GL_MIN_PROGRAM_TEXEL_OFFSET:
        case GL_MAX_PROGRAM_TEXEL_OFFSET:
        case GL_MAX_UNIFORM_BUFFER_BINDINGS:
        case GL_MAX_UNIFORM_BLOCK_SIZE:
        case GL_UNIFORM_BUFFER_OFFSET_ALIGNMENT:
        case GL_MAX_COMBINED_UNIFORM_BLOCKS:
        case GL_MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS:
        case GL_MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS:
        case GL_MAX_VARYING_COMPONENTS:
        case GL_MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS:
        case GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS:
        case GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS:
        case GL_COPY_READ_BUFFER_BINDING:
        case GL_COPY_WRITE_BUFFER_BINDING:
#endif
            return 1;
        default:
            return std::numeric_limits<size_t>::max();
    }
}

size_t TextureParameterElementCount(GLenum pname) {
#ifdef GL_TEXTURE_CROP_RECT_OES
    if(pname == GL_TEXTURE_CROP_RECT_OES) return 4;
#endif
#ifdef GL_TEXTURE_BORDER_COLOR
    if(pname == GL_TEXTURE_BORDER_COLOR) return 4;
#endif
    switch(pname) {
        case GL_TEXTURE_MAG_FILTER:
        case GL_TEXTURE_MIN_FILTER:
        case GL_TEXTURE_WRAP_S:
        case GL_TEXTURE_WRAP_T:
#ifdef GL_GENERATE_MIPMAP
        case GL_GENERATE_MIPMAP:
#endif
#ifdef GL_TEXTURE_MAX_LEVEL_APPLE
        case GL_TEXTURE_MAX_LEVEL_APPLE:
#endif
#ifdef GL_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
#ifdef GL_TEXTURE_COMPARE_MODE_EXT
        case GL_TEXTURE_COMPARE_MODE_EXT:
        case GL_TEXTURE_COMPARE_FUNC_EXT:
#endif
#ifdef GL_TEXTURE_IMMUTABLE_FORMAT_EXT
        case GL_TEXTURE_IMMUTABLE_FORMAT_EXT:
#endif
#ifdef GL_TEXTURE_WRAP_R
        case GL_TEXTURE_WRAP_R:
        case GL_TEXTURE_MIN_LOD:
        case GL_TEXTURE_MAX_LOD:
        case GL_TEXTURE_BASE_LEVEL:
        case GL_TEXTURE_SWIZZLE_R:
        case GL_TEXTURE_SWIZZLE_G:
        case GL_TEXTURE_SWIZZLE_B:
        case GL_TEXTURE_SWIZZLE_A:
        case GL_TEXTURE_IMMUTABLE_LEVELS:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t SamplerParameterElementCount(GLenum pname) {
    switch(pname) {
        case GL_TEXTURE_MAG_FILTER:
        case GL_TEXTURE_MIN_FILTER:
        case GL_TEXTURE_WRAP_S:
        case GL_TEXTURE_WRAP_T:
#ifdef GL_TEXTURE_WRAP_R
        case GL_TEXTURE_WRAP_R:
        case GL_TEXTURE_MIN_LOD:
        case GL_TEXTURE_MAX_LOD:
        case GL_TEXTURE_COMPARE_MODE:
        case GL_TEXTURE_COMPARE_FUNC:
#endif
#ifdef GL_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t ClearBufferElementCount(GLenum buffer) {
    switch(buffer) {
        case GL_COLOR: return 4;
        case GL_DEPTH:
        case GL_STENCIL: return 1;
        default: return 0;
    }
}

size_t UniformBlockElementCount(GLuint program, GLuint blockIndex,
                                GLenum pname) {
#ifdef GL_UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES
    if(pname == GL_UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES) {
        GLint count = 0;
        glGetActiveUniformBlockiv(program, blockIndex,
            GL_UNIFORM_BLOCK_ACTIVE_UNIFORMS, &count);
        return count >= 0 && count < 4096
            ? static_cast<size_t>(count)
            : std::numeric_limits<size_t>::max();
    }
#endif
    return 1;
}

size_t TextureEnvironmentElementCount(GLenum pname) {
    switch(pname) {
        case GL_TEXTURE_ENV_COLOR:
            return 4;
        case GL_TEXTURE_ENV_MODE:
        case GL_COMBINE_RGB:
        case GL_COMBINE_ALPHA:
        case GL_RGB_SCALE:
        case GL_ALPHA_SCALE:
        case GL_SRC0_RGB:
        case GL_SRC1_RGB:
        case GL_SRC2_RGB:
        case GL_SRC0_ALPHA:
        case GL_SRC1_ALPHA:
        case GL_SRC2_ALPHA:
        case GL_OPERAND0_RGB:
        case GL_OPERAND1_RGB:
        case GL_OPERAND2_RGB:
        case GL_OPERAND0_ALPHA:
        case GL_OPERAND1_ALPHA:
        case GL_OPERAND2_ALPHA:
#ifdef GL_COORD_REPLACE_OES
        case GL_COORD_REPLACE_OES:
#endif
#ifdef GL_TEXTURE_LOD_BIAS_EXT
        case GL_TEXTURE_LOD_BIAS_EXT:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t FogElementCount(GLenum pname) {
    switch(pname) {
        case GL_FOG_COLOR:
            return 4;
        case GL_FOG_MODE:
        case GL_FOG_DENSITY:
        case GL_FOG_START:
        case GL_FOG_END:
            return 1;
        default:
            return 0;
    }
}

size_t LightElementCount(GLenum pname) {
    switch(pname) {
        case GL_AMBIENT:
        case GL_DIFFUSE:
        case GL_SPECULAR:
        case GL_POSITION:
            return 4;
        case GL_SPOT_DIRECTION:
            return 3;
        case GL_SPOT_EXPONENT:
        case GL_SPOT_CUTOFF:
        case GL_CONSTANT_ATTENUATION:
        case GL_LINEAR_ATTENUATION:
        case GL_QUADRATIC_ATTENUATION:
            return 1;
        default:
            return 0;
    }
}

size_t MaterialElementCount(GLenum pname) {
    switch(pname) {
        case GL_AMBIENT:
        case GL_DIFFUSE:
        case GL_SPECULAR:
        case GL_EMISSION:
        case GL_AMBIENT_AND_DIFFUSE:
            return 4;
        case GL_SHININESS:
            return 1;
        default:
            return 0;
    }
}

size_t LightModelElementCount(GLenum pname) {
    switch(pname) {
        case GL_LIGHT_MODEL_AMBIENT:
            return 4;
        case GL_LIGHT_MODEL_TWO_SIDE:
            return 1;
        default:
            return 0;
    }
}

size_t PointParameterElementCount(GLenum pname) {
    switch(pname) {
        case GL_POINT_DISTANCE_ATTENUATION:
            return 3;
        case GL_POINT_SIZE_MIN:
        case GL_POINT_SIZE_MAX:
        case GL_POINT_FADE_THRESHOLD_SIZE:
            return 1;
        default:
            return 0;
    }
}

bool PixelBytesPerPixel(GLenum format, GLenum type, size_t &bytesPerPixel,
                        GLenum &error);

bool PixelBytesPerPixel(GLenum format, GLenum type, size_t &bytesPerPixel,
                        GLenum &error) {
    error = GL_NO_ERROR;
    size_t components = 0;
    switch(format) {
        case GL_ALPHA:
        case GL_LUMINANCE:
#ifdef GL_RED
        case GL_RED:
        case GL_RED_INTEGER:
#endif
        case GL_DEPTH_COMPONENT:
            components = 1;
            break;
        case GL_LUMINANCE_ALPHA:
#ifdef GL_RG
        case GL_RG:
        case GL_RG_INTEGER:
#endif
            components = 2;
            break;
        case GL_RGB:
#ifdef GL_RGB_INTEGER
        case GL_RGB_INTEGER:
#endif
            components = 3;
            break;
        case GL_RGBA:
#ifdef GL_RGBA_INTEGER
        case GL_RGBA_INTEGER:
#endif
        /* APPLE_texture_format_BGRA8888: legacy iOS games (H.A.W.X.)
         * upload every texture as BGRA; rejecting it left them white. */
        case 0x80E1: /* GL_BGRA_EXT / GL_BGRA_IMG */
            components = 4;
            break;
#ifdef GL_DEPTH_STENCIL
        case GL_DEPTH_STENCIL:
            components = 2;
            break;
#endif
        default:
            error = GL_INVALID_ENUM;
            return false;
    }

    switch(type) {
        case GL_UNSIGNED_BYTE:
        case GL_BYTE:
            bytesPerPixel = components;
            return true;
        case GL_UNSIGNED_SHORT:
        case GL_SHORT:
#ifdef GL_HALF_FLOAT
        case GL_HALF_FLOAT:
#endif
#ifdef GL_HALF_FLOAT_OES
        case GL_HALF_FLOAT_OES:   // OES_texture_half_float (ES 2)
#endif
            return CheckedByteCount(components, 2, bytesPerPixel);
        case GL_UNSIGNED_INT:
        case GL_INT:
        case GL_FLOAT:
            return CheckedByteCount(components, 4, bytesPerPixel);
        case GL_UNSIGNED_SHORT_5_6_5:
            if(format != GL_RGB) break;
            bytesPerPixel = 2;
            return true;
        case GL_UNSIGNED_SHORT_4_4_4_4:
        case GL_UNSIGNED_SHORT_5_5_5_1:
            if(format != GL_RGBA) break;
            bytesPerPixel = 2;
            return true;
#ifdef GL_UNSIGNED_INT_2_10_10_10_REV
        case GL_UNSIGNED_INT_2_10_10_10_REV:
        case GL_UNSIGNED_INT_10F_11F_11F_REV:
        case GL_UNSIGNED_INT_5_9_9_9_REV:
            if(format != GL_RGBA && format != GL_RGBA_INTEGER &&
               format != GL_RGB) break;
            bytesPerPixel = 4;
            return true;
        case GL_UNSIGNED_INT_24_8:
            if(format != GL_DEPTH_STENCIL) break;
            bytesPerPixel = 4;
            return true;
        case GL_FLOAT_32_UNSIGNED_INT_24_8_REV:
            if(format != GL_DEPTH_STENCIL) break;
            bytesPerPixel = 8;
            return true;
#endif
        default:
            error = GL_INVALID_ENUM;
            return false;
    }
    error = GL_INVALID_OPERATION;
    return false;
}

bool PixelVolumeSize(GLsizei width, GLsizei height, GLsizei depth,
                     GLenum format, GLenum type, GLint alignment,
                     GLint rowLength, GLint imageHeight, GLint skipPixels,
                     GLint skipRows, GLint skipImages, size_t &byteCount,
                     GLenum &error, size_t *rowBytesOutput = nullptr,
                     size_t *rowStrideOutput = nullptr,
                     size_t *dataOffsetOutput = nullptr) {
    error = GL_NO_ERROR;
    byteCount = 0;
    if(rowBytesOutput) *rowBytesOutput = 0;
    if(rowStrideOutput) *rowStrideOutput = 0;
    if(dataOffsetOutput) *dataOffsetOutput = 0;
    if(width < 0 || height < 0 || depth < 0 || rowLength < 0 ||
       imageHeight < 0 || skipPixels < 0 || skipRows < 0 || skipImages < 0) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(alignment != 1 && alignment != 2 && alignment != 4 && alignment != 8) {
        error = GL_INVALID_OPERATION;
        return false;
    }
    size_t bytesPerPixel = 0;
    if(!PixelBytesPerPixel(format, type, bytesPerPixel, error)) return false;
    size_t rowBytes;
    if(!CheckedByteCount(static_cast<size_t>(width), bytesPerPixel,
                         rowBytes)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(rowBytesOutput) *rowBytesOutput = rowBytes;
    if(!width || !height || !depth) {
        return true;
    }

    const size_t rowPixels = rowLength ? static_cast<size_t>(rowLength)
                                       : static_cast<size_t>(width);
    const size_t imageRows = imageHeight ? static_cast<size_t>(imageHeight)
                                         : static_cast<size_t>(height);
    size_t rawRow;
    if(!CheckedByteCount(rowPixels, bytesPerPixel, rawRow) ||
       rawRow > kMaximumTransfer - static_cast<size_t>(alignment - 1)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    const size_t rowStride =
        (rawRow + static_cast<size_t>(alignment - 1)) &
        ~static_cast<size_t>(alignment - 1);
    if(rowStrideOutput) *rowStrideOutput = rowStride;
    size_t imageStride;
    if(!CheckedByteCount(imageRows, rowStride, imageStride)) {
        error = GL_INVALID_VALUE;
        return false;
    }

    const auto addProduct = [&](size_t count, size_t stride,
                                size_t &total) -> bool {
        size_t amount;
        if(!CheckedByteCount(count, stride, amount) ||
           amount > kMaximumTransfer - total) return false;
        total += amount;
        return true;
    };
    size_t dataOffset = 0;
    if(!addProduct(static_cast<size_t>(skipImages), imageStride,
                   dataOffset) ||
       !addProduct(static_cast<size_t>(skipRows), rowStride, dataOffset) ||
       !addProduct(static_cast<size_t>(skipPixels), bytesPerPixel,
                   dataOffset)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(dataOffsetOutput) *dataOffsetOutput = dataOffset;
    size_t total = dataOffset;
    if(
       !addProduct(static_cast<size_t>(depth - 1), imageStride, total) ||
       !addProduct(static_cast<size_t>(height - 1), rowStride, total) ||
       rowBytes > kMaximumTransfer - total) {
        error = GL_INVALID_VALUE;
        return false;
    }
    total += rowBytes;
    byteCount = total;
    return true;
}

size_t IndexElementSize(GLenum type) {
    switch(type) {
        case GL_UNSIGNED_BYTE: return sizeof(GLubyte);
        case GL_UNSIGNED_SHORT: return sizeof(GLushort);
#ifdef GL_UNSIGNED_INT
        case GL_UNSIGNED_INT: return sizeof(GLuint);
#endif
        default: return 0;
    }
}

enum class ClientArrayKind : uint8_t {
    VertexAttrib,
    Vertex,
    Color,
    TexCoord,
    Normal,
    PointSize,
    MatrixIndex,
    Weight,
};

struct ClientArrayDescriptor {
    ClientArrayKind kind = ClientArrayKind::VertexAttrib;
    GLuint index = 0;
    GLint size = 0;
    GLenum type = 0;
    GLboolean normalized = GL_FALSE;
    GLsizei stride = 0;
    uint32_t guestPointer = 0;
    GLuint divisor = 0;
    bool integer = false;
    bool valid = false;
};
static_assert(std::is_trivially_copyable_v<ClientArrayDescriptor> &&
              std::is_trivially_destructible_v<ClientArrayDescriptor>,
              "ClientArrayDescriptor must remain trivially copyable/destructible");

struct ClientArrayList {
    static constexpr size_t kInlineCapacity = 16;
    union InlineSlot {
        ClientArrayDescriptor item;
        InlineSlot() noexcept {}
    };
    InlineSlot inlineItems[kInlineCapacity];
    std::vector<ClientArrayDescriptor> extraItems;
    size_t count = 0;

    void Clear() {
        count = 0;
        if(!extraItems.empty()) extraItems.clear();
    }

    bool Empty() const { return count == 0; }
    size_t Size() const { return count; }

    void Push(const ClientArrayDescriptor &item) {
        if(count < kInlineCapacity) {
            new (&inlineItems[count++].item) ClientArrayDescriptor(item);
        } else {
            extraItems.push_back(item);
            count++;
        }
    }

    ClientArrayDescriptor &operator[](size_t index) {
        return index < kInlineCapacity
            ? inlineItems[index].item
            : extraItems[index - kInlineCapacity];
    }

    const ClientArrayDescriptor &operator[](size_t index) const {
        return index < kInlineCapacity
            ? inlineItems[index].item
            : extraItems[index - kInlineCapacity];
    }

    void Truncate(size_t newCount) {
        if(newCount >= count) return;
        count = newCount;
        if(count <= kInlineCapacity) {
            if(!extraItems.empty()) extraItems.clear();
        } else {
            extraItems.resize(count - kInlineCapacity);
        }
    }
};

struct VertexArrayClientState {
    static constexpr GLuint kFastVertexAttribs = 32;
    static constexpr size_t kFastTexCoords = 8;

    ClientArrayDescriptor fastVertexAttribs[kFastVertexAttribs];
    GLuint fastVertexAttribDivisors[kFastVertexAttribs] = {};
    uint32_t enabledVertexAttribMask = 0;
    uint32_t validVertexAttribMask = 0;
    std::unordered_map<GLuint, ClientArrayDescriptor> extraVertexAttribs;
    std::unordered_set<GLuint> extraEnabledVertexAttribs;
    std::unordered_map<GLuint, GLuint> extraVertexAttribDivisors;

    ClientArrayDescriptor fastTexCoords[kFastTexCoords];
    uint8_t enabledTexCoordMask = 0;
    uint8_t validTexCoordMask = 0;
    std::unordered_map<GLenum, ClientArrayDescriptor> extraTexCoords;
    std::unordered_set<GLenum> extraEnabledTexCoords;

    ClientArrayDescriptor vertex;
    ClientArrayDescriptor color;
    ClientArrayDescriptor normal;
    ClientArrayDescriptor pointSize;
    ClientArrayDescriptor matrixIndex;
    ClientArrayDescriptor weight;
    bool vertexEnabled = false;
    bool colorEnabled = false;
    bool normalEnabled = false;
    bool pointSizeEnabled = false;
    bool matrixIndexEnabled = false;
    bool weightEnabled = false;

    void SetVertexAttribEnabled(GLuint index, bool enabled) {
        if(index < kFastVertexAttribs) {
            const uint32_t bit = UINT32_C(1) << index;
            if(enabled) enabledVertexAttribMask |= bit;
            else enabledVertexAttribMask &= ~bit;
        } else {
            if(enabled) extraEnabledVertexAttribs.insert(index);
            else extraEnabledVertexAttribs.erase(index);
        }
    }

    bool IsVertexAttribEnabled(GLuint index) const {
        if(index < kFastVertexAttribs) {
            return (enabledVertexAttribMask & (UINT32_C(1) << index)) != 0;
        }
        return extraEnabledVertexAttribs.count(index) != 0;
    }

    void SetVertexAttribDivisor(GLuint index, GLuint divisor) {
        if(index < kFastVertexAttribs) {
            fastVertexAttribDivisors[index] = divisor;
            if(validVertexAttribMask & (UINT32_C(1) << index)) {
                fastVertexAttribs[index].divisor = divisor;
            }
        } else {
            if(divisor) extraVertexAttribDivisors[index] = divisor;
            else extraVertexAttribDivisors.erase(index);
            auto descriptor = extraVertexAttribs.find(index);
            if(descriptor != extraVertexAttribs.end()) {
                descriptor->second.divisor = divisor;
            }
        }
    }

    void SetVertexAttribPointer(GLuint index,
                                const ClientArrayDescriptor *descriptor) {
        if(index < kFastVertexAttribs) {
            const uint32_t bit = UINT32_C(1) << index;
            if(descriptor) {
                ClientArrayDescriptor saved = *descriptor;
                saved.divisor = fastVertexAttribDivisors[index];
                fastVertexAttribs[index] = saved;
                if(saved.valid) validVertexAttribMask |= bit;
                else validVertexAttribMask &= ~bit;
            } else {
                fastVertexAttribs[index] = ClientArrayDescriptor{};
                validVertexAttribMask &= ~bit;
            }
        } else {
            if(descriptor) {
                ClientArrayDescriptor saved = *descriptor;
                auto divisor = extraVertexAttribDivisors.find(index);
                if(divisor != extraVertexAttribDivisors.end()) {
                    saved.divisor = divisor->second;
                }
                extraVertexAttribs[index] = saved;
            } else {
                extraVertexAttribs.erase(index);
            }
        }
    }

    const ClientArrayDescriptor *FindVertexAttrib(GLuint index) const {
        if(index < kFastVertexAttribs) {
            if(validVertexAttribMask & (UINT32_C(1) << index)) {
                return &fastVertexAttribs[index];
            }
            return nullptr;
        }
        auto it = extraVertexAttribs.find(index);
        return it != extraVertexAttribs.end() ? &it->second : nullptr;
    }

    void SetTexCoordEnabled(GLenum texture, bool enabled) {
        if(texture >= GL_TEXTURE0 &&
           texture < GL_TEXTURE0 + kFastTexCoords) {
            const uint8_t bit = static_cast<uint8_t>(1u << (texture - GL_TEXTURE0));
            if(enabled) enabledTexCoordMask |= bit;
            else enabledTexCoordMask &= ~bit;
        } else {
            if(enabled) extraEnabledTexCoords.insert(texture);
            else extraEnabledTexCoords.erase(texture);
        }
    }

    void SetTexCoordPointer(GLenum texture,
                            const ClientArrayDescriptor *descriptor) {
        if(texture >= GL_TEXTURE0 &&
           texture < GL_TEXTURE0 + kFastTexCoords) {
            const size_t unit = static_cast<size_t>(texture - GL_TEXTURE0);
            const uint8_t bit = static_cast<uint8_t>(1u << unit);
            if(descriptor) {
                ClientArrayDescriptor saved = *descriptor;
                saved.index = texture;
                fastTexCoords[unit] = saved;
                if(saved.valid) validTexCoordMask |= bit;
                else validTexCoordMask &= ~bit;
            } else {
                fastTexCoords[unit] = ClientArrayDescriptor{};
                validTexCoordMask &= ~bit;
            }
        } else {
            if(descriptor) {
                ClientArrayDescriptor saved = *descriptor;
                saved.index = texture;
                extraTexCoords[texture] = saved;
            } else {
                extraTexCoords.erase(texture);
            }
        }
    }

    const ClientArrayDescriptor *FindTexCoord(GLenum texture) const {
        if(texture >= GL_TEXTURE0 &&
           texture < GL_TEXTURE0 + kFastTexCoords) {
            const size_t unit = static_cast<size_t>(texture - GL_TEXTURE0);
            if(validTexCoordMask & static_cast<uint8_t>(1u << unit)) {
                return &fastTexCoords[unit];
            }
            return nullptr;
        }
        auto it = extraTexCoords.find(texture);
        return it != extraTexCoords.end() ? &it->second : nullptr;
    }

    bool HasAnyEnabledValid() const {
        if((enabledVertexAttribMask & validVertexAttribMask) != 0) return true;
        if((enabledTexCoordMask & validTexCoordMask) != 0) return true;
        if((vertexEnabled && vertex.valid) ||
           (colorEnabled && color.valid) ||
           (normalEnabled && normal.valid) ||
           (pointSizeEnabled && pointSize.valid) ||
           (matrixIndexEnabled && matrixIndex.valid) ||
           (weightEnabled && weight.valid)) {
            return true;
        }
        if(__builtin_expect(!extraEnabledVertexAttribs.empty(), 0)) {
            for(GLuint index : extraEnabledVertexAttribs) {
                auto it = extraVertexAttribs.find(index);
                if(it != extraVertexAttribs.end() && it->second.valid)
                    return true;
            }
        }
        if(__builtin_expect(!extraEnabledTexCoords.empty(), 0)) {
            for(GLenum texture : extraEnabledTexCoords) {
                auto it = extraTexCoords.find(texture);
                if(it != extraTexCoords.end() && it->second.valid)
                    return true;
            }
        }
        return false;
    }

    void CollectEnabled(ClientArrayList &out) const {
        out.Clear();
        uint32_t attribMask = enabledVertexAttribMask & validVertexAttribMask;
        while(attribMask) {
            const unsigned index = static_cast<unsigned>(__builtin_ctz(attribMask));
            attribMask &= attribMask - 1;
            out.Push(fastVertexAttribs[index]);
        }
        if(__builtin_expect(!extraEnabledVertexAttribs.empty(), 0)) {
            for(GLuint index : extraEnabledVertexAttribs) {
                auto descriptor = extraVertexAttribs.find(index);
                if(descriptor != extraVertexAttribs.end() &&
                   descriptor->second.valid) {
                    out.Push(descriptor->second);
                }
            }
        }
        if(vertexEnabled && vertex.valid) out.Push(vertex);
        if(colorEnabled && color.valid) out.Push(color);
        uint32_t texMask = enabledTexCoordMask & validTexCoordMask;
        while(texMask) {
            const unsigned unit = static_cast<unsigned>(__builtin_ctz(texMask));
            texMask &= texMask - 1;
            out.Push(fastTexCoords[unit]);
        }
        if(__builtin_expect(!extraEnabledTexCoords.empty(), 0)) {
            for(GLenum texture : extraEnabledTexCoords) {
                auto descriptor = extraTexCoords.find(texture);
                if(descriptor != extraTexCoords.end() &&
                   descriptor->second.valid) {
                    out.Push(descriptor->second);
                }
            }
        }
        if(normalEnabled && normal.valid) out.Push(normal);
        if(pointSizeEnabled && pointSize.valid) out.Push(pointSize);
        if(matrixIndexEnabled && matrixIndex.valid) out.Push(matrixIndex);
        if(weightEnabled && weight.valid) out.Push(weight);
    }
};

} // namespace

struct LC32ClientArrayContextState {
    LC32ClientArrayContextState() = default;
    LC32ClientArrayContextState(const LC32ClientArrayContextState &) = delete;
    LC32ClientArrayContextState &operator=(
        const LC32ClientArrayContextState &) = delete;

    std::mutex mutex;
    VertexArrayClientState defaultVertexArray;
    std::unordered_map<GLuint, VertexArrayClientState> namedVertexArrays;
    GLuint currentVertexArray = 0;
    VertexArrayClientState *currentVao = &defaultVertexArray;
    GLenum clientActiveTexture = GL_TEXTURE0;
};

namespace {

static const void *clientArrayStateLifetimeKey =
    &clientArrayStateLifetimeKey;
static const void *auxiliarySharegroupStateLifetimeKey =
    &auxiliarySharegroupStateLifetimeKey;
std::mutex auxiliarySharegroupLifetimeMutex;

void ForgetDetachedVertexAttribs(uintptr_t context, GLsizei count,
                                 const GLuint *vertexArrays);

uintptr_t SharegroupKeyForSharegroup(EAGLSharegroup *sharegroup) {
    const uintptr_t sharegroupKey = reinterpret_cast<uintptr_t>(
        (__bridge void *)sharegroup);
    if(sharegroup) {
        std::lock_guard<std::mutex> lock(auxiliarySharegroupLifetimeMutex);
        if(!objc_getAssociatedObject(
                sharegroup, auxiliarySharegroupStateLifetimeKey)) {
            LC32EAGLSharegroupStateLifetime *lifetime =
                [LC32EAGLSharegroupStateLifetime new];
            lifetime->_sharegroupKey = sharegroupKey;
            objc_setAssociatedObject(sharegroup,
                auxiliarySharegroupStateLifetimeKey, lifetime,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [lifetime release];
        }
    }
    return sharegroupKey;
}

LC32EAGLContextStateLifetime *ContextStateLifetimeForContext(
        EAGLContext *context) {
    if(!context) return nil;
    LC32EAGLContextStateLifetime *lifetime = objc_getAssociatedObject(
        context, clientArrayStateLifetimeKey);
    if(!lifetime) {
        static std::mutex lifetimeInstallMutex;
        std::lock_guard<std::mutex> lock(lifetimeInstallMutex);
        lifetime = objc_getAssociatedObject(
            context, clientArrayStateLifetimeKey);
        if(!lifetime) {
            lifetime = [LC32EAGLContextStateLifetime new];
            lifetime->_contextKey =
                reinterpret_cast<uintptr_t>((__bridge void *)context);
            lifetime->_sharegroupKey =
                SharegroupKeyForSharegroup(context.sharegroup);
            lifetime->_api = context.API;
            lifetime->_clientArrays = new LC32ClientArrayContextState();
            // Installed at most once under lifetimeInstallMutex and never
            // replaced or removed until context deallocs, so NONATOMIC is safe
            // while avoiding per-call retain+autorelease in objc_getAssociatedObject.
            objc_setAssociatedObject(context, clientArrayStateLifetimeKey,
                lifetime, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [lifetime release];
        }
    }
    return lifetime;
}

LC32ClientArrayContextState &ClientArrayStateForLifetime(
        LC32EAGLContextStateLifetime *lifetime) {
    if(__builtin_expect(lifetime != nil && lifetime->_clientArrays != nullptr, 1)) {
        return *lifetime->_clientArrays;
    }
    static LC32ClientArrayContextState *nilState =
        new LC32ClientArrayContextState();
    return *nilState;
}

LC32ClientArrayContextState &CurrentClientArrayState() {
    return ClientArrayStateForLifetime(
        ContextStateLifetimeForContext(EAGLContext.currentContext));
}

uintptr_t CurrentGLContextKey() {
    EAGLContext *context = EAGLContext.currentContext;
    (void)ContextStateLifetimeForContext(context);
    return reinterpret_cast<uintptr_t>((__bridge void *)context);
}

bool CurrentContextIsES3() {
    LC32EAGLContextStateLifetime *lifetime =
        ContextStateLifetimeForContext(EAGLContext.currentContext);
    return lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES3;
}

bool CurrentContextIsES1() {
    LC32EAGLContextStateLifetime *lifetime =
        ContextStateLifetimeForContext(EAGLContext.currentContext);
    return lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES1;
}

static const void *drawableRenderbuffersKey = &drawableRenderbuffersKey;

// The sharegroup owns names; weak values do not keep layers (or their views)
// alive. Callers serialize access with the sharegroup's Objective-C lock.
NSMapTable<NSNumber *, CAEAGLLayer *> *DrawableRenderbuffers(
        EAGLSharegroup *sharegroup, bool create = false) {
    NSMapTable *buffers = objc_getAssociatedObject(
        sharegroup, drawableRenderbuffersKey);
    if(!buffers && create) {
        buffers = [NSMapTable strongToWeakObjectsMapTable];
        objc_setAssociatedObject(sharegroup, drawableRenderbuffersKey,
            buffers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return buffers;
}

void ForgetDrawableRenderbuffers(GLsizei count, const GLuint *names) {
    EAGLSharegroup *sharegroup = EAGLContext.currentContext.sharegroup;
    @synchronized(sharegroup) {
        NSMapTable *buffers = DrawableRenderbuffers(sharegroup);
        for(GLsizei index = 0; index < count; ++index)
            [buffers removeObjectForKey:@(names[index])];
    }
}

void ForgetBoundDrawableRenderbuffer(GLenum target) {
    if(target != GL_RENDERBUFFER) return;
    GLint buffer = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &buffer);
    const GLuint name = buffer;
    ForgetDrawableRenderbuffers(1, &name);
}

void BindDrawableRenderbuffer(GLuint buffer) {
    if(CurrentContextIsES1()) glBindRenderbufferOES(GL_RENDERBUFFER_OES, buffer);
    else glBindRenderbuffer(GL_RENDERBUFFER, buffer);
}

BOOL ReconcileDrawableStorage(EAGLContext *context, NSUInteger target,
        id<EAGLDrawable> drawable, CAEAGLLayer *layer, BOOL result) {
    // Only guest-owned contexts have their GL object lifetimes tracked below.
    // Never change another current context's binding on a failed EAGL call.
    if(target != GL_RENDERBUFFER || context != EAGLContext.currentContext ||
            !context.guest_selfOrNull) return result;
    GLint binding = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &binding);
    if(!binding) return result;
    const GLuint buffer = binding;
    EAGLSharegroup *sharegroup = context.sharegroup;
    @synchronized(sharegroup) {
        NSMapTable<NSNumber *, CAEAGLLayer *> *buffers =
            DrawableRenderbuffers(sharegroup, result && layer);
        GLuint previous = 0;
        if(layer) {
            for(NSNumber *name in buffers) {
                if(name.unsignedIntValue != buffer &&
                        [buffers objectForKey:name] == layer) {
                    previous = name.unsignedIntValue;
                    break;
                }
            }
        }
        NSString *format = layer.drawableProperties[kEAGLDrawablePropertyColorFormat];
        if(!result && layer && (!format ||
                [format isEqual:kEAGLColorFormatRGBA8] ||
                [format isEqual:kEAGLColorFormatRGB565])) {
            if(previous && (CurrentContextIsES1()
                    ? glIsRenderbufferOES(previous) : glIsRenderbuffer(previous))) {
                // Old engines can allocate a fresh buffer on every layout,
                // leaving the layer attached to its predecessor. Release only
                // that known attachment, not the object or the framebuffer.
                BOOL released = NO;
                BindDrawableRenderbuffer(previous);
                @try {
                    released = [context lc32_renderbufferStorage:target
                                                   fromDrawable:nil];
                } @finally {
                    BindDrawableRenderbuffer(buffer);
                }
                if(released) {
                    [buffers removeObjectForKey:@(previous)];
                    result = [context lc32_renderbufferStorage:target
                                                 fromDrawable:drawable];
                }
            }
        }
        static const bool logDrawables = [] {
            const char *value = getenv("LC32_DRAWABLE_LOG");
            return value && value[0] == '1';
        }();
        if(logDrawables && layer) {
            const CGRect bounds = layer.bounds;
            fprintf(stderr, "LC32: drawable %.0fx%.0f pt x%.2f -> %s\n",
                bounds.size.width, bounds.size.height, layer.contentsScale,
                result ? "ok" : "failed");
        }
        if(result) {
            // Also retire the old record when native EAGL accepted the
            // replacement directly, without needing our release/retry.
            if(previous) [buffers removeObjectForKey:@(previous)];
            [buffers removeObjectForKey:@(buffer)];
            if(layer) [buffers setObject:layer forKey:@(buffer)];
        }
    }
    return result;
}

uintptr_t CurrentGLSharegroupKey() {
    LC32EAGLContextStateLifetime *lifetime =
        ContextStateLifetimeForContext(EAGLContext.currentContext);
    return lifetime ? lifetime->_sharegroupKey : 0;
}

struct SyncSlot {
    GLsync sync = nullptr;
    uintptr_t sharegroupKey = 0;
    uint16_t generation = 0;
};

std::mutex syncStateMutex;
std::vector<SyncSlot> syncSlots;

uint32_t PublishSync(GLsync sync) {
    if(!sync) return 0;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    size_t index = 0;
    for(; index < syncSlots.size(); ++index) {
        if(!syncSlots[index].sync) break;
    }
    if(index == UINT16_MAX) return 0;
    if(index == syncSlots.size()) {
        try {
            syncSlots.push_back({});
        } catch(const std::bad_alloc &) {
            return 0;
        }
    }
    SyncSlot &slot = syncSlots[index];
    slot.generation = static_cast<uint16_t>(slot.generation + 1);
    if(!slot.generation) slot.generation = 1;
    slot.sync = sync;
    slot.sharegroupKey = sharegroupKey;
    return (static_cast<uint32_t>(slot.generation) << 16) |
        static_cast<uint32_t>(index + 1);
}

GLsync LookupSync(uint32_t token) {
    const uint32_t encodedIndex = token & UINT16_MAX;
    const uint16_t generation = static_cast<uint16_t>(token >> 16);
    if(!encodedIndex || !generation) return nullptr;
    const size_t index = encodedIndex - 1;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    if(index >= syncSlots.size()) return nullptr;
    const SyncSlot &slot = syncSlots[index];
    return slot.sync && slot.generation == generation &&
        slot.sharegroupKey == sharegroupKey ? slot.sync : nullptr;
}

GLsync TakeSync(uint32_t token) {
    const uint32_t encodedIndex = token & UINT16_MAX;
    const uint16_t generation = static_cast<uint16_t>(token >> 16);
    if(!encodedIndex || !generation) return nullptr;
    const size_t index = encodedIndex - 1;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    if(index >= syncSlots.size()) return nullptr;
    SyncSlot &slot = syncSlots[index];
    if(!slot.sync || slot.generation != generation ||
       slot.sharegroupKey != sharegroupKey) return nullptr;
    GLsync sync = slot.sync;
    slot.sync = nullptr;
    slot.sharegroupKey = 0;
    return sync;
}

bool NativeSyncObjectName(uint32_t token, GLuint &object) {
    GLsync sync = LookupSync(token);
    if(!sync) return false;
    object = static_cast<GLuint>(reinterpret_cast<uintptr_t>(sync));
    return true;
}

struct MappedBufferEntry {
    uintptr_t sharegroupKey = 0;
    GLenum target = 0;
    GLuint buffer = 0;
    GLvoid *nativePointer = nullptr;
    uint32_t guestPointer = 0;
    size_t length = 0;
    bool writable = false;
    bool flushExplicit = false;
    /* The upload becomes the buffer's CPU copy; see DispatchMapBuffer. */
    bool keepsContents = false;
};

std::mutex mappedBufferMutex;
std::vector<MappedBufferEntry> mappedBuffers;
std::mutex deferredGuestFreeMutex;
std::vector<uint32_t> deferredGuestFrees;

/*
 * Set while a GL call runs inline inside the guest JIT's SVC callback (no
 * halt/re-entry). Guest code cannot run there, so releasing a mapping's
 * guest allocation (guest_free) is deferred to the next ordinary call.
 */
thread_local bool dispatchingInline = false;
std::atomic<size_t> deferredGuestFreeCount{0};

void ReleaseGuestMappingPointer(uint32_t guestPointer) {
    if(!guestPointer) return;
    if(Dynarmic_guest_thread_is_registered() && !dispatchingInline) {
        guest_free(guestPointer);
        return;
    }
    try {
        std::lock_guard<std::mutex> lock(deferredGuestFreeMutex);
        deferredGuestFrees.push_back(guestPointer);
        deferredGuestFreeCount.store(deferredGuestFrees.size());
    } catch(const std::bad_alloc &) {
        // The guest allocation cannot safely be released from this thread.
    }
}

void DrainDeferredGuestMappingFrees() {
    if(!Dynarmic_guest_thread_is_registered() || dispatchingInline) return;
    for(;;) {
        uint32_t guestPointer = 0;
        {
            std::lock_guard<std::mutex> lock(deferredGuestFreeMutex);
            if(deferredGuestFrees.empty()) return;
            guestPointer = deferredGuestFrees.back();
            deferredGuestFrees.pop_back();
            deferredGuestFreeCount.store(deferredGuestFrees.size());
        }
        guest_free(guestPointer);
    }
}

GLenum BufferBindingPname(GLenum target) {
    switch(target) {
        case GL_ARRAY_BUFFER: return GL_ARRAY_BUFFER_BINDING;
        case GL_ELEMENT_ARRAY_BUFFER: return GL_ELEMENT_ARRAY_BUFFER_BINDING;
#ifdef GL_COPY_READ_BUFFER
        case GL_COPY_READ_BUFFER: return GL_COPY_READ_BUFFER_BINDING;
        case GL_COPY_WRITE_BUFFER: return GL_COPY_WRITE_BUFFER_BINDING;
        case GL_PIXEL_PACK_BUFFER: return GL_PIXEL_PACK_BUFFER_BINDING;
        case GL_PIXEL_UNPACK_BUFFER: return GL_PIXEL_UNPACK_BUFFER_BINDING;
        case GL_TRANSFORM_FEEDBACK_BUFFER:
            return GL_TRANSFORM_FEEDBACK_BUFFER_BINDING;
        case GL_UNIFORM_BUFFER: return GL_UNIFORM_BUFFER_BINDING;
#endif
        default: return 0;
    }
}

bool BoundBuffer(GLenum target, GLuint &buffer) {
    const GLenum bindingPname = BufferBindingPname(target);
    if(!bindingPname) return false;
    GLint value = 0;
    glGetIntegerv(bindingPname, &value);
    buffer = static_cast<GLuint>(value);
    return buffer != 0;
}

std::vector<MappedBufferEntry>::iterator FindMappedBufferLocked(
        uintptr_t sharegroupKey, GLenum target, GLuint buffer) {
    (void)target;
    return std::find_if(mappedBuffers.begin(), mappedBuffers.end(),
        [=](const MappedBufferEntry &entry) {
            return entry.sharegroupKey == sharegroupKey &&
                entry.buffer == buffer;
        });
}

uint32_t RetireMappedBufferLocked(uintptr_t sharegroupKey, GLuint buffer) {
    auto mapped = FindMappedBufferLocked(sharegroupKey, 0, buffer);
    if(mapped == mappedBuffers.end()) return 0;
    const uint32_t guestPointer = mapped->guestPointer;
    mappedBuffers.erase(mapped);
    return guestPointer;
}

void ForgetSharegroupElementRanges(uintptr_t sharegroupKey);

/*
 * Non-power-of-two textures with a repeating wrap mode.
 *
 * OpenGL ES 1/2 without GL_OES_texture_npot only allow NPOT textures with
 * GL_CLAMP_TO_EDGE; with GL_REPEAT the texture is incomplete and samples
 * black. Legacy engines size render targets from the screen scale (9mm:
 * scale x 1024, so 3072 at 3x where every device of its time gave 1024 or
 * 2048) and leave the wrap mode on repeat, which blacks out every post
 * effect. Such a texture can only be sampled inside [0, 1] anyway, so give
 * the host clamp-to-edge and remember what the guest asked for in case the
 * texture is redefined with power-of-two sizes.
 */
struct NpotTextureWrap {
    GLint wanted[2] = {0, 0}; // guest's repeating mode for S/T, 0 if none
};
std::mutex npotTextureMutex;
std::unordered_map<uintptr_t, std::unordered_map<GLuint, NpotTextureWrap>>
    npotTextures;
std::atomic<size_t> npotTextureCount{0};

bool HostClampsNpotTextures() {
    EAGLContext *context = EAGLContext.currentContext;
    if(!context || context.API == kEAGLRenderingAPIOpenGLES3) return false;
    static std::atomic<int> cached[2] = {{-1}, {-1}};
    std::atomic<int> &slot =
        cached[context.API == kEAGLRenderingAPIOpenGLES1 ? 0 : 1];
    int value = slot.load(std::memory_order_relaxed);
    if(value < 0) {
        const char *extensions =
            reinterpret_cast<const char *>(glGetString(GL_EXTENSIONS));
        const bool fullNpot = extensions &&
            (strstr(extensions, "GL_OES_texture_npot") ||
             strstr(extensions, "GL_ARB_texture_non_power_of_two"));
        value = fullNpot ? 0 : 1;
        slot.store(value, std::memory_order_relaxed);
    }
    return value == 1;
}

bool IsRepeatingWrap(GLint mode) {
    return mode == GL_REPEAT || mode == GL_MIRRORED_REPEAT;
}

void LogNpotClampOnce(GLsizei width, GLsizei height) {
    static std::once_flag logged;
    std::call_once(logged, [=] {
        fprintf(stderr, "LC32GL: repeat wrap on a non-power-of-two texture "
            "(%dx%d); using clamp-to-edge\n", width, height);
    });
}

/* Call after level 0 of the bound GL_TEXTURE_2D has been (re)defined. */
void NoteTexture2DSize(GLenum target, GLint level, GLsizei width,
                       GLsizei height) {
    if(target != GL_TEXTURE_2D || level != 0) return;
    const bool npot = width > 0 && height > 0 &&
        ((width & (width - 1)) || (height & (height - 1)));
    if(!npot && !npotTextureCount.load(std::memory_order_relaxed)) return;
    if(!HostClampsNpotTextures()) return;
    GLint texture = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
    if(!texture) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    static const GLenum names[2] = {GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T};
    std::lock_guard<std::mutex> lock(npotTextureMutex);
    auto &textures = npotTextures[sharegroupKey];
    auto found = textures.find(static_cast<GLuint>(texture));
    if(!npot) {
        if(found == textures.end()) return;
        for(int axis = 0; axis < 2; ++axis) {
            if(found->second.wanted[axis])
                glTexParameteri(GL_TEXTURE_2D, names[axis],
                    found->second.wanted[axis]);
        }
        textures.erase(found);
        npotTextureCount.fetch_sub(1, std::memory_order_relaxed);
        return;
    }
    if(found == textures.end()) {
        found = textures.emplace(static_cast<GLuint>(texture),
            NpotTextureWrap{}).first;
        npotTextureCount.fetch_add(1, std::memory_order_relaxed);
        for(int axis = 0; axis < 2; ++axis) {
            GLint mode = 0;
            glGetTexParameteriv(GL_TEXTURE_2D, names[axis], &mode);
            if(!IsRepeatingWrap(mode)) continue;
            found->second.wanted[axis] = mode;
            glTexParameteri(GL_TEXTURE_2D, names[axis], GL_CLAMP_TO_EDGE);
            LogNpotClampOnce(width, height);
        }
    }
}

/* The wrap mode to hand the host for a guest glTexParameter call. */
GLint HostTextureWrap(GLenum target, GLenum name, GLint mode) {
    if(target != GL_TEXTURE_2D ||
       (name != GL_TEXTURE_WRAP_S && name != GL_TEXTURE_WRAP_T) ||
       !npotTextureCount.load(std::memory_order_relaxed)) return mode;
    GLint texture = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(npotTextureMutex);
    auto textures = npotTextures.find(sharegroupKey);
    if(textures == npotTextures.end()) return mode;
    auto found = textures->second.find(static_cast<GLuint>(texture));
    if(found == textures->second.end()) return mode;
    const bool repeating = IsRepeatingWrap(mode);
    found->second.wanted[name == GL_TEXTURE_WRAP_S ? 0 : 1] =
        repeating ? mode : 0;
    if(!repeating) return mode;
    LogNpotClampOnce(0, 0);
    return GL_CLAMP_TO_EDGE;
}

void ForgetNpotTextures(uintptr_t sharegroupKey, GLsizei count,
                        const GLuint *names) {
    if(!npotTextureCount.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lock(npotTextureMutex);
    auto textures = npotTextures.find(sharegroupKey);
    if(textures == npotTextures.end()) return;
    if(!names) {
        npotTextureCount.fetch_sub(textures->second.size(),
            std::memory_order_relaxed);
        npotTextures.erase(textures);
        return;
    }
    for(GLsizei index = 0; index < count; ++index) {
        if(textures->second.erase(names[index]))
            npotTextureCount.fetch_sub(1, std::memory_order_relaxed);
    }
}

void RemoveAuxiliarySharegroupState(uintptr_t sharegroupKey) {
    ForgetSharegroupElementRanges(sharegroupKey);
    ForgetNpotTextures(sharegroupKey, 0, nullptr);
    for(;;) {
        uint32_t guestPointer = 0;
        {
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            auto mapped = std::find_if(mappedBuffers.begin(),
                mappedBuffers.end(), [=](const MappedBufferEntry &entry) {
                    return entry.sharegroupKey == sharegroupKey;
                });
            if(mapped == mappedBuffers.end()) break;
            guestPointer = mapped->guestPointer;
            mappedBuffers.erase(mapped);
        }
        ReleaseGuestMappingPointer(guestPointer);
    }
    {
        std::lock_guard<std::mutex> lock(syncStateMutex);
        for(SyncSlot &slot : syncSlots) {
            if(slot.sharegroupKey == sharegroupKey) {
                slot.sync = nullptr;
                slot.sharegroupKey = 0;
            }
        }
    }
}

void SetCurrentVertexArray(GLuint vertexArray) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    context.currentVertexArray = vertexArray;
    context.currentVao = vertexArray
        ? &context.namedVertexArrays[vertexArray]
        : &context.defaultVertexArray;
}

void ForgetVertexArrayStates(GLsizei count, const GLuint *vertexArrays) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    for(GLsizei i = 0; i < count; ++i) {
        const GLuint vertexArray = vertexArrays[i];
        if(!vertexArray) continue;
        if(context.currentVertexArray == vertexArray) {
            context.currentVertexArray = 0;
            context.currentVao = &context.defaultVertexArray;
        }
        context.namedVertexArrays.erase(vertexArray);
    }
}

void SetVertexAttribArrayEnabled(GLuint index, bool enabled) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    context.currentVao->SetVertexAttribEnabled(index, enabled);
}

void SetVertexAttribDivisor(GLuint index, GLuint divisor) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    context.currentVao->SetVertexAttribDivisor(index, divisor);
}

void SetClientStateEnabled(GLenum array, bool enabled) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    auto &state = *context.currentVao;
    switch(array) {
        case GL_VERTEX_ARRAY: state.vertexEnabled = enabled; break;
        case GL_COLOR_ARRAY: state.colorEnabled = enabled; break;
        case GL_TEXTURE_COORD_ARRAY:
            state.SetTexCoordEnabled(context.clientActiveTexture, enabled);
            break;
        case GL_NORMAL_ARRAY: state.normalEnabled = enabled; break;
#ifdef GL_POINT_SIZE_ARRAY_OES
        case GL_POINT_SIZE_ARRAY_OES: state.pointSizeEnabled = enabled; break;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_OES
        case GL_MATRIX_INDEX_ARRAY_OES:
            state.matrixIndexEnabled = enabled;
            break;
        case GL_WEIGHT_ARRAY_OES: state.weightEnabled = enabled; break;
#endif
        default: break;
    }
}

void SetClientActiveTexture(GLenum texture) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    context.clientActiveTexture = texture;
}

void RememberVertexAttribPointer(const ClientArrayDescriptor *descriptor,
                                 GLuint index) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    context.currentVao->SetVertexAttribPointer(index, descriptor);
}

bool TrackedVertexAttribIsInteger(GLuint index) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    const VertexArrayClientState &vao = *context.currentVao;
    if(index < VertexArrayClientState::kFastVertexAttribs) {
        return ((vao.validVertexAttribMask & (UINT32_C(1) << index)) != 0) &&
            vao.fastVertexAttribs[index].integer;
    }
    auto found = vao.extraVertexAttribs.find(index);
    return found != vao.extraVertexAttribs.end() && found->second.valid &&
        found->second.integer;
}

void RememberClientPointer(const ClientArrayDescriptor *descriptor,
                           ClientArrayKind kind) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    auto &state = *context.currentVao;
    if(kind == ClientArrayKind::TexCoord) {
        state.SetTexCoordPointer(context.clientActiveTexture, descriptor);
        return;
    }
    ClientArrayDescriptor *destination = nullptr;
    switch(kind) {
        case ClientArrayKind::Vertex: destination = &state.vertex; break;
        case ClientArrayKind::Color: destination = &state.color; break;
        case ClientArrayKind::TexCoord: return;
        case ClientArrayKind::Normal: destination = &state.normal; break;
        case ClientArrayKind::PointSize: destination = &state.pointSize; break;
        case ClientArrayKind::MatrixIndex:
            destination = &state.matrixIndex;
            break;
        case ClientArrayKind::Weight: destination = &state.weight; break;
        case ClientArrayKind::VertexAttrib: return;
    }
    *destination = descriptor ? *descriptor : ClientArrayDescriptor{};
}

bool GuestClientPointer(GLenum pname, uint32_t &guestPointer) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    const auto &state = *context.currentVao;
    const ClientArrayDescriptor *descriptor = nullptr;
    switch(pname) {
        case GL_VERTEX_ARRAY_POINTER: descriptor = &state.vertex; break;
        case GL_NORMAL_ARRAY_POINTER: descriptor = &state.normal; break;
        case GL_COLOR_ARRAY_POINTER: descriptor = &state.color; break;
        case GL_TEXTURE_COORD_ARRAY_POINTER:
            descriptor = state.FindTexCoord(context.clientActiveTexture);
            break;
#ifdef GL_POINT_SIZE_ARRAY_POINTER_OES
        case GL_POINT_SIZE_ARRAY_POINTER_OES:
            descriptor = &state.pointSize;
            break;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_POINTER_OES
        case GL_MATRIX_INDEX_ARRAY_POINTER_OES:
            descriptor = &state.matrixIndex;
            break;
        case GL_WEIGHT_ARRAY_POINTER_OES: descriptor = &state.weight; break;
#endif
        default: break;
    }
    if(!descriptor || !descriptor->valid) return false;
    guestPointer = descriptor->guestPointer;
    return true;
}

GLenum ClientPointerBufferBinding(GLenum pname) {
    switch(pname) {
        case GL_VERTEX_ARRAY_POINTER: return GL_VERTEX_ARRAY_BUFFER_BINDING;
        case GL_NORMAL_ARRAY_POINTER: return GL_NORMAL_ARRAY_BUFFER_BINDING;
        case GL_COLOR_ARRAY_POINTER: return GL_COLOR_ARRAY_BUFFER_BINDING;
        case GL_TEXTURE_COORD_ARRAY_POINTER:
            return GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING;
#ifdef GL_POINT_SIZE_ARRAY_POINTER_OES
        case GL_POINT_SIZE_ARRAY_POINTER_OES:
            return GL_POINT_SIZE_ARRAY_BUFFER_BINDING_OES;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_POINTER_OES
        case GL_MATRIX_INDEX_ARRAY_POINTER_OES:
            return GL_MATRIX_INDEX_ARRAY_BUFFER_BINDING_OES;
        case GL_WEIGHT_ARRAY_POINTER_OES:
            return GL_WEIGHT_ARRAY_BUFFER_BINDING_OES;
#endif
        default: return 0;
    }
}

bool GuestVertexAttribPointer(GLuint index, uint32_t &guestPointer) {
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    const ClientArrayDescriptor *attribute =
        context.currentVao->FindVertexAttrib(index);
    if(!attribute) return false;
    guestPointer = attribute->guestPointer;
    return true;
}

void CollectEnabledClientArrays(LC32EAGLContextStateLifetime *lifetime,
                                ClientArrayList &out) {
    auto &context = ClientArrayStateForLifetime(lifetime);
    std::lock_guard<std::mutex> lock(context.mutex);
    if(!context.currentVao->HasAnyEnabledValid()) {
        out.Clear();
        return;
    }
    context.currentVao->CollectEnabled(out);
}

size_t ClientArrayScalarSize(GLenum type) {
    switch(type) {
        case GL_BYTE:
        case GL_UNSIGNED_BYTE: return 1;
        case GL_SHORT:
        case GL_UNSIGNED_SHORT: return 2;
        case GL_INT:
        case GL_UNSIGNED_INT:
        case GL_FIXED:
        case GL_FLOAT: return 4;
#ifdef GL_HALF_FLOAT
        case GL_HALF_FLOAT: return 2;
#endif
#ifdef GL_HALF_FLOAT_OES
        case GL_HALF_FLOAT_OES: return 2;
#endif
        default: return 0;
    }
}

bool VertexAttribIndexValid(GLuint index, bool *outIsES3 = nullptr) {
    // Cache unclamped GL_MAX_VERTEX_ATTRIBS per EAGLContext (separate from
    // MaximumTrackedVertexAttribs, which clamps to 32). A nil or ES1 context
    // has no generic vertex attributes and returns false without querying GL.
    LC32EAGLContextStateLifetime *lifetime =
        ContextStateLifetimeForContext(EAGLContext.currentContext);
    if(!lifetime) return false;
    if(lifetime->_api != kEAGLRenderingAPIOpenGLES2 &&
       lifetime->_api != kEAGLRenderingAPIOpenGLES3) {
        return false;
    }
    if(outIsES3) *outIsES3 = (lifetime->_api == kEAGLRenderingAPIOpenGLES3);
    GLint maximum = __atomic_load_n(&lifetime->_maxVertexAttribs,
                                    __ATOMIC_RELAXED);
    if(maximum <= 0) {
        glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maximum);
        if(maximum > 0)
            __atomic_store_n(&lifetime->_maxVertexAttribs, maximum,
                             __ATOMIC_RELAXED);
    }
    return maximum > 0 && index < static_cast<GLuint>(maximum);
}

bool ClientMemoryPointerAllowed(GLint arrayBufferBinding,
                                uint32_t guestPointer) {
    if(arrayBufferBinding || !guestPointer) return true;
    auto &context = CurrentClientArrayState();
    std::lock_guard<std::mutex> lock(context.mutex);
    return context.currentVertexArray == 0;
}

bool VertexAttribDescriptorValid(GLuint index, GLint size, GLenum type,
                                 GLsizei stride, bool integer) {
    bool isES3 = false;
    if(!VertexAttribIndexValid(index, &isES3) || size < 1 || size > 4 ||
       stride < 0)
        return false;
    if(integer) {
        return isES3 && (type == GL_BYTE || type == GL_UNSIGNED_BYTE ||
            type == GL_SHORT || type == GL_UNSIGNED_SHORT ||
            type == GL_INT || type == GL_UNSIGNED_INT);
    }
#ifdef GL_INT_2_10_10_10_REV
    if(type == GL_INT_2_10_10_10_REV ||
       type == GL_UNSIGNED_INT_2_10_10_10_REV) return isES3 && size == 4;
#endif
    return type == GL_BYTE || type == GL_UNSIGNED_BYTE ||
        type == GL_SHORT || type == GL_UNSIGNED_SHORT ||
        type == GL_FIXED || type == GL_FLOAT ||
        (isES3 && (type == GL_INT || type == GL_UNSIGNED_INT))
#ifdef GL_HALF_FLOAT
        || (isES3 && type == GL_HALF_FLOAT)
#endif
        /* OES_vertex_half_float. Unreal Engine 3 (BioShock) streams
         * half-float client arrays; rejected here, they went to the host
         * with a NULL pointer and GLEngine's vertex fetch read near 0. */
#ifdef GL_HALF_FLOAT_OES
        || type == GL_HALF_FLOAT_OES
#endif
        ;
}

bool FixedClientDescriptorValid(ClientArrayKind kind, GLint size,
                                GLenum type, GLsizei stride) {
    if(stride < 0) return false;
    switch(kind) {
        case ClientArrayKind::Vertex:
        case ClientArrayKind::TexCoord:
            return size >= 2 && size <= 4 &&
                (type == GL_BYTE || type == GL_SHORT || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::Color:
            return size == 4 &&
                (type == GL_UNSIGNED_BYTE || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::Normal:
            return size == 3 &&
                (type == GL_BYTE || type == GL_SHORT || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::PointSize:
            return size == 1 && (type == GL_FIXED || type == GL_FLOAT);
        case ClientArrayKind::MatrixIndex: {
            GLint maximum = 0;
            glGetIntegerv(GL_MAX_VERTEX_UNITS_OES, &maximum);
            return size >= 1 && size <= maximum && type == GL_UNSIGNED_BYTE;
        }
        case ClientArrayKind::Weight: {
            GLint maximum = 0;
            glGetIntegerv(GL_MAX_VERTEX_UNITS_OES, &maximum);
            return size >= 1 && size <= maximum &&
                (type == GL_FIXED || type == GL_FLOAT);
        }
        case ClientArrayKind::VertexAttrib:
            return false;
    }
}

bool ClientArrayByteCount(const ClientArrayDescriptor &descriptor,
                          size_t maximumIndex, size_t &byteCount) {
    size_t elementSize = 0;
#ifdef GL_INT_2_10_10_10_REV
    if(descriptor.type == GL_INT_2_10_10_10_REV ||
       descriptor.type == GL_UNSIGNED_INT_2_10_10_10_REV) {
        if(descriptor.size != 4) {
            SetBridgeError(GL_INVALID_VALUE);
            return false;
        }
        elementSize = 4;
    }
#endif
    const size_t scalarSize = ClientArrayScalarSize(descriptor.type);
    const bool widePaletteArray =
        descriptor.kind == ClientArrayKind::MatrixIndex ||
        descriptor.kind == ClientArrayKind::Weight;
    if((!scalarSize && !elementSize) || descriptor.size <= 0 ||
       (!widePaletteArray && descriptor.size > 4) || descriptor.stride < 0) {
        SetBridgeError(!scalarSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
        return false;
    }

    if(!elementSize &&
       !CheckedByteCount(static_cast<size_t>(descriptor.size), scalarSize,
                         elementSize)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    const size_t stride = descriptor.stride
        ? static_cast<size_t>(descriptor.stride) : elementSize;
    if(maximumIndex > (kMaximumTransfer - elementSize) / stride) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    byteCount = maximumIndex * stride + elementSize;
    return true;
}

struct ResolvedClientArray {
    const ClientArrayDescriptor *descriptor;
    const void *pointer;
    size_t byteCount;
    bool zeroCopy;
};
static_assert(std::is_trivially_default_constructible_v<ResolvedClientArray> &&
              std::is_trivially_copyable_v<ResolvedClientArray>,
              "ResolvedClientArray must stay trivially default-constructible");

struct GLProfileSample {
    uint64_t nativeTicks = 0;
    uint64_t stagingSetupTicks = 0;
    uint64_t stagingCopyTicks = 0;
    uint64_t stagingGLStateTicks = 0;
    uint64_t stagingBytes = 0;
    uint64_t stagingCopiedBytes = 0;
    uint32_t stagingArrays = 0;
    uint32_t stagingZeroCopyArrays = 0;
    bool nativeRecorded = false;
    bool stagingRecorded = false;
};

void FilterClientArraysUsedByProgram(LC32EAGLContextStateLifetime *lifetime,
                                     ClientArrayList &descriptors,
                                     ScopedDrawStagingScratch *scratchScope = nullptr);

bool StageClientArrays(LC32EAGLContextStateLifetime *lifetime,
                       size_t maximumIndex, size_t instanceCount,
                       ScopedDrawStagingScratch &scratchScope,
                       const ClientArrayList *only = nullptr,
                       GLProfileSample *profileSample = nullptr,
                       bool *outStagedAny = nullptr) {
    const uint64_t t0 = profileSample ? mach_absolute_time() : 0;
    ClientArrayList localDescriptors;
    const ClientArrayList *descriptors = only;
    if(!descriptors) {
        CollectEnabledClientArrays(lifetime, localDescriptors);
        if(!localDescriptors.Empty()) {
            FilterClientArraysUsedByProgram(lifetime, localDescriptors,
                                            &scratchScope);
        }
        descriptors = &localDescriptors;
    }
    const size_t descriptorCount = descriptors->Size();
    const uint64_t t1 = profileSample ? mach_absolute_time() : 0;
    if(profileSample) {
        profileSample->stagingSetupTicks += t1 - t0;
    }
    if(outStagedAny) *outStagedAny = (descriptorCount != 0);
    if(descriptorCount == 0) return true;

    SmallBuffer<ResolvedClientArray, 16> resolved;
    if(!resolved.ResizeUninitialized(descriptorCount)) {
        SetBridgeError(GL_OUT_OF_MEMORY);
        return false;
    }
    ResolvedClientArray *resolvedData = resolved.Data();
    const bool allowZeroCopy =
        dispatchingInline && GLZeroCopyClientArraysEnabled();
    size_t fallbackSlot = 0;

    for(size_t i = 0; i < descriptorCount; ++i) {
        const ClientArrayDescriptor &descriptor = (*descriptors)[i];
        const size_t descriptorMaximum =
            descriptor.kind == ClientArrayKind::VertexAttrib &&
                    descriptor.divisor
                ? (instanceCount ? (instanceCount - 1) / descriptor.divisor : 0)
                : maximumIndex;
        size_t byteCount;
        if(!ClientArrayByteCount(descriptor, descriptorMaximum, byteCount))
            return false;
        if(byteCount > kMaximumTransfer ||
           !GuestRangeValid(descriptor.guestPointer, byteCount) ||
           (byteCount && !descriptor.guestPointer)) {
            SetBridgeError(GL_INVALID_VALUE);
            return false;
        }
        const void *pointer = nullptr;
        bool zeroCopy = false;
        if(allowZeroCopy && byteCount) {
            const size_t scalarSize = ClientArrayScalarSize(descriptor.type);
            const size_t baseAlign = scalarSize ? scalarSize : 4;
            if(const char *span = Dynarmic_direct_read_contiguous_span(
                    descriptor.guestPointer, byteCount)) {
                if((reinterpret_cast<uintptr_t>(span) & (baseAlign - 1)) == 0) {
                    pointer = span;
                    zeroCopy = true;
                }
            }
        }
        if(!zeroCopy) {
            DrawStagingScratch &scratch = scratchScope.Ensure();
            UninitializedByteBuffer &buf =
                scratch.ArrayBufferAt(fallbackSlot++);
            if(!ReadGuestBytesUninitialized(descriptor.guestPointer, byteCount,
                                            buf, scratch.hasOversized)) {
                return false;
            }
            pointer = buf.Data();
        }
        resolvedData[i] = {&descriptor, pointer, byteCount, zeroCopy};
    }

    const uint64_t t2 = profileSample ? mach_absolute_time() : 0;

    GLint savedBinding = 0;
    GLint savedClientActiveTexture = GL_TEXTURE0;
    bool changedClientActiveTexture = false;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &savedBinding);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    for(size_t i = 0; i < descriptorCount; ++i) {
        const ClientArrayDescriptor &descriptor = *resolvedData[i].descriptor;
        const GLvoid *pointer = resolvedData[i].pointer;
        switch(descriptor.kind) {
            case ClientArrayKind::VertexAttrib:
                if(descriptor.integer) {
                    glVertexAttribIPointer(descriptor.index, descriptor.size,
                        descriptor.type, descriptor.stride, pointer);
                } else {
                    glVertexAttribPointer(descriptor.index, descriptor.size,
                        descriptor.type, descriptor.normalized,
                        descriptor.stride, pointer);
                }
                break;
            case ClientArrayKind::Vertex:
                glVertexPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Color:
                glColorPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::TexCoord:
                if(!changedClientActiveTexture) {
                    glGetIntegerv(GL_CLIENT_ACTIVE_TEXTURE,
                                  &savedClientActiveTexture);
                    changedClientActiveTexture = true;
                }
                glClientActiveTexture(descriptor.index);
                glTexCoordPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Normal:
                glNormalPointer(descriptor.type, descriptor.stride, pointer);
                break;
            case ClientArrayKind::PointSize:
                glPointSizePointerOES(descriptor.type, descriptor.stride,
                    pointer);
                break;
            case ClientArrayKind::MatrixIndex:
                glMatrixIndexPointerOES(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Weight:
                glWeightPointerOES(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
        }
    }
    if(changedClientActiveTexture)
        glClientActiveTexture(savedClientActiveTexture);
    glBindBuffer(GL_ARRAY_BUFFER, static_cast<GLuint>(savedBinding));
    if(profileSample) {
        const uint64_t t3 = mach_absolute_time();
        uint64_t stagedBytes = 0;
        uint64_t copiedBytes = 0;
        uint32_t zeroCopyCount = 0;
        for(size_t i = 0; i < descriptorCount; ++i) {
            stagedBytes += resolvedData[i].byteCount;
            if(resolvedData[i].zeroCopy) {
                zeroCopyCount++;
            } else {
                copiedBytes += resolvedData[i].byteCount;
            }
        }
        profileSample->stagingCopyTicks += t2 - t1;
        profileSample->stagingGLStateTicks += t3 - t2;
        profileSample->stagingBytes += stagedBytes;
        profileSample->stagingCopiedBytes += copiedBytes;
        profileSample->stagingArrays += static_cast<uint32_t>(descriptorCount);
        profileSample->stagingZeroCopyArrays += zeroCopyCount;
        profileSample->stagingRecorded = true;
    }
    return true;
}

bool StageClientArrays(LC32EAGLContextStateLifetime *lifetime,
                       size_t maximumIndex,
                       ScopedDrawStagingScratch &scratchScope,
                       GLProfileSample *profileSample = nullptr) {
    return StageClientArrays(lifetime, maximumIndex, 1, scratchScope, nullptr,
                             profileSample);
}

template<typename IndexT>
void ScanMaximumIndex(const uint8_t *data, size_t count, bool restartEnabled,
                      size_t &maximumIndex, bool &hasIndex) {
    if(!count) return;
    if(!restartEnabled) {
        IndexT maxVal = 0;
        for(size_t i = 0; i < count; ++i) {
            IndexT v;
            memcpy(&v, data + i * sizeof(IndexT), sizeof(IndexT));
            if(v > maxVal) maxVal = v;
        }
        hasIndex = true;
        maximumIndex = static_cast<size_t>(maxVal);
        return;
    }
    constexpr IndexT restartIndex = std::numeric_limits<IndexT>::max();
    IndexT maxVal = 0;
    bool found = false;
    for(size_t i = 0; i < count; ++i) {
        IndexT v;
        memcpy(&v, data + i * sizeof(IndexT), sizeof(IndexT));
        if(v == restartIndex) continue;
        if(!found || v > maxVal) maxVal = v;
        found = true;
    }
    if(found) {
        hasIndex = true;
        maximumIndex = static_cast<size_t>(maxVal);
    }
}

bool MaximumIndex(GLenum type, const uint8_t *data, size_t byteCount,
                  bool isES3, size_t &maximumIndex, bool &hasIndex) {
    maximumIndex = 0;
    hasIndex = false;
    const size_t elementSize = IndexElementSize(type);
    if(!elementSize || (byteCount % elementSize) != 0) return false;
    if(!byteCount) return true;
    bool restartEnabled = false;
#ifdef GL_PRIMITIVE_RESTART_FIXED_INDEX
    if(isES3) {
        restartEnabled = glIsEnabled(GL_PRIMITIVE_RESTART_FIXED_INDEX) != GL_FALSE;
    }
#else
    (void)isES3;
#endif
    const size_t count = byteCount / elementSize;
    if(elementSize == 1) {
        ScanMaximumIndex<uint8_t>(data, count, restartEnabled, maximumIndex, hasIndex);
    } else if(elementSize == 2) {
        ScanMaximumIndex<uint16_t>(data, count, restartEnabled, maximumIndex, hasIndex);
    } else {
        ScanMaximumIndex<uint32_t>(data, count, restartEnabled, maximumIndex, hasIndex);
    }
    return true;
}

/*
 * Indexed draws whose indices live in a bound element buffer while some
 * attributes still come from guest client memory. The bridge must copy the
 * client arrays up to the largest index, which only the element buffer knows,
 * so read that range back from GL. Results are cached per buffer until the
 * buffer's contents change. (Modern Combat 4 draws its vehicles and the
 * first-person weapon this way; refusing the draw left them invisible.)
 */
struct ElementRangeKey {
    GLenum type;
    uintptr_t offset;
    GLsizei count;
    bool restartEnabled;
    bool operator==(const ElementRangeKey &other) const {
        return type == other.type && offset == other.offset &&
            count == other.count && restartEnabled == other.restartEnabled;
    }
};

struct ElementRangeKeyHash {
    size_t operator()(const ElementRangeKey &key) const {
        return std::hash<uint64_t>()((static_cast<uint64_t>(key.offset) << 20) ^
            (static_cast<uint64_t>(key.count) << 2) ^ key.type ^
            (key.restartEnabled ? UINT64_C(0x9e3779b97f4a7c15) : 0));
    }
};

struct ElementRangeResult {
    size_t maximumIndex;
    bool hasIndex;
};

std::mutex elementRangeMutex;
std::unordered_map<uintptr_t, std::unordered_map<GLuint,
    std::unordered_map<ElementRangeKey, ElementRangeResult,
        ElementRangeKeyHash>>> elementRanges;
/*
 * CPU copies of buffers uploaded through GL_ELEMENT_ARRAY_BUFFER. Reading an
 * index range back from GL stalls until the GPU is done with the buffer,
 * which costs a frame's worth of time when a game rewrites its index buffers
 * every frame, so the bridge keeps the bytes it uploaded. The table also holds
 * the last contents of buffers mapped with GL_MAP_INVALIDATE_BUFFER_BIT (see
 * DispatchMapBuffer). Index scans do not use those: another context can still
 * have a deleted index buffer of the same name bound.
 */
struct BufferShadow {
    std::vector<uint8_t> bytes;
    bool scansIndices = false;
};
std::unordered_map<uintptr_t, std::unordered_map<GLuint, BufferShadow>>
    elementShadows;

struct ActiveElementScan {
    uintptr_t sharegroupKey = 0;
    GLuint buffer = 0;
    bool invalidated = false;
    ActiveElementScan *prev = nullptr;
    ActiveElementScan *next = nullptr;
};
ActiveElementScan *activeElementScansHead = nullptr;

struct ScopedActiveElementScan {
    ActiveElementScan node;
    bool registered = false;

    ScopedActiveElementScan(uintptr_t sharegroupKey, GLuint buffer) noexcept {
        node.sharegroupKey = sharegroupKey;
        node.buffer = buffer;
    }

    void RegisterLocked() noexcept {
        node.prev = nullptr;
        node.next = activeElementScansHead;
        if(activeElementScansHead) activeElementScansHead->prev = &node;
        activeElementScansHead = &node;
        registered = true;
    }

    void UnregisterLocked() noexcept {
        if(!registered) return;
        if(node.prev) node.prev->next = node.next;
        else activeElementScansHead = node.next;
        if(node.next) node.next->prev = node.prev;
        node.prev = nullptr;
        node.next = nullptr;
        registered = false;
    }

    ~ScopedActiveElementScan() {
        if(registered) {
            std::lock_guard<std::mutex> lock(elementRangeMutex);
            UnregisterLocked();
        }
    }
};

void ForgetElementRangesLocked(uintptr_t sharegroupKey, GLuint buffer,
                               bool keepShadow = false) {
    for(ActiveElementScan *scan = activeElementScansHead; scan;
        scan = scan->next) {
        if(scan->sharegroupKey == sharegroupKey && scan->buffer == buffer) {
            scan->invalidated = true;
        }
    }
    auto sharegroup = elementRanges.find(sharegroupKey);
    if(sharegroup != elementRanges.end()) sharegroup->second.erase(buffer);
    if(!keepShadow) {
        auto shadows = elementShadows.find(sharegroupKey);
        if(shadows != elementShadows.end()) shadows->second.erase(buffer);
    }
}

void ForgetElementRanges(uintptr_t sharegroupKey, GLuint buffer,
                         bool keepShadow = false) {
    std::lock_guard<std::mutex> lock(elementRangeMutex);
    ForgetElementRangesLocked(sharegroupKey, buffer, keepShadow);
}

bool BufferUsageValid(GLenum usage, EAGLRenderingAPI api) {
    switch(usage) {
        case GL_STATIC_DRAW:
        case GL_DYNAMIC_DRAW:
            return true;
        case GL_STREAM_DRAW:
            return api != kEAGLRenderingAPIOpenGLES1;
#ifdef GL_STREAM_READ
        case GL_STREAM_READ:
        case GL_STREAM_COPY:
        case GL_STATIC_READ:
        case GL_STATIC_COPY:
        case GL_DYNAMIC_READ:
        case GL_DYNAMIC_COPY:
            return api == kEAGLRenderingAPIOpenGLES3;
#endif
        default:
            return false;
    }
}

void ForgetElementRangesForTransformFeedback(uintptr_t sharegroupKey) {
#ifdef GL_TRANSFORM_FEEDBACK_BUFFER_BINDING
    if(!CurrentContextIsES3()) return;
    {
        std::lock_guard<std::mutex> lock(elementRangeMutex);
        if(elementRanges.find(sharegroupKey) == elementRanges.end() &&
           elementShadows.find(sharegroupKey) == elementShadows.end() &&
           activeElementScansHead == nullptr) {
            return;
        }
    }
    GLint maxBindings = 0;
    glGetIntegerv(GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS, &maxBindings);
    for(GLint i = 0; i < maxBindings; ++i) {
        GLint buffer = 0;
        glGetIntegeri_v(GL_TRANSFORM_FEEDBACK_BUFFER_BINDING,
            static_cast<GLuint>(i), &buffer);
        if(static_cast<GLuint>(buffer) != 0) {
            ForgetElementRanges(sharegroupKey, static_cast<GLuint>(buffer));
        }
    }
#else
    (void)sharegroupKey;
#endif
}

// glBufferData: called after a verified non-NULL GL_ELEMENT_ARRAY_BUFFER upload
// (scansIndices).
// glUnmapBufferOES: called after a whole-buffer invalidating map was uploaded.
void RecordBufferData(uintptr_t sharegroupKey, GLuint buffer,
                      std::vector<uint8_t> bytes, bool scansIndices) {
    std::lock_guard<std::mutex> lock(elementRangeMutex);
    ForgetElementRangesLocked(sharegroupKey, buffer);
    elementShadows[sharegroupKey][buffer] =
        {std::move(bytes), scansIndices};
}

// Moves a complete CPU copy out; the caller is about to rewrite the buffer.
bool TakeBufferShadow(uintptr_t sharegroupKey, GLuint buffer, size_t size,
                      std::vector<uint8_t> &bytes) {
    std::lock_guard<std::mutex> lock(elementRangeMutex);
    auto shadows = elementShadows.find(sharegroupKey);
    if(shadows == elementShadows.end()) return false;
    auto shadow = shadows->second.find(buffer);
    if(shadow == shadows->second.end() || shadow->second.bytes.size() != size)
        return false;
    bytes = std::move(shadow->second.bytes);
    ForgetElementRangesLocked(sharegroupKey, buffer);
    return true;
}

// glBufferSubData: atomically invalidate ranges and patch (or populate on full
// replacement of a NULL-allocated element buffer) the CPU shadow.
void RecordBufferSubData(uintptr_t sharegroupKey, GLuint buffer, size_t offset,
                         const std::vector<uint8_t> &bytes,
                         GLint fullElementBufferSize = -1) {
    std::lock_guard<std::mutex> lock(elementRangeMutex);
    ForgetElementRangesLocked(sharegroupKey, buffer, /*keepShadow=*/true);
    if(offset == 0 && !bytes.empty() && fullElementBufferSize >= 0 &&
       bytes.size() == static_cast<size_t>(fullElementBufferSize)) {
        elementShadows[sharegroupKey][buffer] = {bytes, true};
        return;
    }
    auto shadows = elementShadows.find(sharegroupKey);
    if(shadows != elementShadows.end()) {
        auto shadow = shadows->second.find(buffer);
        if(shadow != shadows->second.end()) {
            std::vector<uint8_t> &contents = shadow->second.bytes;
            if(offset > contents.size() ||
               bytes.size() > contents.size() - offset) {
                shadows->second.erase(shadow);
                return;
            }
            if(!bytes.empty()) {
                memcpy(contents.data() + offset, bytes.data(), bytes.size());
            }
            return;
        }
    }
}

/*
 * Attribute locations each linked program reads, so a draw does not repeat
 * the glGetActiveAttrib queries. Dropped when the program is relinked,
 * loaded from a binary or deleted.
 */
struct ProgramAttributeSet {
    uint64_t lowMask = 0;
    std::unordered_set<GLuint> high;

    void Insert(GLuint location) {
        if(location < 64) lowMask |= (UINT64_C(1) << location);
        else high.insert(location);
    }

    bool Contains(GLuint location) const {
        if(location < 64) return (lowMask & (UINT64_C(1) << location)) != 0;
        return high.count(location) != 0;
    }
};

struct ActiveProgramAttributeQuery {
    uintptr_t sharegroupKey = 0;
    GLuint program = 0;
    bool invalidated = false;
    ActiveProgramAttributeQuery *prev = nullptr;
    ActiveProgramAttributeQuery *next = nullptr;
};

std::mutex programAttributeMutex;
ActiveProgramAttributeQuery *activeProgramAttributeQueriesHead = nullptr;
std::unordered_map<uintptr_t, std::unordered_map<GLuint,
    ProgramAttributeSet>> programAttributes;

struct ScopedActiveProgramAttributeQuery {
    ActiveProgramAttributeQuery node;
    bool registered = false;

    ScopedActiveProgramAttributeQuery(uintptr_t sharegroupKey, GLuint program) {
        node.sharegroupKey = sharegroupKey;
        node.program = program;
    }

    void RegisterLocked() {
        node.invalidated = false;
        node.prev = nullptr;
        node.next = activeProgramAttributeQueriesHead;
        if(activeProgramAttributeQueriesHead) {
            activeProgramAttributeQueriesHead->prev = &node;
        }
        activeProgramAttributeQueriesHead = &node;
        registered = true;
    }

    void UnregisterLocked() {
        if(!registered) return;
        if(node.prev) node.prev->next = node.next;
        else activeProgramAttributeQueriesHead = node.next;
        if(node.next) node.next->prev = node.prev;
        node.prev = nullptr;
        node.next = nullptr;
        registered = false;
    }

    ~ScopedActiveProgramAttributeQuery() {
        if(registered) {
            std::lock_guard<std::mutex> lock(programAttributeMutex);
            UnregisterLocked();
        }
    }
};

void ForgetProgramAttributes(GLuint program) {
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(programAttributeMutex);
    for(ActiveProgramAttributeQuery *query = activeProgramAttributeQueriesHead;
        query; query = query->next) {
        if(query->sharegroupKey == sharegroupKey && query->program == program) {
            query->invalidated = true;
        }
    }
    auto sharegroup = programAttributes.find(sharegroupKey);
    if(sharegroup != programAttributes.end()) sharegroup->second.erase(program);
}

void ForgetSharegroupElementRanges(uintptr_t sharegroupKey) {
    {
        std::lock_guard<std::mutex> lock(elementRangeMutex);
        for(ActiveElementScan *scan = activeElementScansHead; scan;
            scan = scan->next) {
            if(scan->sharegroupKey == sharegroupKey) {
                scan->invalidated = true;
            }
        }
        elementRanges.erase(sharegroupKey);
        elementShadows.erase(sharegroupKey);
    }
    std::lock_guard<std::mutex> lock(programAttributeMutex);
    for(ActiveProgramAttributeQuery *query = activeProgramAttributeQueriesHead;
        query; query = query->next) {
        if(query->sharegroupKey == sharegroupKey) {
            query->invalidated = true;
        }
    }
    programAttributes.erase(sharegroupKey);
}

bool BoundElementBufferMaximumIndex(LC32EAGLContextStateLifetime *lifetime,
                                    GLuint buffer, GLenum type, GLsizei count,
                                    uintptr_t offset, size_t &maximumIndex,
                                    bool &hasIndex) {
    const size_t elementSize = IndexElementSize(type);
    if(!elementSize || count <= 0 || !buffer) return false;
    const bool es3 =
        lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES3;
    bool restartEnabled = false;
#ifdef GL_PRIMITIVE_RESTART_FIXED_INDEX
    if(es3) {
        restartEnabled =
            glIsEnabled(GL_PRIMITIVE_RESTART_FIXED_INDEX) != GL_FALSE;
    }
#endif
    const uintptr_t sharegroupKey = lifetime ? lifetime->_sharegroupKey : 0;
    const ElementRangeKey key = {type, offset, count, restartEnabled};
    {
        std::lock_guard<std::mutex> lock(elementRangeMutex);
        auto sharegroup = elementRanges.find(sharegroupKey);
        if(sharegroup != elementRanges.end()) {
            auto ranges = sharegroup->second.find(buffer);
            if(ranges != sharegroup->second.end()) {
                auto cached = ranges->second.find(key);
                if(cached != ranges->second.end()) {
                    maximumIndex = cached->second.maximumIndex;
                    hasIndex = cached->second.hasIndex;
                    return true;
                }
            }
        }
    }

    const size_t byteCount = static_cast<size_t>(count) * elementSize;
    GLint bufferSize = 0;
    glGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER, GL_BUFFER_SIZE,
        &bufferSize);
    if(bufferSize < 0 || offset > static_cast<size_t>(bufferSize) ||
       byteCount > static_cast<size_t>(bufferSize) - offset) return false;

    auto scanBuffer = [&](const uint8_t *bytes) -> bool {
        maximumIndex = 0;
        hasIndex = false;
        const size_t indexCount = byteCount / elementSize;
        if(elementSize == 1) {
            ScanMaximumIndex<uint8_t>(bytes, indexCount, restartEnabled,
                                      maximumIndex, hasIndex);
        } else if(elementSize == 2) {
            ScanMaximumIndex<uint16_t>(bytes, indexCount, restartEnabled,
                                       maximumIndex, hasIndex);
        } else {
            ScanMaximumIndex<uint32_t>(bytes, indexCount, restartEnabled,
                                       maximumIndex, hasIndex);
        }
        return true;
    };

    for(int attempt = 0; attempt < 3; ++attempt) {
        ScopedActiveElementScan activeScan(sharegroupKey, buffer);
        {
            std::lock_guard<std::mutex> lock(elementRangeMutex);
            auto shadows = elementShadows.find(sharegroupKey);
            if(shadows != elementShadows.end()) {
                auto shadow = shadows->second.find(buffer);
                if(shadow != shadows->second.end() &&
                   shadow->second.scansIndices &&
                   offset <= shadow->second.bytes.size() &&
                   byteCount <= shadow->second.bytes.size() - offset) {
                    if(scanBuffer(shadow->second.bytes.data() + offset)) {
                        auto &ranges = elementRanges[sharegroupKey][buffer];
                        if(ranges.size() > 4096) ranges.clear();
                        ranges[key] = {maximumIndex, hasIndex};
                        return true;
                    }
                }
            }
            activeScan.RegisterLocked();
        }

        bool scanned = false;
        bool unmapFailed = false;
        {
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            // The guest has this buffer mapped: GL cannot map it again.
            if(FindMappedBufferLocked(sharegroupKey, GL_ELEMENT_ARRAY_BUFFER,
                    buffer) != mappedBuffers.end()) return false;
            GLint isMapped = GL_FALSE;
            glGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER, GL_BUFFER_MAPPED_OES,
                &isMapped);
            if(isMapped != GL_FALSE) return false;
            const void *bytes = es3
                ? glMapBufferRange(GL_ELEMENT_ARRAY_BUFFER,
                    static_cast<GLintptr>(offset),
                    static_cast<GLsizeiptr>(byteCount), GL_MAP_READ_BIT)
                : glMapBufferRangeEXT(GL_ELEMENT_ARRAY_BUFFER,
                    static_cast<GLintptr>(offset),
                    static_cast<GLsizeiptr>(byteCount), GL_MAP_READ_BIT_EXT);
            if(!bytes) return false;
            scanned = scanBuffer(static_cast<const uint8_t *>(bytes));
            const GLboolean unmapOk = es3
                ? glUnmapBuffer(GL_ELEMENT_ARRAY_BUFFER)
                : glUnmapBufferOES(GL_ELEMENT_ARRAY_BUFFER);
            if(unmapOk == GL_FALSE) unmapFailed = true;
        }
        if(unmapFailed) {
            // Per ES 3.0 §2.10.3, a FALSE unmap leaves the buffer data store
            // undefined; evict any previously cached ranges and shadow.
            ForgetElementRanges(sharegroupKey, buffer);
            return false;
        }
        if(!scanned) return false;

        std::lock_guard<std::mutex> lock(elementRangeMutex);
        const bool invalidated = activeScan.node.invalidated;
        activeScan.UnregisterLocked();
        if(!invalidated) {
            auto &ranges = elementRanges[sharegroupKey][buffer];
            if(ranges.size() > 4096) ranges.clear();
            ranges[key] = {maximumIndex, hasIndex};
            return true;
        }
    }
    return false;
}

/*
 * iPhone OS kept a vertex attribute pointing into a buffer the app deleted.
 * Current GL resets that binding to zero (the ES 2 rule for the deleting
 * context), which turns the attribute into a client pointer at the old
 * offset. Unreal Engine 3 (BioShock) caches attribute state by buffer name,
 * deletes a vertex buffer while an attribute still uses it, and later
 * re-enables the attribute without setting it again; GLEngine's vertex
 * submission then read address 0x18..0xd60 and the process died. Remember
 * such attributes when their buffer is deleted. Before a draw, point an
 * enabled one back at the same name and offset when that name is a buffer
 * again (what the app's cache assumes), or leave it out of that draw.
 */
struct DetachedVertexAttrib {
    GLuint buffer = 0;
    GLint size = 4;
    GLenum type = GL_FLOAT;
    GLboolean normalized = GL_FALSE;
    GLsizei stride = 0;
    uintptr_t offset = 0;
    bool integer = false;
};
using DetachedVertexAttribKey = std::pair<uintptr_t, GLuint>;  // context, VAO
std::mutex detachedVertexAttribMutex;
std::map<DetachedVertexAttribKey,
         std::unordered_map<GLuint, DetachedVertexAttrib>>
    detachedVertexAttribs;
std::atomic<size_t> detachedVertexAttribContexts{0};

DetachedVertexAttribKey CurrentDetachedVertexAttribKey() {
    LC32EAGLContextStateLifetime *lifetime =
        ContextStateLifetimeForContext(EAGLContext.currentContext);
    const uintptr_t contextKey = lifetime ? lifetime->_contextKey : 0;
    auto &state = ClientArrayStateForLifetime(lifetime);
    std::lock_guard<std::mutex> lock(state.mutex);
    return {contextKey, state.currentVertexArray};
}

GLint MaximumTrackedVertexAttribs() {
    static std::atomic<GLint> cached{0};
    GLint maximum = cached.load(std::memory_order_relaxed);
    if(!maximum) {
        glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maximum);
        maximum = std::min<GLint>(std::max<GLint>(maximum, 0), 32);
        cached.store(maximum, std::memory_order_relaxed);
    }
    return maximum;
}

void UpdateDetachedVertexAttribCountLocked() {
    detachedVertexAttribContexts.store(detachedVertexAttribs.size(),
        std::memory_order_relaxed);
}

// Before the host deletes `buffer` in the current context.
void RememberDetachedVertexAttribs(GLuint buffer) {
    if(!buffer || CurrentContextIsES1()) return;
    std::unordered_map<GLuint, DetachedVertexAttrib> found;
    const GLint maximum = MaximumTrackedVertexAttribs();
    for(GLint index = 0; index < maximum; ++index) {
        GLint bound = 0;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                            &bound);
        if(static_cast<GLuint>(bound) != buffer) continue;
        DetachedVertexAttrib attrib;
        attrib.buffer = buffer;
        GLint value = 0;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_SIZE, &value);
        attrib.size = value;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_TYPE, &value);
        attrib.type = static_cast<GLenum>(value);
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &value);
        attrib.normalized = value ? GL_TRUE : GL_FALSE;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &value);
        attrib.stride = value;
        GLvoid *pointer = nullptr;
        glGetVertexAttribPointerv(index, GL_VERTEX_ATTRIB_ARRAY_POINTER,
                                  &pointer);
        attrib.offset = reinterpret_cast<uintptr_t>(pointer);
        if(CurrentContextIsES3()) {
            glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_INTEGER, &value);
            attrib.integer = value != 0;
        }
        found[static_cast<GLuint>(index)] = attrib;
    }
    if(found.empty()) return;
    const DetachedVertexAttribKey key = CurrentDetachedVertexAttribKey();
    std::lock_guard<std::mutex> lock(detachedVertexAttribMutex);
    auto &entries = detachedVertexAttribs[key];
    for(const auto &entry : found) entries[entry.first] = entry.second;
    UpdateDetachedVertexAttribCountLocked();
}

// The app set this attribute again.
void ForgetDetachedVertexAttrib(GLuint index) {
    if(!detachedVertexAttribContexts.load(std::memory_order_relaxed)) return;
    const DetachedVertexAttribKey key = CurrentDetachedVertexAttribKey();
    std::lock_guard<std::mutex> lock(detachedVertexAttribMutex);
    auto entries = detachedVertexAttribs.find(key);
    if(entries == detachedVertexAttribs.end()) return;
    entries->second.erase(index);
    if(entries->second.empty()) detachedVertexAttribs.erase(entries);
    UpdateDetachedVertexAttribCountLocked();
}

void ForgetDetachedVertexAttribs(uintptr_t context, GLsizei count,
                                 const GLuint *vertexArrays) {
    if(!detachedVertexAttribContexts.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lock(detachedVertexAttribMutex);
    for(auto entry = detachedVertexAttribs.begin();
            entry != detachedVertexAttribs.end();) {
        bool matches = entry->first.first == context;
        if(matches && vertexArrays) {
            matches = std::find(vertexArrays, vertexArrays + count,
                entry->first.second) != vertexArrays + count;
        }
        entry = matches ? detachedVertexAttribs.erase(entry)
            : std::next(entry);
    }
    UpdateDetachedVertexAttribCountLocked();
}

class DetachedVertexAttribDrawGuard {
public:
    DetachedVertexAttribDrawGuard() {
        if(!detachedVertexAttribContexts.load(std::memory_order_relaxed) ||
           CurrentContextIsES1()) return;
        const DetachedVertexAttribKey key = CurrentDetachedVertexAttribKey();
        std::unordered_map<GLuint, DetachedVertexAttrib> entries;
        {
            std::lock_guard<std::mutex> lock(detachedVertexAttribMutex);
            auto found = detachedVertexAttribs.find(key);
            if(found == detachedVertexAttribs.end()) return;
            entries = found->second;
        }
        GLint savedArrayBuffer = -1;
        std::vector<GLuint> settled;
        for(const auto &entry : entries) {
            const GLuint index = entry.first;
            const DetachedVertexAttrib &attrib = entry.second;
            GLint bound = 0, enabled = 0;
            glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                                &bound);
            if(bound) {
                settled.push_back(index);
                continue;
            }
            glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_ENABLED,
                                &enabled);
            if(!enabled) continue;
            if(glIsBuffer(attrib.buffer)) {
                if(savedArrayBuffer < 0)
                    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &savedArrayBuffer);
                glBindBuffer(GL_ARRAY_BUFFER, attrib.buffer);
                const GLvoid *offset =
                    reinterpret_cast<const GLvoid *>(attrib.offset);
                if(attrib.integer && CurrentContextIsES3()) {
                    glVertexAttribIPointer(index, attrib.size, attrib.type,
                        attrib.stride, offset);
                } else {
                    glVertexAttribPointer(index, attrib.size, attrib.type,
                        attrib.normalized, attrib.stride, offset);
                }
                settled.push_back(index);
                static std::atomic<bool> logged(false);
                if(!logged.exchange(true))
                    fprintf(stderr, "LC32GL: attrib %u re-attached to "
                        "re-created buffer %u (+0x%lx) after the app deleted "
                        "it\n", index, attrib.buffer,
                        static_cast<unsigned long>(attrib.offset));
            } else {
                glDisableVertexAttribArray(index);
                disabled_.push_back(index);
                static std::atomic<bool> logged(false);
                if(!logged.exchange(true))
                    fprintf(stderr, "LC32GL: attrib %u left out of a draw: "
                        "its buffer %u was deleted\n", index, attrib.buffer);
            }
        }
        if(savedArrayBuffer >= 0)
            glBindBuffer(GL_ARRAY_BUFFER, static_cast<GLuint>(savedArrayBuffer));
        if(settled.empty()) return;
        std::lock_guard<std::mutex> lock(detachedVertexAttribMutex);
        auto found = detachedVertexAttribs.find(key);
        if(found == detachedVertexAttribs.end()) return;
        for(GLuint index : settled) found->second.erase(index);
        if(found->second.empty()) detachedVertexAttribs.erase(found);
        UpdateDetachedVertexAttribCountLocked();
    }
    ~DetachedVertexAttribDrawGuard() {
        for(GLuint index : disabled_) glEnableVertexAttribArray(index);
    }
    DetachedVertexAttribDrawGuard(const DetachedVertexAttribDrawGuard &) =
        delete;
    DetachedVertexAttribDrawGuard &operator=(
        const DetachedVertexAttribDrawGuard &) = delete;

private:
    std::vector<GLuint> disabled_;
};

/*
 * LC32_GL_ATTRIB_CHECK=1 (debug): before each host draw, report any enabled
 * vertex attribute that the host would fetch from client memory near address
 * zero, with the bridge's record of it, and skip that draw.
 */
bool GLAttribCheckEnabled() {
    static const bool enabled = [] {
        const char *value = getenv("LC32_GL_ATTRIB_CHECK");
        return value && *value && strcmp(value, "0") != 0;
    }();
    return enabled;
}

std::mutex glAttribCheckMutex;
std::unordered_map<uint64_t, std::pair<GLint, uint32_t>> glAttribCheckBuffers;

void GLAttribCheckNotePointer(GLuint index, GLint buffer, uint32_t offset) {
    if(!GLAttribCheckEnabled()) return;
    std::lock_guard<std::mutex> lock(glAttribCheckMutex);
    glAttribCheckBuffers[(static_cast<uint64_t>(CurrentGLContextKey()) << 8) ^
        index] = {buffer, offset};
}

void GLAttribCheckNoteDelete(GLuint buffer) {
    if(!GLAttribCheckEnabled() || !buffer) return;
    GLint maximum = 0;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maximum);
    for(GLint index = 0; index < maximum && index < 32; ++index) {
        GLint bound = 0, enabled = 0;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                            &bound);
        if(static_cast<GLuint>(bound) != buffer) continue;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &enabled);
        fprintf(stderr, "LC32GL attrib check: deleting buffer %u still "
            "attached to attrib %d (enabled %d) ctx %p thread %p\n", buffer,
            index, enabled, (void *)CurrentGLContextKey(),
            (void *)pthread_self());
    }
}

bool GLAttribCheckSkipsDraw(const char *what) {
    if(!GLAttribCheckEnabled() || CurrentContextIsES1()) return false;
    GLint maximum = 0;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maximum);
    bool skip = false;
    for(GLint index = 0; index < maximum && index < 32; ++index) {
        GLint enabled = 0, buffer = 0, type = 0, size = 0, stride = 0;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &enabled);
        if(!enabled) continue;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                            &buffer);
        GLvoid *pointer = nullptr;
        glGetVertexAttribPointerv(index, GL_VERTEX_ATTRIB_ARRAY_POINTER,
                                  &pointer);
        if(buffer || reinterpret_cast<uintptr_t>(pointer) >= 0x10000) continue;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_TYPE, &type);
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_SIZE, &size);
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &stride);
        GLint program = 0, arrayBuffer = 0, vertexArray = 0;
        glGetIntegerv(GL_CURRENT_PROGRAM, &program);
        glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &arrayBuffer);
        glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &vertexArray);
        bool used = false;
        if(program) {
            GLint count = 0;
            glGetProgramiv(program, GL_ACTIVE_ATTRIBUTES, &count);
            for(GLint attribute = 0; attribute < count; ++attribute) {
                GLchar name[128];
                GLint attributeSize = 0;
                GLenum attributeType = 0;
                glGetActiveAttrib(program, attribute, sizeof(name), nullptr,
                    &attributeSize, &attributeType, name);
                if(glGetAttribLocation(program, name) == index) used = true;
            }
        }
        bool tracked = false, trackedEnabled = false, valid = false;
        uint32_t guestPointer = 0;
        GLuint trackedType = 0, bridgeVertexArray = 0;
        {
            auto &context = CurrentClientArrayState();
            std::lock_guard<std::mutex> lock(context.mutex);
            bridgeVertexArray = context.currentVertexArray;
            trackedEnabled = context.currentVao->IsVertexAttribEnabled(index);
            if(const ClientArrayDescriptor *descriptor =
                    context.currentVao->FindVertexAttrib(index)) {
                tracked = true;
                valid = descriptor->valid;
                guestPointer = descriptor->guestPointer;
                trackedType = descriptor->type;
            }
        }
        std::pair<GLint, uint32_t> last = {-1, 0};
        {
            std::lock_guard<std::mutex> lock(glAttribCheckMutex);
            auto found = glAttribCheckBuffers.find(
                (static_cast<uint64_t>(CurrentGLContextKey()) << 8) ^
                static_cast<GLuint>(index));
            if(found != glAttribCheckBuffers.end()) last = found->second;
        }
        fprintf(stderr, "LC32GL attrib check: attrib %d last set with "
            "buffer %d offset 0x%x\n", index, last.first, last.second);
        fprintf(stderr, "LC32GL attrib check (%s): attrib %d enabled, no "
            "buffer, pointer %p type 0x%x size %d stride %d; program %d "
            "uses it %d; ARRAY_BUFFER %d VAO %d (bridge %u); bridge: "
            "enabled %d record %d valid %d guest 0x%x type 0x%x ctx %p "
            "thread %p\n", what, index, pointer, type, size, stride, program,
            used, arrayBuffer, vertexArray, bridgeVertexArray, trackedEnabled,
            tracked, valid, guestPointer, trackedType,
            (void *)CurrentGLContextKey(), (void *)pthread_self());
        skip = true;
    }
    return skip;
}

/*
 * Filter client arrays in place to those the current program reads. An
 * attribute array the game left enabled from an earlier draw but that this
 * program does not use is never fetched by GL, so it needs no staging (and its
 * stale pointer may not even be readable any more).
 */
void FilterClientArraysUsedByProgram(LC32EAGLContextStateLifetime *lifetime,
                                     ClientArrayList &descriptors,
                                     ScopedDrawStagingScratch *scratchScope) {
    if(descriptors.Empty() ||
       (lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES1)) {
        return;
    }
    GLint program = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &program);
    if(!program) {
#ifdef GL_PROGRAM_PIPELINE_BINDING_EXT
        GLint pipeline = 0;
        glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING_EXT, &pipeline);
        if(pipeline) {
            glGetProgramPipelineivEXT(static_cast<GLuint>(pipeline),
                GL_VERTEX_SHADER, &program);
        }
#endif
        if(!program) return;
    }
    const uintptr_t sharegroupKey = lifetime ? lifetime->_sharegroupKey : 0;
    auto filterInPlace = [&](const ProgramAttributeSet &used) {
        size_t kept = 0;
        const size_t total = descriptors.Size();
        for(size_t i = 0; i < total; ++i) {
            const ClientArrayDescriptor &descriptor = descriptors[i];
            if(descriptor.kind != ClientArrayKind::VertexAttrib ||
               used.Contains(descriptor.index)) {
                if(kept != i) descriptors[kept] = descriptor;
                kept++;
            } else if(scratchScope) {
                // Temporarily disable dropped client attributes on the host GL
                // driver across the draw: its placeholder pointer is NULL, and
                // GLEngine still faults on an enabled NULL attrib 0 even when
                // the vertex shader has zero active attributes.
                scratchScope->DisableUnusedVertexAttrib(descriptor.index);
            }
        }
        descriptors.Truncate(kept);
    };
    const GLuint programName = static_cast<GLuint>(program);
    for(int attempt = 0; attempt < 3; ++attempt) {
        ScopedActiveProgramAttributeQuery activeQuery(sharegroupKey,
            programName);
        {
            std::lock_guard<std::mutex> lock(programAttributeMutex);
            auto sharegroup = programAttributes.find(sharegroupKey);
            if(sharegroup != programAttributes.end()) {
                auto cached = sharegroup->second.find(programName);
                if(cached != sharegroup->second.end()) {
                    filterInPlace(cached->second);
                    return;
                }
            }
            activeQuery.RegisterLocked();
        }
        bool queryOk = false;
        ProgramAttributeSet used;
        GLint linked = GL_FALSE;
        glGetProgramiv(program, GL_LINK_STATUS, &linked);
        if(linked) {
            GLint attributeCount = 0;
            glGetProgramiv(program, GL_ACTIVE_ATTRIBUTES, &attributeCount);
            if(attributeCount == 0) {
                queryOk = true;
            } else if(attributeCount > 0) {
                GLint nameLength = 0;
                glGetProgramiv(program, GL_ACTIVE_ATTRIBUTE_MAX_LENGTH,
                    &nameLength);
                if(nameLength > 0) {
                    std::vector<GLchar> name(
                        static_cast<size_t>(nameLength) + 1);
                    for(GLint index = 0; index < attributeCount; ++index) {
                        GLint size = 0;
                        GLenum type = 0;
                        glGetActiveAttrib(program, static_cast<GLuint>(index),
                            static_cast<GLsizei>(name.size()), nullptr, &size,
                            &type, name.data());
                        const GLint location = glGetAttribLocation(program,
                            name.data());
                        if(location < 0) continue;
                        GLint columns = 1;
                        switch(type) {
                            case GL_FLOAT_MAT2: columns = 2; break;
                            case GL_FLOAT_MAT3: columns = 3; break;
                            case GL_FLOAT_MAT4: columns = 4; break;
#ifdef GL_FLOAT_MAT2x3
                            case GL_FLOAT_MAT2x3:
                            case GL_FLOAT_MAT2x4: columns = 2; break;
                            case GL_FLOAT_MAT3x2:
                            case GL_FLOAT_MAT3x4: columns = 3; break;
                            case GL_FLOAT_MAT4x2:
                            case GL_FLOAT_MAT4x3: columns = 4; break;
#endif
                            default: break;
                        }
                        for(GLint slot = 0;
                            slot < columns * std::max(size, 1); ++slot) {
                            used.Insert(static_cast<GLuint>(location + slot));
                        }
                    }
                    queryOk = true;
                }
            }
        }
        bool invalidated = false;
        {
            std::lock_guard<std::mutex> lock(programAttributeMutex);
            invalidated = activeQuery.node.invalidated;
            activeQuery.UnregisterLocked();
            if(!invalidated && queryOk) {
                programAttributes[sharegroupKey][programName] = used;
            }
        }
        if(!invalidated) {
            if(queryOk) filterInPlace(used);
            return;
        }
    }
}

void DisableAllClientVertexAttribsForEmptyDraw(
        LC32EAGLContextStateLifetime *lifetime,
        ScopedDrawStagingScratch &scratchScope,
        const ClientArrayList *alreadyCollected = nullptr) {
    if(lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES1) return;
    ClientArrayList localDescriptors;
    const ClientArrayList *descriptors = alreadyCollected;
    if(!descriptors) {
        CollectEnabledClientArrays(lifetime, localDescriptors);
        descriptors = &localDescriptors;
    }
    const size_t total = descriptors->Size();
    for(size_t i = 0; i < total; ++i) {
        const ClientArrayDescriptor &descriptor = (*descriptors)[i];
        if(descriptor.kind == ClientArrayKind::VertexAttrib) {
            scratchScope.DisableUnusedVertexAttrib(descriptor.index);
        }
    }
}

/*
 * Element-buffer draw with client arrays enabled: stage the client arrays
 * the program reads, up to the largest index in the element range. Returns
 * false (after setting a bridge error) when the draw cannot be made safe.
 */
bool StageClientArraysForElementBuffer(LC32EAGLContextStateLifetime *lifetime,
                                       GLuint elementBuffer, GLenum type,
                                       GLsizei count, uintptr_t offset,
                                       size_t instanceCount,
                                       ClientArrayList &descriptors,
                                       ScopedDrawStagingScratch &scratchScope,
                                       GLProfileSample *profileSample = nullptr,
                                       size_t *outStagedMaxIndex = nullptr,
                                       bool *outStagedAny = nullptr) {
    if(outStagedAny) *outStagedAny = false;
    const uint64_t setupStart = profileSample ? mach_absolute_time() : 0;
    FilterClientArraysUsedByProgram(lifetime, descriptors, &scratchScope);
    if(descriptors.Empty()) {
        if(profileSample) {
            profileSample->stagingSetupTicks +=
                mach_absolute_time() - setupStart;
            profileSample->stagingRecorded = true;
        }
        return true;
    }
    size_t maximumIndex = 0;
    bool hasIndex = false;
    if(!BoundElementBufferMaximumIndex(lifetime, elementBuffer, type, count,
            offset, maximumIndex, hasIndex)) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    if(profileSample) {
        profileSample->stagingSetupTicks += mach_absolute_time() - setupStart;
        profileSample->stagingRecorded = true;
    }
    if(!hasIndex) {
        DisableAllClientVertexAttribsForEmptyDraw(lifetime, scratchScope,
                                                  &descriptors);
        return true;
    }
    static std::atomic<bool> logged(false);
    if(!logged.exchange(true))
        fprintf(stderr, "LC32GL: element-buffer draw with %zu client "
            "array(s), indices read back (max %zu)\n", descriptors.Size(),
            maximumIndex);
    if(outStagedMaxIndex) *outStagedMaxIndex = maximumIndex;
    return StageClientArrays(lifetime, maximumIndex, instanceCount,
        scratchScope, &descriptors, profileSample, outStagedAny);
}

bool ReadCount(int32_t signedCount, size_t multiplier, size_t &count) {
    if(signedCount < 0 || multiplier == 0 ||
       static_cast<size_t>(signedCount) >
           kMaximumTransfer / multiplier) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    count = static_cast<size_t>(signedCount) * multiplier;
    return true;
}

// LC32_PROFILE: GL calls per opcode, objects named in Gen*/Delete*-style calls,
// exact total vs native-driver timing split on every call, and client-array
// staging breakdown (setup vs guest copy vs GL pointer state + bytes staged).
// No clock reads or profiler locks when LC32_PROFILE is off. LC32_GL_TIME_NATIVE times only the
// guest-requested native GL driver call(s); bridge-inserted glGetIntegerv
// queries and tracking bookkeeping remain outside so bridge = total - native
// reflects all bridge-attributable overhead.
constexpr uint32_t kProfileOpcodeCount = 512;
std::atomic<uint64_t> profileOpObjects[kProfileOpcodeCount];

struct ProfileOpTiming {
    uint64_t calls = 0;              // all calls for this opcode
    uint64_t totalTicks = 0;         // exact total ticks across calls
    uint64_t nativeCalls = 0;        // calls that reached LC32_GL_TIME_NATIVE
    uint64_t nativeDriverTicks = 0;  // exact native GL ticks across nativeCalls
};
struct ProfileOpTimingAtomic {
    std::atomic<uint64_t> calls{0};
    std::atomic<uint64_t> totalTicks{0};
    std::atomic<uint64_t> nativeCalls{0};
    std::atomic<uint64_t> nativeDriverTicks{0};
};
struct ProfileStagingTotals {
    uint64_t draws = 0;
    uint64_t arrays = 0;
    uint64_t zeroCopyArrays = 0;
    uint64_t bytes = 0;
    uint64_t copiedBytes = 0;
    uint64_t setupTicks = 0;
    uint64_t copyTicks = 0;
    uint64_t glStateTicks = 0;
};
struct ProfileStagingTotalsAtomic {
    std::atomic<uint64_t> draws{0};
    std::atomic<uint64_t> arrays{0};
    std::atomic<uint64_t> zeroCopyArrays{0};
    std::atomic<uint64_t> bytes{0};
    std::atomic<uint64_t> copiedBytes{0};
    std::atomic<uint64_t> setupTicks{0};
    std::atomic<uint64_t> copyTicks{0};
    std::atomic<uint64_t> glStateTicks{0};
};
ProfileOpTimingAtomic profileOpTiming[kProfileOpcodeCount];
ProfileStagingTotalsAtomic profileStagingTotals;

#define LC32_GL_TIME_NATIVE(stmt) do { \
    if(__builtin_expect(profileSample != nullptr, 0)) { \
        const uint64_t _lc32NatStart = mach_absolute_time(); \
        stmt; \
        profileSample->nativeTicks += mach_absolute_time() - _lc32NatStart; \
        profileSample->nativeRecorded = true; \
    } else { \
        stmt; \
    } \
} while(0)

void ProfileCountObjects(int32_t count) {
    if(LC32ProfileActive && count > 0 && bridgeOpcode < kProfileOpcodeCount)
        profileOpObjects[bridgeOpcode].fetch_add(count, std::memory_order_relaxed);
}

template<typename T, typename Function>
uint32_t DispatchInputArray(const LC32OpenGLESCall &call,
                            size_t multiplier,
                            GLProfileSample *profileSample,
                            Function function) {
    if(!RequireSlots(call, 3)) return 0;
    size_t count;
    if(!ReadCount(SlotI32(call, 1), multiplier, count)) return 0;
    SmallBuffer<T, 64> values;
    if(!ReadGuestArray(SlotU32(call, 2), count, values)) return 0;
    LC32_GL_TIME_NATIVE(function(SlotI32(call, 0), SlotI32(call, 1), values.Data()));
    return 0;
}

template<typename T, typename Function>
uint32_t DispatchStateGetter(const LC32OpenGLESCall &call,
                             GLProfileSample *profileSample,
                             Function function) {
    if(!RequireSlots(call, 2)) return 0;
    GLenum pname = SlotU32(call, 0);
    const size_t count = StateElementCount(pname);
    if(count == std::numeric_limits<size_t>::max()) {
        SetBridgeError(GL_INVALID_ENUM);
        return 0;
    }
    SmallBuffer<T, 32> values;
    if(!values.ResizeZeroed(std::max<size_t>(count, 1))) {
        SetBridgeError(GL_OUT_OF_MEMORY);
        return 0;
    }
    LC32_GL_TIME_NATIVE(function(pname, values.Data()));
    WriteGuestArray(SlotU32(call, 1), values.Data(), count);
    return 0;
}

template<typename Function>
uint32_t DispatchObjectInputArray(const LC32OpenGLESCall &call,
                                  Function function) {
    if(!RequireSlots(call, 2)) return 0;
    int32_t signedCount = SlotI32(call, 0);
    size_t count;
    if(!ReadCount(signedCount, 1, count)) return 0;
    SmallBuffer<GLuint, 32> values;
    if(!ReadGuestArray(SlotU32(call, 1), count, values)) return 0;
    ProfileCountObjects(signedCount);
    function(signedCount, values.Data());
    return 0;
}

template<typename Function>
uint32_t DispatchObjectOutputArray(const LC32OpenGLESCall &call,
                                   GLProfileSample *profileSample,
                                   Function function) {
    if(!RequireSlots(call, 2)) return 0;
    int32_t signedCount = SlotI32(call, 0);
    size_t count;
    if(!ReadCount(signedCount, 1, count)) return 0;
    SmallBuffer<GLuint, 32> values;
    if(!values.ResizeZeroed(count)) {
        SetBridgeError(GL_OUT_OF_MEMORY);
        return 0;
    }
    LC32_GL_TIME_NATIVE(function(signedCount, values.Data()));
    ProfileCountObjects(signedCount);
    WriteGuestArray(SlotU32(call, 1), values.Data(), count);
    return 0;
}

uint32_t DispatchInfoLog(const LC32OpenGLESCall &call, bool shader) {
    if(!RequireSlots(call, 4)) return 0;
    const GLuint object = SlotU32(call, 0);
    const int32_t signedSize = SlotI32(call, 1);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumTransfer ||
       (signedSize && !SlotU32(call, 3))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    std::vector<GLchar> log(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    GLchar *logPointer = signedSize ? log.data() : nullptr;
    if(shader) {
        glGetShaderInfoLog(object, signedSize, &length, logPointer);
    } else {
        glGetProgramInfoLog(object, signedSize, &length, logPointer);
    }
    if(SlotU32(call, 2)) {
        WriteGuestArray(SlotU32(call, 2), &length, 1);
    }
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, 3), log.data(), written);
    }
    return 0;
}

// Legacy engines (Gameloft's Glitch, Irrlicht forks) only allow NPOT
// textures and render targets when GL_EXTENSIONS names an NPOT extension.
// PowerVR-era iOS listed GL_APPLE_texture_2D_limited_npot for ES1 and ES2;
// Apple-GPU devices stopped listing it although every ES2+ context still
// supports limited NPOT, so screen-sized render targets fail and the guest
// dereferences the null texture. Keep advertising it.
bool GuestGLString(GLenum name, std::string &value) {
    const GLubyte *native = glGetString(name);
    if(!native) return false;
    value = reinterpret_cast<const char *>(native);
    if(name == GL_VERSION) {
        // PowerVR-era iOS reported e.g. "OpenGL ES 2.0 IMGSGX543-63.14.2";
        // Glitch (9mm) enables 2x MSAA and full post effects only when it
        // finds IMGSGX543 or newer here. Appending keeps the version prefix
        // that other parsers read.
        if(const char *tag = LC32GameProfileGLVersionTag()) {
            value += tag;
            static std::once_flag logged;
            std::call_once(logged, [&value] {
                fprintf(stderr, "LC32: guest GL_VERSION \"%s\"\n",
                    value.c_str());
            });
        }
        return true;
    }
    if(name != GL_EXTENSIONS) return true;
    // Debug aid: LC32_GL_HIDE_EXTENSIONS="A B" drops names, e.g. to give the
    // Simulator a device-like list.
    if(const char *hidden = getenv("LC32_GL_HIDE_EXTENSIONS")) {
        std::string list = hidden, kept, token;
        for(size_t i = 0; i <= value.size(); ++i) {
            if(i < value.size() && value[i] != ' ') {
                token += value[i];
                continue;
            }
            if(!token.empty() && (" " + list + " ").find(
                    " " + token + " ") == std::string::npos) {
                kept += token + ' ';
            }
            token.clear();
        }
        value = kept;
    }
    static const char *const kLegacyExtensions[] = {
        "GL_APPLE_texture_2D_limited_npot",
    };
    for(const char *extension : kLegacyExtensions) {
        const std::string padded = " " + value + " ";
        if(padded.find(std::string(" ") + extension + " ") !=
           std::string::npos) continue;
        // Keep the trailing space Apple's strings end with: Glitch only
        // matches a name once it reaches the space after it.
        if(!value.empty() && value.back() != ' ') value += ' ';
        value += extension;
        value += ' ';
        static std::once_flag logged;
        std::call_once(logged, [extension] {
            fprintf(stderr, "LC32: GL_EXTENSIONS lacks %s; advertising it\n",
                extension);
        });
    }
    return true;
}

bool ReadGuestGLString(int32_t length, uint32_t guestAddress,
                       std::vector<GLchar> &storage,
                       const GLchar *&string) {
    string = nullptr;
    if(length < 0) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(!guestAddress) return true;
    if(length == 0) {
        std::string value;
        if(!ReadGuestCString(guestAddress, value)) return false;
        storage.assign(value.begin(), value.end());
        storage.push_back('\0');
        string = storage.data();
        return true;
    }
    if(static_cast<size_t>(length) > kMaximumString) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    storage.assign(static_cast<size_t>(length) + 1, 0);
    if(length && Dynarmic_mem_1read(guestAddress, static_cast<size_t>(length),
            storage.data()) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    string = storage.data();
    return true;
}

template<typename Function>
uint32_t DispatchOutputString(const LC32OpenGLESCall &call,
                              size_t sizeSlot, size_t lengthSlot,
                              size_t stringSlot, Function function) {
    const int32_t signedSize = SlotI32(call, sizeSlot);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumString ||
       (signedSize && !SlotU32(call, stringSlot))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    std::vector<GLchar> output(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    function(signedSize, &length,
        signedSize ? output.data() : nullptr);
    if(SlotU32(call, lengthSlot) &&
       !WriteGuestArray(SlotU32(call, lengthSlot), &length, 1)) return 0;
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, stringSlot), output.data(), written);
    }
    return 0;
}

template<typename T, typename Function>
uint32_t DispatchProgramUniformArray(const LC32OpenGLESCall &call,
                                     size_t width,
                                     GLProfileSample *profileSample,
                                     Function function) {
    if(!RequireSlots(call, 4)) return 0;
    size_t elementCount;
    if(!ReadCount(SlotI32(call, 2), width, elementCount)) return 0;
    SmallBuffer<T, 64> values;
    if(!ReadGuestArray(SlotU32(call, 3), elementCount, values)) return 0;
    LC32_GL_TIME_NATIVE(function(SlotU32(call, 0), SlotI32(call, 1),
        SlotI32(call, 2), values.Data()));
    return 0;
}

uint32_t DispatchMapBuffer(const LC32OpenGLESCall &call, bool range) {
    if(!RequireSlots(call, range ? 5 : 4)) return 0;
    const GLenum target = SlotU32(call, 0);
    const int32_t signedLength = SlotI32(call, range ? 2 : 3);
    const uint32_t guestPointer = SlotU32(call, range ? 4 : 2);
    if(signedLength < 0 ||
       static_cast<size_t>(signedLength) > kMaximumTransfer ||
       (guestPointer && !GuestRangeValid(guestPointer,
            static_cast<size_t>(signedLength)))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    if(range && signedLength == 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return 0;
    }

    GLuint buffer = 0;
    if(!BoundBuffer(target, buffer)) {
        if(!range) {
            (void)glMapBufferOES(target, SlotU32(call, 1));
            return 0;
        }
        SetBridgeError(BufferBindingPname(target)
            ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
        return 0;
    }
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::unique_lock<std::mutex> lock(mappedBufferMutex);
    if(FindMappedBufferLocked(sharegroupKey, target, buffer) !=
            mappedBuffers.end()) {
        SetBridgeError(GL_INVALID_OPERATION);
        return 0;
    }

    GLvoid *nativePointer = nullptr;
    bool writable = false;
    bool readable = false;
    bool flushExplicit = false;
    bool keepsContents = false;
    if(range) {
        const int32_t offset = SlotI32(call, 1);
        const GLbitfield access = SlotU32(call, 3);
        if(offset < 0) {
            SetBridgeError(GL_INVALID_VALUE);
            return 0;
        }

        constexpr GLbitfield knownAccess = GL_MAP_READ_BIT_EXT |
            GL_MAP_WRITE_BIT_EXT | GL_MAP_INVALIDATE_RANGE_BIT_EXT |
            GL_MAP_INVALIDATE_BUFFER_BIT_EXT |
            GL_MAP_FLUSH_EXPLICIT_BIT_EXT |
            GL_MAP_UNSYNCHRONIZED_BIT_EXT;
        const bool reads = (access & GL_MAP_READ_BIT_EXT) != 0;
        const bool writes = (access & GL_MAP_WRITE_BIT_EXT) != 0;
        const bool invalidates = (access &
            (GL_MAP_INVALIDATE_RANGE_BIT_EXT |
             GL_MAP_INVALIDATE_BUFFER_BIT_EXT)) != 0;
        const bool validAccess = !(access & ~knownAccess) &&
            (reads || writes) &&
            !(reads && (invalidates ||
                (access & GL_MAP_UNSYNCHRONIZED_BIT_EXT))) &&
            !((access & GL_MAP_FLUSH_EXPLICIT_BIT_EXT) && !writes);

        GLint nativeLength = 0;
        glGetBufferParameteriv(target, GL_BUFFER_SIZE, &nativeLength);
        const size_t length = static_cast<size_t>(signedLength);
        const bool rangeInBounds = nativeLength >= 0 &&
            static_cast<size_t>(offset) <=
                static_cast<size_t>(nativeLength) &&
            length <= static_cast<size_t>(nativeLength) -
                static_cast<size_t>(offset);
        /* GL leaves an invalidated buffer undefined, but the drivers of iOS
         * 5-7 evidently kept its bytes: Unity 4.3 maps a whole vertex buffer
         * with INVALIDATE_BUFFER each frame and rewrites only the position
         * stream (Honkai Gakuen's level and characters lost their texture
         * coordinates). Hand the guest the old bytes. They come from the
         * previous unmap's upload, because reading them back from GL can wait
         * for the GPU; only the first such map does that. Partial,
         * unsynchronized and explicitly flushed maps name what they write. */
        keepsContents = guestPointer && validAccess && writes &&
            invalidates && offset == 0 && signedLength == nativeLength &&
            !(access & (GL_MAP_UNSYNCHRONIZED_BIT_EXT |
                        GL_MAP_FLUSH_EXPLICIT_BIT_EXT));
        std::vector<uint8_t> contents;
        const bool haveContents = keepsContents &&
            TakeBufferShadow(sharegroupKey, buffer, length, contents);
        if(haveContents &&
           !WriteGuestBytes(guestPointer, contents.data(), length)) return 0;
        if(guestPointer && validAccess && writes && !reads &&
           (!invalidates || (keepsContents && !haveContents)) &&
           rangeInBounds) {
            GLvoid *snapshot = glMapBufferRangeEXT(target, offset,
                signedLength, GL_MAP_READ_BIT_EXT);
            if(!snapshot) return 0;
            const bool copied = WriteGuestBytes(guestPointer, snapshot,
                length);
            const GLboolean unmapped = glUnmapBufferOES(target);
            if(unmapped == GL_FALSE) {
                ForgetElementRanges(sharegroupKey, buffer);
            }
            if(!copied) return 0;
            if(unmapped == GL_FALSE) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
        }
        nativePointer = glMapBufferRangeEXT(target, offset, signedLength,
            access);
        writable = writes;
        readable = reads;
        flushExplicit = (access & GL_MAP_FLUSH_EXPLICIT_BIT_EXT) != 0;
    } else {
        GLint nativeLength = 0;
        glGetBufferParameteriv(target, GL_BUFFER_SIZE, &nativeLength);
        if(nativeLength != signedLength) {
            SetBridgeError(GL_INVALID_OPERATION);
            return 0;
        }
        const GLenum access = SlotU32(call, 1);
        if(guestPointer && signedLength > 0 &&
           access == GL_WRITE_ONLY_OES) {
            GLvoid *snapshot = glMapBufferRangeEXT(target, 0,
                signedLength, GL_MAP_READ_BIT_EXT);
            if(!snapshot) return 0;
            const bool copied = WriteGuestBytes(guestPointer, snapshot,
                static_cast<size_t>(signedLength));
            const GLboolean unmapped = glUnmapBufferOES(target);
            if(unmapped == GL_FALSE) {
                ForgetElementRanges(sharegroupKey, buffer);
            }
            if(!copied) return 0;
            if(unmapped == GL_FALSE) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
        }
        nativePointer = glMapBufferOES(target, access);
        writable = access == GL_WRITE_ONLY_OES;
    }
    if(!nativePointer) return 0;
    if(writable || (range && (SlotU32(call, 3) &
            (GL_MAP_INVALIDATE_RANGE_BIT_EXT |
             GL_MAP_INVALIDATE_BUFFER_BIT_EXT)))) {
        ForgetElementRanges(sharegroupKey, buffer);
    }

    auto cleanupUnmap = [&]() {
        if(glUnmapBufferOES(target) == GL_FALSE) {
            ForgetElementRanges(sharegroupKey, buffer);
        }
    };

    if(!guestPointer) {
        cleanupUnmap();
        SetBridgeError(signedLength > 0 ? GL_OUT_OF_MEMORY
                                        : GL_INVALID_OPERATION);
        return 0;
    }

    if(readable && !WriteGuestBytes(guestPointer, nativePointer,
            static_cast<size_t>(signedLength))) {
        cleanupUnmap();
        return 0;
    }

    try {
        mappedBuffers.push_back({sharegroupKey, target, buffer, nativePointer,
            guestPointer, static_cast<size_t>(signedLength), writable,
            flushExplicit, keepsContents});
    } catch(const std::bad_alloc &) {
        cleanupUnmap();
        SetBridgeError(GL_OUT_OF_MEMORY);
        return 0;
    }
    return 1;
}

uint32_t DispatchActiveInfo(const LC32OpenGLESCall &call, bool uniform) {
    if(!RequireSlots(call, 7)) return 0;
    const int32_t signedSize = SlotI32(call, 2);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumString ||
       (signedSize && !SlotU32(call, 6))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }

    std::vector<GLchar> name(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    GLint size = 0;
    GLenum type = 0;
    if(uniform) {
        glGetActiveUniform(SlotU32(call, 0), SlotU32(call, 1), signedSize,
            &length, &size, &type, signedSize ? name.data() : nullptr);
    } else {
        glGetActiveAttrib(SlotU32(call, 0), SlotU32(call, 1), signedSize,
            &length, &size, &type, signedSize ? name.data() : nullptr);
    }
    if(SlotU32(call, 3) &&
       !WriteGuestArray(SlotU32(call, 3), &length, 1)) return 0;
    if(SlotU32(call, 4) &&
       !WriteGuestArray(SlotU32(call, 4), &size, 1)) return 0;
    if(SlotU32(call, 5) &&
       !WriteGuestArray(SlotU32(call, 5), &type, 1)) return 0;
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, 6), name.data(), written);
    }
    return 0;
}

size_t UniformTypeElementCount(GLenum type) {
    switch(type) {
        case GL_FLOAT:
        case GL_INT:
        case GL_UNSIGNED_INT:
        case GL_BOOL:
        case GL_SAMPLER_2D:
        case GL_SAMPLER_CUBE:
#ifdef GL_SAMPLER_3D
        case GL_SAMPLER_3D:
        case GL_SAMPLER_2D_ARRAY:
        case GL_SAMPLER_2D_SHADOW:
        case GL_SAMPLER_2D_ARRAY_SHADOW:
        case GL_SAMPLER_CUBE_SHADOW:
        case GL_INT_SAMPLER_2D:
        case GL_INT_SAMPLER_3D:
        case GL_INT_SAMPLER_CUBE:
        case GL_INT_SAMPLER_2D_ARRAY:
        case GL_UNSIGNED_INT_SAMPLER_2D:
        case GL_UNSIGNED_INT_SAMPLER_3D:
        case GL_UNSIGNED_INT_SAMPLER_CUBE:
        case GL_UNSIGNED_INT_SAMPLER_2D_ARRAY:
#endif
            return 1;
        case GL_FLOAT_VEC2:
        case GL_INT_VEC2:
        case GL_UNSIGNED_INT_VEC2:
        case GL_BOOL_VEC2:
            return 2;
        case GL_FLOAT_VEC3:
        case GL_INT_VEC3:
        case GL_UNSIGNED_INT_VEC3:
        case GL_BOOL_VEC3:
            return 3;
        case GL_FLOAT_VEC4:
        case GL_INT_VEC4:
        case GL_UNSIGNED_INT_VEC4:
        case GL_BOOL_VEC4:
        case GL_FLOAT_MAT2:
            return 4;
        case GL_FLOAT_MAT3:
            return 9;
        case GL_FLOAT_MAT4:
            return 16;
#ifdef GL_FLOAT_MAT2x3
        case GL_FLOAT_MAT2x3:
        case GL_FLOAT_MAT3x2:
            return 6;
        case GL_FLOAT_MAT2x4:
        case GL_FLOAT_MAT4x2:
            return 8;
        case GL_FLOAT_MAT3x4:
        case GL_FLOAT_MAT4x3:
            return 12;
#endif
        default:
            return 0;
    }
}

size_t UniformElementCount(GLuint program, GLint location) {
    GLint activeCount = 0;
    GLint maximumNameLength = 0;
    glGetProgramiv(program, GL_ACTIVE_UNIFORMS, &activeCount);
    glGetProgramiv(program, GL_ACTIVE_UNIFORM_MAX_LENGTH, &maximumNameLength);
    if(activeCount < 0 || activeCount > 4096 || maximumNameLength <= 0 ||
       static_cast<size_t>(maximumNameLength) > kMaximumString) return 0;

    std::vector<GLchar> name(static_cast<size_t>(maximumNameLength));
    for(GLuint index = 0; index < static_cast<GLuint>(activeCount); ++index) {
        GLsizei nameLength = 0;
        GLint arraySize = 0;
        GLenum type = 0;
        glGetActiveUniform(program, index, maximumNameLength, &nameLength,
            &arraySize, &type, name.data());
        const size_t elementCount = UniformTypeElementCount(type);
        if(!elementCount || nameLength <= 0 || arraySize <= 0 ||
           arraySize > 4096) continue;

        std::string baseName(name.data(), static_cast<size_t>(nameLength));
        const size_t suffix = baseName.rfind("[0]");
        if(arraySize == 1 || suffix == std::string::npos) {
            if(glGetUniformLocation(program, baseName.c_str()) == location)
                return elementCount;
            continue;
        }

        const std::string prefix = baseName.substr(0, suffix);
        const std::string tail = baseName.substr(suffix + 3);
        for(GLint element = 0; element < arraySize; ++element) {
            std::string elementName = prefix + "[" +
                std::to_string(element) + "]" + tail;
            if(glGetUniformLocation(program, elementName.c_str()) == location)
                return elementCount;
        }
    }
    return 0;
}

size_t VertexAttribElementCount(GLenum pname) {
    switch(pname) {
        case GL_CURRENT_VERTEX_ATTRIB:
            return 4;
        case GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING:
        case GL_VERTEX_ATTRIB_ARRAY_ENABLED:
        case GL_VERTEX_ATTRIB_ARRAY_NORMALIZED:
        case GL_VERTEX_ATTRIB_ARRAY_SIZE:
        case GL_VERTEX_ATTRIB_ARRAY_STRIDE:
        case GL_VERTEX_ATTRIB_ARRAY_TYPE:
#ifdef GL_VERTEX_ATTRIB_ARRAY_DIVISOR_EXT
        case GL_VERTEX_ATTRIB_ARRAY_DIVISOR_EXT:
#endif
#ifdef GL_VERTEX_ATTRIB_ARRAY_INTEGER
        case GL_VERTEX_ATTRIB_ARRAY_INTEGER:
#endif
            return 1;
        default:
            return 0;
    }
}

} // namespace

@implementation LC32EAGLContextStateLifetime

- (void)dealloc {
    ForgetDetachedVertexAttribs(_contextKey, 0, nullptr);
    delete _clientArrays;
    _clientArrays = nullptr;
    [super dealloc];
}

@end

@implementation LC32EAGLSharegroupStateLifetime

- (void)dealloc {
    RemoveAuxiliarySharegroupState(_sharegroupKey);
    [super dealloc];
}

@end

extern "C" CGFloat LC32UIKitGuestMainScreenScale(void);

@implementation EAGLContext (LC32EAGLCompatibility)

+ (void)load {
    Class contextClass = self;
    Method storage = class_getInstanceMethod(
        contextClass, @selector(renderbufferStorage:fromDrawable:));
    Method normalizedStorage = class_getInstanceMethod(
        contextClass, @selector(lc32_renderbufferStorage:fromDrawable:));
    if(storage && normalizedStorage) {
        method_exchangeImplementations(storage, normalizedStorage);
    }
}

- (BOOL)lc32_renderbufferStorage:(NSUInteger)target
                    fromDrawable:(id<EAGLDrawable>)drawable {
    CAEAGLLayer *drawableLayer = nil;
    BOOL requestedRGB565 = NO;
    if([(id)drawable isKindOfClass:CAEAGLLayer.class]) {
        drawableLayer = (CAEAGLLayer *)(id)drawable;
        if(self.guest_selfOrNull) {
            /* On a 3x iPhone running a 2x guest canvas, UIKit raises
             * layer.contentsScale to 3x when an EAGLView that implements
             * -drawRect: enters the window, mismatching the scale the guest
             * read from -[UIScreen scale] (Real Racing 2 1.13.03 then deletes
             * and recreates its framebuffer every frame). Keep the layer
             * within the guest's main-screen scale ceiling. */
            const CGFloat guestScale = LC32UIKitGuestMainScreenScale();
            if(guestScale >= 1.0 && std::isfinite(guestScale) &&
                    drawableLayer.contentsScale > guestScale + 0.01) {
                drawableLayer.contentsScale = guestScale;
            }
        }
        NSDictionary *properties = drawableLayer.drawableProperties;
        NSMutableDictionary *normalized =
            [NSMutableDictionary dictionaryWithCapacity:properties.count];
        for(id key in properties) {
            id value = properties[key];
            const BOOL retainedBackingKey =
                [key isEqual:kEAGLDrawablePropertyRetainedBacking] ||
                [key isEqual:@"EAGLDrawablePropertyRetainedBacking"];
            if(retainedBackingKey) {
                if(@available(iOS 26.0, *)) {
                    /*
                     * iOS 26 rejects layer-backed storage whenever the
                     * retained-backing property is present, including the
                     * historically valid @YES value. Retained backing is an
                     * optional hint, so omit it on that runtime.
                     */
                    continue;
                }
                if(![value boolValue]) {
                    /*
                     * Recent Simulator OpenGLES rejects the retained-backing
                     * key even when its value is the native @NO singleton.
                     * Omitting a false value is exactly equivalent.
                     */
                    continue;
                }
            }

            id normalizedKey = key;
            id normalizedValue = value;
            if(retainedBackingKey) {
                normalizedKey = kEAGLDrawablePropertyRetainedBacking;
                normalizedValue = [value boolValue] ? @YES : @NO;
            } else if([key isEqual:@"EAGLDrawablePropertyColorFormat"]) {
                normalizedKey = kEAGLDrawablePropertyColorFormat;
                if([value isEqual:@"EAGLColorFormat8888"] ||
                        [value isEqual:@"EAGLColorFormatRGBA8"]) {
                    normalizedValue = kEAGLColorFormatRGBA8;
                } else if([value isEqual:kEAGLColorFormatRGB565] ||
                        [value isEqual:@"EAGLColorFormat565"] ||
                        [value isEqual:@"EAGLColorFormatRGB565"]) {
                    normalizedValue = kEAGLColorFormatRGB565;
                    requestedRGB565 = YES;
                }
            }
            normalized[normalizedKey] = normalizedValue;
        }
        // Core Animation can keep an equal-valued properties dictionary,
        // retaining the guest's color-format string instead of our native
        // constant. EAGL on iOS 15 compares those values by identity. Force
        // replacement only when normalization changes the color-format object.
        if(properties[kEAGLDrawablePropertyColorFormat] !=
                normalized[kEAGLDrawablePropertyColorFormat]) {
            drawableLayer.drawableProperties = nil;
        }
        drawableLayer.drawableProperties = normalized;
    }

    BOOL result = [self lc32_renderbufferStorage:target
                                    fromDrawable:drawable];
    if(!result && requestedRGB565 && drawableLayer) {
        /*
         * Recent Simulator OpenGLES builds no longer allocate RGB565 layer
         * storage even though the legacy constant remains exported. Old
         * games commonly request it to save memory. Preserve RGB565 where
         * the host still supports it, but promote a rejected request to the
         * universally supported RGBA8 format so the renderbuffer is usable.
         */
        NSMutableDictionary *fallback =
            [drawableLayer.drawableProperties mutableCopy];
        fallback[kEAGLDrawablePropertyColorFormat] =
            kEAGLColorFormatRGBA8;
        drawableLayer.drawableProperties = fallback;
        [fallback release];
        result = [self lc32_renderbufferStorage:target
                                    fromDrawable:drawable];
    }
    result = ReconcileDrawableStorage(self, target, drawable, drawableLayer,
        result);
    if(drawableLayer) {
        GLint width = 0, height = 0;
        if(result) {
            glGetRenderbufferParameteriv(GL_RENDERBUFFER,
                GL_RENDERBUFFER_WIDTH, &width);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER,
                GL_RENDERBUFFER_HEIGHT, &height);
        }
        // UIKit.mm compares it with the layer's view to find a renderer that
        // missed a landscape turn.
        static const void *storageKey = (const void *)sel_registerName(
            "lc32_drawableStorageSize");
        const CGSize storage = CGSizeMake(width, height);
        objc_setAssociatedObject(drawableLayer, storageKey,
            result && width > 0 && height > 0
                ? [NSValue valueWithBytes:&storage objCType:@encode(CGSize)]
                : nil,
            // Atomic: the main thread reads it while a render thread may
            // replace it.
            OBJC_ASSOCIATION_RETAIN);
        const CGRect bounds = drawableLayer.bounds;
        fprintf(stderr, "LC32GL storage %s %dx%d layer=%.0fx%.0f scale=%.2f\n",
            result ? "ok" : "failed", width, height, bounds.size.width,
            bounds.size.height, drawableLayer.contentsScale);
    }
    if(result && drawableLayer && !pthread_main_np()) {
        // Storage publishes the drawable's image queue through Core Animation.
        // Legacy render threads often have no run loop to commit that implicit
        // transaction, leaving valid GL frames invisible. Flush once at storage
        // creation/reallocation, not at every presentRenderbuffer: call.
        [CATransaction flush];
    }
    return result;
}

@end

static uint32_t DispatchOpenGLESCall(uint32_t opcode, uint32_t guestCall,
                                     GLProfileSample *profileSample);

/*
 * Inline dispatch from inside the guest JIT (see dispatchingInline). Only
 * allowed while no deferred guest_free is waiting: those drain on the next
 * call made the ordinary way.
 */
extern "C" bool LC32_OpenGLES_InlineDispatchAllowed(void) {
    return deferredGuestFreeCount.load(std::memory_order_relaxed) == 0;
}

extern "C" uint32_t LC32_OpenGLES_Dispatch(uint32_t opcode,
                                            uint32_t guestCall,
                                            uint32_t);

// Printed by the LC32_PROFILE reporter every few seconds. Opcodes are the
// LC32OpenGLESOp values in GuestFrameworks/OpenGLES/LC32OpenGLESBridge.h.
extern "C" void LC32_OpenGLES_ProfileReport(double seconds) {
    static ProfileOpTiming lastTiming[kProfileOpcodeCount];
    static ProfileStagingTotals lastStaging;
    static double ticksToNs = 0.0;
    static double timerPairNs = 0.0;
    if(ticksToNs == 0.0) {
        mach_timebase_info_data_t tb = {};
        mach_timebase_info(&tb);
        ticksToNs = tb.denom ? ((double)tb.numer / tb.denom) : 1.0;
        uint64_t t0 = mach_absolute_time();
        uint64_t acc = 0;
        for(int i = 0; i < 64; i++) {
            uint64_t a = mach_absolute_time();
            acc += mach_absolute_time() - a;
        }
        (void)acc;
        timerPairNs = (double)(mach_absolute_time() - t0) * ticksToNs / 64.0;
    }

    ProfileOpTiming curTiming[kProfileOpcodeCount];
    for(uint32_t op = 0; op < kProfileOpcodeCount; op++) {
        curTiming[op].calls = profileOpTiming[op].calls.load(std::memory_order_relaxed);
        curTiming[op].totalTicks = profileOpTiming[op].totalTicks.load(std::memory_order_relaxed);
        curTiming[op].nativeCalls = profileOpTiming[op].nativeCalls.load(std::memory_order_relaxed);
        curTiming[op].nativeDriverTicks = profileOpTiming[op].nativeDriverTicks.load(std::memory_order_relaxed);
    }
    ProfileStagingTotals curStaging;
    curStaging.draws = profileStagingTotals.draws.load(std::memory_order_relaxed);
    curStaging.arrays = profileStagingTotals.arrays.load(std::memory_order_relaxed);
    curStaging.zeroCopyArrays = profileStagingTotals.zeroCopyArrays.load(std::memory_order_relaxed);
    curStaging.bytes = profileStagingTotals.bytes.load(std::memory_order_relaxed);
    curStaging.copiedBytes = profileStagingTotals.copiedBytes.load(std::memory_order_relaxed);
    curStaging.setupTicks = profileStagingTotals.setupTicks.load(std::memory_order_relaxed);
    curStaging.copyTicks = profileStagingTotals.copyTicks.load(std::memory_order_relaxed);
    curStaging.glStateTicks = profileStagingTotals.glStateTicks.load(std::memory_order_relaxed);

    struct OpWindow {
        uint64_t calls;
        uint32_t op;
        uint64_t totalTicks;
        uint64_t nativeCalls;
        uint64_t nativeDriverTicks;
    };
    std::vector<OpWindow> rates;
    std::string objects;
    uint64_t windowAllCalls = 0;
    uint64_t windowSplitOpCalls = 0;
    double exactAllTotalNs = 0.0;
    double exactSplitTotalNs = 0.0;
    double exactSplitNativeNs = 0.0;
    for(uint32_t op = 0; op < kProfileOpcodeCount; op++) {
        const uint64_t dCalls = curTiming[op].calls - lastTiming[op].calls;
        const uint64_t dTotal =
            curTiming[op].totalTicks - lastTiming[op].totalTicks;
        const uint64_t dNativeCalls =
            curTiming[op].nativeCalls - lastTiming[op].nativeCalls;
        const uint64_t dNativeDriver =
            curTiming[op].nativeDriverTicks - lastTiming[op].nativeDriverTicks;
        lastTiming[op] = curTiming[op];
        if(dCalls) {
            const double opTotalNs = (double)dTotal * ticksToNs;
            windowAllCalls += dCalls;
            exactAllTotalNs += opTotalNs;
            rates.push_back({dCalls, op, dTotal, dNativeCalls, dNativeDriver});
            if(dNativeCalls) {
                const double opNativeNs =
                    std::min(opTotalNs, (double)dNativeDriver * ticksToNs);
                windowSplitOpCalls += dCalls;
                exactSplitTotalNs += opTotalNs;
                exactSplitNativeNs += opNativeNs;
            }
        }
        const uint64_t named = profileOpObjects[op].load(std::memory_order_relaxed);
        if(named) objects += " #" + std::to_string(op) + "=" + std::to_string(named);
    }
    std::sort(rates.begin(), rates.end(), [](const OpWindow &a, const OpWindow &b) {
        return a.calls > b.calls;
    });
    std::string top;
    for(size_t i = 0; i < rates.size() && i < 14; i++)
        top += " #" + std::to_string(rates[i].op) + " " +
            std::to_string((uint64_t)(rates[i].calls / seconds)) + "/s";
    fprintf(stderr, "LC32PROF   GL calls:%s\n", top.c_str());
    // The slowest ones: a call that waits for the GPU is rarely a frequent one.
    std::vector<OpWindow> slowest = rates;
    std::sort(slowest.begin(), slowest.end(),
        [](const OpWindow &a, const OpWindow &b) {
            return a.totalTicks > b.totalTicks;
        });
    std::string times;
    for(size_t i = 0; i < slowest.size() && i < 6; i++) {
        char item[64];
        snprintf(item, sizeof(item), " #%u %.1fms/%.0f", slowest[i].op,
            (double)slowest[i].totalTicks * ticksToNs / 1e6 / seconds,
            slowest[i].calls / seconds);
        times += item;
    }
    fprintf(stderr, "LC32PROF   GL time:%s\n", times.c_str());
    fprintf(stderr, "LC32PROF   GL objects named since launch:%s\n", objects.c_str());
    if(windowAllCalls && seconds > 0.0) {
        const double splitOpPct =
            100.0 * (double)windowSplitOpCalls / (double)windowAllCalls;
        const double splitBridgeNs =
            std::max(0.0, exactSplitTotalNs - exactSplitNativeNs);
        const double bridgeNsPerCall = windowSplitOpCalls
            ? (splitBridgeNs / (double)windowSplitOpCalls) : 0.0;
        fprintf(stderr,
            "LC32PROF   GL split (split-ops %.0f%% of %.0f/s): "
            "all-tot %.1fms/s; split tot %.1fms/s, nat %.1fms/s, "
            "bridge %.1fms/s (%.0f ns/call; timer ~%.0fns)\n",
            splitOpPct, windowAllCalls / seconds,
            exactAllTotalNs / 1e6 / seconds,
            exactSplitTotalNs / 1e6 / seconds,
            exactSplitNativeNs / 1e6 / seconds,
            splitBridgeNs / 1e6 / seconds,
            bridgeNsPerCall,
            timerPairNs);
        std::string breakdown;
        size_t printed = 0;
        for(const OpWindow &w : rates) {
            const double totNs =
                (double)w.totalTicks * ticksToNs / (double)w.calls;
            char item[96];
            if(w.nativeCalls) {
                const double natNs = std::min(totNs,
                    (double)w.nativeDriverTicks * ticksToNs / (double)w.calls);
                const double brNs = std::max(0.0, totNs - natNs);
                snprintf(item, sizeof(item), " #%u %.0f=%.0f+%.0f",
                    w.op, totNs, natNs, brNs);
            } else {
                snprintf(item, sizeof(item), " #%u %.0f(tot)", w.op, totNs);
            }
            breakdown += item;
            if(++printed >= 8) break;
        }
        if(!breakdown.empty()) {
            fprintf(stderr,
                "LC32PROF   GL ns/call (tot=nat+br):%s\n", breakdown.c_str());
        }
    }
    const uint64_t dStDraws = curStaging.draws - lastStaging.draws;
    const uint64_t dStArrays = curStaging.arrays - lastStaging.arrays;
    const uint64_t dStZeroCopy =
        curStaging.zeroCopyArrays - lastStaging.zeroCopyArrays;
    const uint64_t dStBytes = curStaging.bytes - lastStaging.bytes;
    const uint64_t dStCopiedBytes =
        curStaging.copiedBytes - lastStaging.copiedBytes;
    const uint64_t dStSetup = curStaging.setupTicks - lastStaging.setupTicks;
    const uint64_t dStCopy = curStaging.copyTicks - lastStaging.copyTicks;
    const uint64_t dStGLState =
        curStaging.glStateTicks - lastStaging.glStateTicks;
    lastStaging = curStaging;
    if(dStDraws && seconds > 0.0) {
        const double setupNs = (double)dStSetup * ticksToNs;
        const double copyNs = (double)dStCopy * ticksToNs;
        const double glStateNs = (double)dStGLState * ticksToNs;
        const double totNs = setupNs + copyNs + glStateNs;
        const double zcPct = dStArrays
            ? 100.0 * (double)dStZeroCopy / (double)dStArrays
            : 0.0;
        fprintf(stderr,
            "LC32PROF   GL staging: %.0f draws/s (%.1f arrays/draw, "
            "%.0f%% zc, %.2f MB/s [%.2f copied], %.1f KB/draw): tot %.2fms/s = setup %.2f + "
            "copy %.2f + glstate %.2f (%.0f ns/draw: %.0f+%.0f+%.0f)\n",
            (double)dStDraws / seconds,
            (double)dStArrays / (double)dStDraws,
            zcPct,
            (double)dStBytes / (1024.0 * 1024.0) / seconds,
            (double)dStCopiedBytes / (1024.0 * 1024.0) / seconds,
            (double)dStBytes / 1024.0 / (double)dStDraws,
            totNs / 1e6 / seconds,
            setupNs / 1e6 / seconds,
            copyNs / 1e6 / seconds,
            glStateNs / 1e6 / seconds,
            totNs / (double)dStDraws,
            setupNs / (double)dStDraws,
            copyNs / (double)dStDraws,
            glStateNs / (double)dStDraws);
    }
}

extern "C" uint32_t LC32_OpenGLES_DispatchInline(uint32_t opcode,
                                                  uint32_t guestCall,
                                                  uint32_t stack) {
    dispatchingInline = true;
    const uint32_t result = LC32_OpenGLES_Dispatch(opcode, guestCall, stack);
    dispatchingInline = false;
    return result;
}

/*
 * Calls that show nothing by themselves. A loop that only makes these and
 * yields is idling (Modern Combat 2 behind its intro movie), not rendering.
 */
static bool IsEmptyFrameOpcode(uint32_t opcode) {
    switch(opcode) {
        case LC32OpenGLESOpGetError:
        case LC32OpenGLESOpClear:
        case LC32OpenGLESOpClearColor:
        case LC32OpenGLESOpClearDepthf:
        case LC32OpenGLESOpClearStencil:
        case LC32OpenGLESOpColorMask:
        case LC32OpenGLESOpDepthMask:
        case LC32OpenGLESOpStencilMask:
        case LC32OpenGLESOpFlush:
        case LC32OpenGLESOpFinish:
        case LC32OpenGLESOpScissor:
        case LC32OpenGLESOpViewport:
            return true;
        default:
            return false;
    }
}

static void NoteGLCallForYield(uint32_t opcode, uint64_t start) {
    if(start) LC32GuestYieldNoteEmptyGL(mach_absolute_time() - start);
    else if(!IsEmptyFrameOpcode(opcode)) LC32GuestYieldNoteWork();
}

extern "C" uint32_t LC32_OpenGLES_Dispatch(uint32_t opcode,
                                            uint32_t guestCall,
                                            uint32_t) {
    LC32Launch::Sample launchSample(LC32Launch::Work::GL);
    // Only these can take long; the driver's time is not the guest's.
    const uint64_t emptyStart = opcode == LC32OpenGLESOpClear ||
        opcode == LC32OpenGLESOpFlush || opcode == LC32OpenGLESOpFinish
            ? mach_absolute_time() : 0;
    // Guest pthreads (MC4 renders on one) have a single host autorelease
    // pool that is only drained when the thread exits, so anything the GL
    // driver autoreleases would pile up for the whole session. GL calls
    // return no objects, so drain per call.
    if(__builtin_expect(!LC32ProfileActive, 1)) {
        uint32_t result = 0;
        @autoreleasepool {
            result = DispatchOpenGLESCall(opcode, guestCall, nullptr);
        }
        NoteGLCallForYield(opcode, emptyStart);
        return result;
    }
    GLProfileSample sample;
    const uint64_t start = mach_absolute_time();
    uint32_t result = 0;
    @autoreleasepool {
        result = DispatchOpenGLESCall(opcode, guestCall, &sample);
    }
    const uint64_t totalTicks = mach_absolute_time() - start;
    NoteGLCallForYield(opcode, emptyStart);
    LC32ProfileAddGL(totalTicks);
    if(opcode < kProfileOpcodeCount) {
        const uint64_t clampedNative = sample.nativeRecorded
            ? std::min(sample.nativeTicks, totalTicks) : 0;
        ProfileOpTimingAtomic &slot = profileOpTiming[opcode];
        slot.calls.fetch_add(1, std::memory_order_relaxed);
        slot.totalTicks.fetch_add(totalTicks, std::memory_order_relaxed);
        if(sample.nativeRecorded) {
            slot.nativeCalls.fetch_add(1, std::memory_order_relaxed);
            slot.nativeDriverTicks.fetch_add(clampedNative, std::memory_order_relaxed);
        }
        if(sample.stagingRecorded && sample.nativeRecorded) {
            profileStagingTotals.draws.fetch_add(1, std::memory_order_relaxed);
            profileStagingTotals.arrays.fetch_add(sample.stagingArrays, std::memory_order_relaxed);
            profileStagingTotals.zeroCopyArrays.fetch_add(sample.stagingZeroCopyArrays, std::memory_order_relaxed);
            profileStagingTotals.bytes.fetch_add(sample.stagingBytes, std::memory_order_relaxed);
            profileStagingTotals.copiedBytes.fetch_add(sample.stagingCopiedBytes, std::memory_order_relaxed);
            profileStagingTotals.setupTicks.fetch_add(sample.stagingSetupTicks, std::memory_order_relaxed);
            profileStagingTotals.copyTicks.fetch_add(sample.stagingCopyTicks, std::memory_order_relaxed);
            profileStagingTotals.glStateTicks.fetch_add(sample.stagingGLStateTicks, std::memory_order_relaxed);
        }
    }
    return result;
}

static uint32_t DispatchOpenGLESCall(uint32_t opcode, uint32_t guestCall,
                                     GLProfileSample *profileSample) {
    struct BridgeOpcodeScope {
        uint32_t previous;
        explicit BridgeOpcodeScope(uint32_t current) : previous(bridgeOpcode) {
            bridgeOpcode = current;
        }
        ~BridgeOpcodeScope() { bridgeOpcode = previous; }
    } opcodeScope(opcode);
    LC32OpenGLESCall call;
    if(!ReadCall(guestCall, call)) return 0;
    DrainDeferredGuestMappingFrees();

#define REQUIRE(count) do { if(!RequireSlots(call, (count))) return 0; } while(0)
#define U(index) SlotU32(call, (index))
#define Q(index) SlotU64(call, (index))
#define I(index) SlotI32(call, (index))
#define F(index) SlotFloat(call, (index))

    switch(static_cast<LC32OpenGLESOpcode>(opcode)) {
        case LC32OpenGLESOpEAGLGetVersion: {
            REQUIRE(2);
            unsigned int major = 0, minor = 0;
            EAGLGetVersion(&major, &minor);
            if(U(0)) WriteGuestArray(U(0), &major, 1);
            if(U(1)) WriteGuestArray(U(1), &minor, 1);
            return 0;
        }
        case LC32OpenGLESOpGetStringLength: {
            REQUIRE(1);
            std::string value;
            if(!GuestGLString(U(0), value)) return 0;
            size_t length = value.size() + 1;
            return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
        }
        case LC32OpenGLESOpGetStringCopy: {
            REQUIRE(3);
            std::string value;
            if(!GuestGLString(U(0), value)) return 0;
            size_t length = value.size() + 1;
            if(length > U(2) || length > UINT32_MAX ||
               !WriteGuestBytes(U(1), value.c_str(), length)) return 0;
            return static_cast<uint32_t>(length);
        }
        case LC32OpenGLESOpGetError: {
            REQUIRE(0);
            if(bridgeError != GL_NO_ERROR) {
                GLenum result = bridgeError;
                bridgeError = GL_NO_ERROR;
                return result;
            }
            return glGetError();
        }
        case LC32OpenGLESOpGetIntegerv:
            return DispatchStateGetter<GLint>(call, profileSample,
                [](GLenum pname, GLint *values) { glGetIntegerv(pname, values); });
        case LC32OpenGLESOpGetBooleanv:
            return DispatchStateGetter<GLboolean>(call, profileSample,
                [](GLenum pname, GLboolean *values) { glGetBooleanv(pname, values); });
        case LC32OpenGLESOpGetFloatv:
            return DispatchStateGetter<GLfloat>(call, profileSample,
                [](GLenum pname, GLfloat *values) { glGetFloatv(pname, values); });
        case LC32OpenGLESOpGetFixedv:
            return DispatchStateGetter<GLfixed>(call, profileSample,
                [](GLenum pname, GLfixed *values) { glGetFixedv(pname, values); });
        case LC32OpenGLESOpActiveTexture: REQUIRE(1); LC32_GL_TIME_NATIVE(glActiveTexture(U(0))); return 0;
        case LC32OpenGLESOpActiveShaderProgramEXT:
            REQUIRE(2); glActiveShaderProgramEXT(U(0), U(1)); return 0;
        case LC32OpenGLESOpAttachShader: REQUIRE(2); glAttachShader(U(0), U(1)); return 0;
        case LC32OpenGLESOpBeginQueryEXT:
            REQUIRE(2); glBeginQueryEXT(U(0), U(1)); return 0;
        case LC32OpenGLESOpBeginTransformFeedback:
            REQUIRE(1); glBeginTransformFeedback(U(0)); return 0;
        case LC32OpenGLESOpBindBuffer: REQUIRE(2); LC32_GL_TIME_NATIVE(glBindBuffer(U(0), U(1))); return 0;
        case LC32OpenGLESOpBindBufferBase:
            REQUIRE(3); glBindBufferBase(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpBindBufferRange:
            REQUIRE(5); glBindBufferRange(U(0), U(1), U(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpBindFramebuffer:
            REQUIRE(2);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glBindFramebufferOES(U(0), U(1)));
            else
                LC32_GL_TIME_NATIVE(glBindFramebuffer(U(0), U(1)));
            return 0;
        case LC32OpenGLESOpBindRenderbuffer:
            REQUIRE(2);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glBindRenderbufferOES(U(0), U(1)));
            else
                LC32_GL_TIME_NATIVE(glBindRenderbuffer(U(0), U(1)));
            return 0;
        case LC32OpenGLESOpBindTexture: REQUIRE(2); LC32_GL_TIME_NATIVE(glBindTexture(U(0), U(1))); return 0;
        case LC32OpenGLESOpBindProgramPipelineEXT:
            REQUIRE(1); glBindProgramPipelineEXT(U(0)); return 0;
        case LC32OpenGLESOpBindSampler:
            REQUIRE(2); glBindSampler(U(0), U(1)); return 0;
        case LC32OpenGLESOpBindTransformFeedback:
            REQUIRE(2); glBindTransformFeedback(U(0), U(1)); return 0;
        case LC32OpenGLESOpBindVertexArrayOES:
            REQUIRE(1);
            LC32_GL_TIME_NATIVE(glBindVertexArrayOES(U(0)));
            {
                GLint bound = 0;
                glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &bound);
                if(static_cast<GLuint>(bound) == U(0))
                    SetCurrentVertexArray(U(0));
            }
            return 0;
        case LC32OpenGLESOpBlendColor: REQUIRE(4); glBlendColor(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpBlendEquation:
            REQUIRE(1);
            if(CurrentContextIsES1())
                glBlendEquationOES(U(0));
            else
                glBlendEquation(U(0));
            return 0;
        case LC32OpenGLESOpBlendEquationSeparate:
            REQUIRE(2);
            if(CurrentContextIsES1())
                glBlendEquationSeparateOES(U(0), U(1));
            else
                glBlendEquationSeparate(U(0), U(1));
            return 0;
        case LC32OpenGLESOpBlendFunc: REQUIRE(2); LC32_GL_TIME_NATIVE(glBlendFunc(U(0), U(1))); return 0;
        case LC32OpenGLESOpBlendFuncSeparate:
            REQUIRE(4);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glBlendFuncSeparateOES(U(0), U(1), U(2), U(3)));
            else
                LC32_GL_TIME_NATIVE(glBlendFuncSeparate(U(0), U(1), U(2), U(3)));
            return 0;
        case LC32OpenGLESOpBlitFramebuffer:
            REQUIRE(10);
            LC32_GL_TIME_NATIVE(glBlitFramebuffer(I(0), I(1), I(2), I(3), I(4), I(5), I(6),
                I(7), U(8), U(9)));
            return 0;
        case LC32OpenGLESOpCheckFramebufferStatus:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glCheckFramebufferStatusOES(U(0))
                : glCheckFramebufferStatus(U(0));
        case LC32OpenGLESOpClientWaitSyncAPPLE: {
            REQUIRE(3);
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return GL_WAIT_FAILED_APPLE;
            }
            GLenum waitResult = GL_WAIT_FAILED_APPLE;
            LC32_GL_TIME_NATIVE(
                waitResult = glClientWaitSyncAPPLE(sync, U(1), Q(2)));
            return waitResult;
        }
        case LC32OpenGLESOpClear: REQUIRE(1); LC32_GL_TIME_NATIVE(glClear(U(0))); return 0;
        case LC32OpenGLESOpClearBufferfi:
            REQUIRE(4); glClearBufferfi(U(0), I(1), F(2), I(3)); return 0;
        case LC32OpenGLESOpClearColor: REQUIRE(4); glClearColor(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpClearDepthf: REQUIRE(1); glClearDepthf(F(0)); return 0;
        case LC32OpenGLESOpClearStencil: REQUIRE(1); glClearStencil(I(0)); return 0;
        case LC32OpenGLESOpColorMask: REQUIRE(4); LC32_GL_TIME_NATIVE(glColorMask(U(0), U(1), U(2), U(3))); return 0;
        case LC32OpenGLESOpCompileShader: REQUIRE(1); LC32_GL_TIME_NATIVE(glCompileShader(U(0))); return 0;
        case LC32OpenGLESOpCopyTexImage2D:
            REQUIRE(8);
            LC32_GL_TIME_NATIVE(glCopyTexImage2D(U(0), I(1), U(2), I(3), I(4), I(5), I(6), I(7)));
            NoteTexture2DSize(U(0), I(1), I(5), I(6));
            return 0;
        case LC32OpenGLESOpCopyTexSubImage2D: REQUIRE(8); LC32_GL_TIME_NATIVE(glCopyTexSubImage2D(U(0), I(1), I(2), I(3), I(4), I(5), I(6), I(7))); return 0;
        case LC32OpenGLESOpCopyBufferSubData: {
            REQUIRE(5);
            GLuint dstBuffer = 0;
            const bool hasDst = BoundBuffer(U(1), dstBuffer);
            const uintptr_t sharegroupKey =
                hasDst ? CurrentGLSharegroupKey() : 0;
            if(hasDst) ForgetElementRanges(sharegroupKey, dstBuffer);
            {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                glCopyBufferSubData(U(0), U(1), I(2), I(3), I(4));
                if(hasDst) ForgetElementRanges(sharegroupKey, dstBuffer);
            }
            return 0;
        }
        case LC32OpenGLESOpCopyTexSubImage3D:
            REQUIRE(9); glCopyTexSubImage3D(U(0), I(1), I(2), I(3), I(4),
                I(5), I(6), I(7), I(8)); return 0;
        case LC32OpenGLESOpCopyTextureLevelsAPPLE:
            REQUIRE(4); glCopyTextureLevelsAPPLE(U(0), U(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpCreateProgram: REQUIRE(0); return glCreateProgram();
        case LC32OpenGLESOpCreateShader: REQUIRE(1); return glCreateShader(U(0));
        case LC32OpenGLESOpCullFace: REQUIRE(1); glCullFace(U(0)); return 0;
        case LC32OpenGLESOpDeleteBuffers:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *values) {
                    const uintptr_t sharegroupKey =
                        CurrentGLSharegroupKey();
                    for(GLsizei index = 0; index < n; ++index) {
                        uint32_t guestPointer = 0;
                        {
                            std::lock_guard<std::mutex> lock(
                                mappedBufferMutex);
                            GLAttribCheckNoteDelete(values[index]);
                            RememberDetachedVertexAttribs(values[index]);
                            LC32_GL_TIME_NATIVE(
                                glDeleteBuffers(1, values + index));
                            ForgetElementRanges(sharegroupKey, values[index]);
                            guestPointer = RetireMappedBufferLocked(
                                sharegroupKey, values[index]);
                        }
                        ReleaseGuestMappingPointer(guestPointer);
                    }
                });
        case LC32OpenGLESOpDeleteFramebuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectInputArray(call,
                    [profileSample](GLsizei n, const GLuint *v) {
                        LC32_GL_TIME_NATIVE(glDeleteFramebuffersOES(n, v));
                    });
            }
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteFramebuffers(n, v));
                });
        case LC32OpenGLESOpDeleteRenderbuffers:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    ForgetDrawableRenderbuffers(n, v);
                    if(CurrentContextIsES1())
                        LC32_GL_TIME_NATIVE(glDeleteRenderbuffersOES(n, v));
                    else
                        LC32_GL_TIME_NATIVE(glDeleteRenderbuffers(n, v));
                });
        case LC32OpenGLESOpDeleteTextures:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteTextures(n, v));
                    ForgetNpotTextures(CurrentGLSharegroupKey(), n, v);
                });
        case LC32OpenGLESOpDeleteProgramPipelinesEXT:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteProgramPipelinesEXT(n, v));
                });
        case LC32OpenGLESOpDeleteQueriesEXT:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteQueriesEXT(n, v));
                });
        case LC32OpenGLESOpDeleteSamplers:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteSamplers(n, v));
                });
        case LC32OpenGLESOpDeleteTransformFeedbacks:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteTransformFeedbacks(n, v));
                });
        case LC32OpenGLESOpDeleteVertexArraysOES:
            return DispatchObjectInputArray(call,
                [profileSample](GLsizei n, const GLuint *v) {
                    LC32_GL_TIME_NATIVE(glDeleteVertexArraysOES(n, v));
                    ForgetDetachedVertexAttribs(CurrentGLContextKey(), n, v);
                    ForgetVertexArrayStates(n, v);
                });
        case LC32OpenGLESOpDeleteProgram:
            REQUIRE(1);
            ForgetProgramAttributes(U(0));
            glDeleteProgram(U(0));
            ForgetProgramAttributes(U(0));
            return 0;
        case LC32OpenGLESOpDeleteShader: REQUIRE(1); glDeleteShader(U(0)); return 0;
        case LC32OpenGLESOpDeleteSyncAPPLE: {
            REQUIRE(1);
            if(!U(0)) return 0;
            GLsync sync = TakeSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            glDeleteSyncAPPLE(sync);
            return 0;
        }
        case LC32OpenGLESOpDepthFunc: REQUIRE(1); glDepthFunc(U(0)); return 0;
        case LC32OpenGLESOpDepthMask: REQUIRE(1); LC32_GL_TIME_NATIVE(glDepthMask(U(0))); return 0;
        case LC32OpenGLESOpDepthRangef: REQUIRE(2); glDepthRangef(F(0), F(1)); return 0;
        case LC32OpenGLESOpDetachShader: REQUIRE(2); glDetachShader(U(0), U(1)); return 0;
        case LC32OpenGLESOpDisable: REQUIRE(1); LC32_GL_TIME_NATIVE(glDisable(U(0))); return 0;
        case LC32OpenGLESOpDisableVertexAttribArray:
            REQUIRE(1);
            LC32_GL_TIME_NATIVE(glDisableVertexAttribArray(U(0)));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribArrayEnabled(U(0), false);
            return 0;
        case LC32OpenGLESOpDrawArrays: {
            REQUIRE(3);
            DetachedVertexAttribDrawGuard detachedAttribs;
            const int32_t first = I(1);
            const int32_t count = I(2);
            if(first < 0 || count < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(count == 0) {
                LC32_GL_TIME_NATIVE(glDrawArrays(U(0), first, count));
                return 0;
            }
            const size_t maximumIndex = static_cast<size_t>(first) +
                static_cast<size_t>(count) - 1;
            LC32EAGLContextStateLifetime *lifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            ScopedDrawStagingScratch scratch;
            if(!StageClientArrays(lifetime, maximumIndex, scratch,
                                  profileSample)) return 0;
            if(GLAttribCheckSkipsDraw("DrawArrays")) return 0;
            LC32_GL_TIME_NATIVE(glDrawArrays(U(0), first, count));
            return 0;
        }
        case LC32OpenGLESOpDrawArraysInstancedEXT: {
            REQUIRE(4);
            DetachedVertexAttribDrawGuard detachedAttribs;
            const int32_t first = I(1);
            const int32_t count = I(2);
            const int32_t instanceCount = I(3);
            if(first < 0 || count < 0 || instanceCount < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(!count || !instanceCount) {
                LC32_GL_TIME_NATIVE(glDrawArraysInstancedEXT(U(0), first, count, instanceCount));
                return 0;
            }
            const size_t maximumIndex = static_cast<size_t>(first) +
                static_cast<size_t>(count) - 1;
            LC32EAGLContextStateLifetime *lifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            ScopedDrawStagingScratch scratch;
            if(!StageClientArrays(lifetime, maximumIndex,
                    static_cast<size_t>(instanceCount), scratch, nullptr,
                    profileSample)) return 0;
            LC32_GL_TIME_NATIVE(glDrawArraysInstancedEXT(U(0), first, count, instanceCount));
            return 0;
        }
        case LC32OpenGLESOpEnable: REQUIRE(1); LC32_GL_TIME_NATIVE(glEnable(U(0))); return 0;
        case LC32OpenGLESOpEnableVertexAttribArray:
            REQUIRE(1);
            LC32_GL_TIME_NATIVE(glEnableVertexAttribArray(U(0)));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribArrayEnabled(U(0), true);
            return 0;
        case LC32OpenGLESOpEndQueryEXT:
            REQUIRE(1); glEndQueryEXT(U(0)); return 0;
        case LC32OpenGLESOpEndTransformFeedback:
            REQUIRE(0);
            glEndTransformFeedback();
            ForgetElementRangesForTransformFeedback(CurrentGLSharegroupKey());
            return 0;
        case LC32OpenGLESOpFinish: REQUIRE(0); LC32_GL_TIME_NATIVE(glFinish()); return 0;
        case LC32OpenGLESOpFenceSyncAPPLE: {
            REQUIRE(2);
            GLsync sync = glFenceSyncAPPLE(U(0), U(1));
            if(!sync) return 0;
            const uint32_t token = PublishSync(sync);
            if(!token) {
                glDeleteSyncAPPLE(sync);
                SetBridgeError(GL_OUT_OF_MEMORY);
            }
            return token;
        }
        case LC32OpenGLESOpFlush: REQUIRE(0); LC32_GL_TIME_NATIVE(glFlush()); return 0;
        case LC32OpenGLESOpFramebufferRenderbuffer:
            REQUIRE(4);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glFramebufferRenderbufferOES(
                    U(0), U(1), U(2), U(3)));
            else
                LC32_GL_TIME_NATIVE(glFramebufferRenderbuffer(U(0), U(1), U(2), U(3)));
            return 0;
        case LC32OpenGLESOpFramebufferTexture2D:
            REQUIRE(5);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glFramebufferTexture2DOES(
                    U(0), U(1), U(2), U(3), I(4)));
            else
                LC32_GL_TIME_NATIVE(glFramebufferTexture2D(
                    U(0), U(1), U(2), U(3), I(4)));
            return 0;
        case LC32OpenGLESOpFramebufferTextureLayer:
            REQUIRE(5); glFramebufferTextureLayer(U(0), U(1), U(2), I(3),
                I(4)); return 0;
        case LC32OpenGLESOpFrontFace: REQUIRE(1); glFrontFace(U(0)); return 0;
        case LC32OpenGLESOpGenBuffers:
            return DispatchObjectOutputArray(call, profileSample, [](GLsizei n, GLuint *v) { glGenBuffers(n, v); });
        case LC32OpenGLESOpGenFramebuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectOutputArray(call, profileSample,
                    [](GLsizei n, GLuint *v) {
                        glGenFramebuffersOES(n, v);
                    });
            }
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenFramebuffers(n, v); });
        case LC32OpenGLESOpGenRenderbuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectOutputArray(call, profileSample,
                    [](GLsizei n, GLuint *v) {
                        glGenRenderbuffersOES(n, v);
                    });
            }
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenRenderbuffers(n, v); });
        case LC32OpenGLESOpGenTextures:
            return DispatchObjectOutputArray(call, profileSample, [](GLsizei n, GLuint *v) { glGenTextures(n, v); });
        case LC32OpenGLESOpGenProgramPipelinesEXT:
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenProgramPipelinesEXT(n, v); });
        case LC32OpenGLESOpGenQueriesEXT:
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenQueriesEXT(n, v); });
        case LC32OpenGLESOpGenSamplers:
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenSamplers(n, v); });
        case LC32OpenGLESOpGenTransformFeedbacks:
            return DispatchObjectOutputArray(call, profileSample,
                [](GLsizei n, GLuint *v) { glGenTransformFeedbacks(n, v); });
        case LC32OpenGLESOpGenVertexArraysOES:
            return DispatchObjectOutputArray(call, profileSample, [](GLsizei n, GLuint *v) { glGenVertexArraysOES(n, v); });
        case LC32OpenGLESOpGenerateMipmap:
            REQUIRE(1);
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glGenerateMipmapOES(U(0)));
            else
                LC32_GL_TIME_NATIVE(glGenerateMipmap(U(0)));
            return 0;
        case LC32OpenGLESOpHint: REQUIRE(2); glHint(U(0), U(1)); return 0;
        case LC32OpenGLESOpIsBuffer: REQUIRE(1); return glIsBuffer(U(0));
        case LC32OpenGLESOpIsEnabled: REQUIRE(1); return glIsEnabled(U(0));
        case LC32OpenGLESOpIsFramebuffer:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glIsFramebufferOES(U(0)) : glIsFramebuffer(U(0));
        case LC32OpenGLESOpIsProgram: REQUIRE(1); return glIsProgram(U(0));
        case LC32OpenGLESOpIsRenderbuffer:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glIsRenderbufferOES(U(0)) : glIsRenderbuffer(U(0));
        case LC32OpenGLESOpIsShader: REQUIRE(1); return glIsShader(U(0));
        case LC32OpenGLESOpIsTexture: REQUIRE(1); return glIsTexture(U(0));
        case LC32OpenGLESOpIsProgramPipelineEXT:
            REQUIRE(1); return glIsProgramPipelineEXT(U(0));
        case LC32OpenGLESOpIsQueryEXT:
            REQUIRE(1); return glIsQueryEXT(U(0));
        case LC32OpenGLESOpIsSampler:
            REQUIRE(1); return glIsSampler(U(0));
        case LC32OpenGLESOpIsTransformFeedback:
            REQUIRE(1); return glIsTransformFeedback(U(0));
        case LC32OpenGLESOpIsVertexArrayOES:
            REQUIRE(1); return glIsVertexArrayOES(U(0));
        case LC32OpenGLESOpIsSyncAPPLE: {
            REQUIRE(1);
            GLsync sync = LookupSync(U(0));
            return sync ? glIsSyncAPPLE(sync) : GL_FALSE;
        }
        case LC32OpenGLESOpLineWidth: REQUIRE(1); glLineWidth(F(0)); return 0;
        case LC32OpenGLESOpLinkProgram:
            REQUIRE(1);
            ForgetProgramAttributes(U(0));
            LC32_GL_TIME_NATIVE(glLinkProgram(U(0)));
            ForgetProgramAttributes(U(0));
            return 0;
        case LC32OpenGLESOpPixelStorei: REQUIRE(2); glPixelStorei(U(0), I(1)); return 0;
        case LC32OpenGLESOpPauseTransformFeedback:
            REQUIRE(0);
            glPauseTransformFeedback();
            ForgetElementRangesForTransformFeedback(CurrentGLSharegroupKey());
            return 0;
        case LC32OpenGLESOpPolygonOffset: REQUIRE(2); glPolygonOffset(F(0), F(1)); return 0;
        case LC32OpenGLESOpPopGroupMarkerEXT:
            REQUIRE(0); glPopGroupMarkerEXT(); return 0;
        case LC32OpenGLESOpProgramParameteriEXT:
            REQUIRE(3); glProgramParameteriEXT(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpProgramUniform1fEXT:
            REQUIRE(3); glProgramUniform1fEXT(U(0), I(1), F(2)); return 0;
        case LC32OpenGLESOpProgramUniform2fEXT:
            REQUIRE(4); glProgramUniform2fEXT(U(0), I(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpProgramUniform3fEXT:
            REQUIRE(5); glProgramUniform3fEXT(U(0), I(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpProgramUniform4fEXT:
            REQUIRE(6); glProgramUniform4fEXT(U(0), I(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpProgramUniform1iEXT:
            REQUIRE(3); glProgramUniform1iEXT(U(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpProgramUniform2iEXT:
            REQUIRE(4); glProgramUniform2iEXT(U(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpProgramUniform3iEXT:
            REQUIRE(5); glProgramUniform3iEXT(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpProgramUniform4iEXT:
            REQUIRE(6); glProgramUniform4iEXT(U(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpProgramUniform1uiEXT:
            REQUIRE(3); glProgramUniform1uiEXT(U(0), I(1), U(2)); return 0;
        case LC32OpenGLESOpProgramUniform2uiEXT:
            REQUIRE(4); glProgramUniform2uiEXT(U(0), I(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpProgramUniform3uiEXT:
            REQUIRE(5); glProgramUniform3uiEXT(U(0), I(1), U(2), U(3), U(4)); return 0;
        case LC32OpenGLESOpProgramUniform4uiEXT:
            REQUIRE(6); glProgramUniform4uiEXT(U(0), I(1), U(2), U(3), U(4), U(5)); return 0;
        case LC32OpenGLESOpReadBuffer:
            REQUIRE(1); glReadBuffer(U(0)); return 0;
        case LC32OpenGLESOpReleaseShaderCompiler: REQUIRE(0); glReleaseShaderCompiler(); return 0;
        case LC32OpenGLESOpRenderbufferStorage:
            REQUIRE(4);
            ForgetBoundDrawableRenderbuffer(U(0));
            if(CurrentContextIsES1())
                LC32_GL_TIME_NATIVE(glRenderbufferStorageOES(U(0), U(1), I(2), I(3)));
            else
                LC32_GL_TIME_NATIVE(glRenderbufferStorage(U(0), U(1), I(2), I(3)));
            return 0;
        case LC32OpenGLESOpRenderbufferStorageMultisampleAPPLE:
            REQUIRE(5);
            ForgetBoundDrawableRenderbuffer(U(0));
            LC32_GL_TIME_NATIVE(glRenderbufferStorageMultisampleAPPLE(U(0), I(1), U(2), I(3), I(4)));
            return 0;
        case LC32OpenGLESOpResolveMultisampleFramebufferAPPLE: REQUIRE(0); LC32_GL_TIME_NATIVE(glResolveMultisampleFramebufferAPPLE()); return 0;
        case LC32OpenGLESOpResumeTransformFeedback:
            REQUIRE(0); glResumeTransformFeedback(); return 0;
        case LC32OpenGLESOpSampleCoverage: REQUIRE(2); glSampleCoverage(F(0), U(1)); return 0;
        case LC32OpenGLESOpSamplerParameterf:
            REQUIRE(3); glSamplerParameterf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpSamplerParameteri:
            REQUIRE(3); glSamplerParameteri(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpScissor: REQUIRE(4); LC32_GL_TIME_NATIVE(glScissor(I(0), I(1), I(2), I(3))); return 0;
        case LC32OpenGLESOpStencilFunc: REQUIRE(3); glStencilFunc(U(0), I(1), U(2)); return 0;
        case LC32OpenGLESOpStencilFuncSeparate: REQUIRE(4); glStencilFuncSeparate(U(0), U(1), I(2), U(3)); return 0;
        case LC32OpenGLESOpStencilMask: REQUIRE(1); glStencilMask(U(0)); return 0;
        case LC32OpenGLESOpStencilMaskSeparate: REQUIRE(2); glStencilMaskSeparate(U(0), U(1)); return 0;
        case LC32OpenGLESOpStencilOp: REQUIRE(3); glStencilOp(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpStencilOpSeparate: REQUIRE(4); glStencilOpSeparate(U(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpTexParameterf: {
            REQUIRE(3);
            const GLfloat value = F(2);
            const GLint mode = static_cast<GLint>(value);
            const GLint hostMode = HostTextureWrap(U(0), U(1), mode);
            glTexParameterf(U(0), U(1),
                hostMode == mode ? value : static_cast<GLfloat>(hostMode));
            return 0;
        }
        case LC32OpenGLESOpTexParameteri:
            REQUIRE(3);
            glTexParameteri(U(0), U(1), HostTextureWrap(U(0), U(1), I(2)));
            return 0;
        case LC32OpenGLESOpTexStorage2DEXT:
            REQUIRE(5);
            glTexStorage2DEXT(U(0), I(1), U(2), I(3), I(4));
            NoteTexture2DSize(U(0), 0, I(3), I(4));
            return 0;
        case LC32OpenGLESOpTexStorage3D:
            REQUIRE(6); glTexStorage3D(U(0), I(1), U(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpUniform1f: REQUIRE(2); LC32_GL_TIME_NATIVE(glUniform1f(I(0), F(1))); return 0;
        case LC32OpenGLESOpUniform1i: REQUIRE(2); LC32_GL_TIME_NATIVE(glUniform1i(I(0), I(1))); return 0;
        case LC32OpenGLESOpUniform2f: REQUIRE(3); LC32_GL_TIME_NATIVE(glUniform2f(I(0), F(1), F(2))); return 0;
        case LC32OpenGLESOpUniform2i: REQUIRE(3); LC32_GL_TIME_NATIVE(glUniform2i(I(0), I(1), I(2))); return 0;
        case LC32OpenGLESOpUniform3f: REQUIRE(4); LC32_GL_TIME_NATIVE(glUniform3f(I(0), F(1), F(2), F(3))); return 0;
        case LC32OpenGLESOpUniform3i: REQUIRE(4); LC32_GL_TIME_NATIVE(glUniform3i(I(0), I(1), I(2), I(3))); return 0;
        case LC32OpenGLESOpUniform4f: REQUIRE(5); LC32_GL_TIME_NATIVE(glUniform4f(I(0), F(1), F(2), F(3), F(4))); return 0;
        case LC32OpenGLESOpUniform4i: REQUIRE(5); LC32_GL_TIME_NATIVE(glUniform4i(I(0), I(1), I(2), I(3), I(4))); return 0;
        case LC32OpenGLESOpUniform1ui:
            REQUIRE(2); LC32_GL_TIME_NATIVE(glUniform1ui(I(0), U(1))); return 0;
        case LC32OpenGLESOpUniform2ui:
            REQUIRE(3); LC32_GL_TIME_NATIVE(glUniform2ui(I(0), U(1), U(2))); return 0;
        case LC32OpenGLESOpUniform3ui:
            REQUIRE(4); LC32_GL_TIME_NATIVE(glUniform3ui(I(0), U(1), U(2), U(3))); return 0;
        case LC32OpenGLESOpUniform4ui:
            REQUIRE(5); LC32_GL_TIME_NATIVE(glUniform4ui(I(0), U(1), U(2), U(3), U(4))); return 0;
        case LC32OpenGLESOpUniformBlockBinding:
            REQUIRE(3); glUniformBlockBinding(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpUseProgram: REQUIRE(1); LC32_GL_TIME_NATIVE(glUseProgram(U(0))); return 0;
        case LC32OpenGLESOpValidateProgram: REQUIRE(1); glValidateProgram(U(0)); return 0;
        case LC32OpenGLESOpUseProgramStagesEXT:
            REQUIRE(3); glUseProgramStagesEXT(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpValidateProgramPipelineEXT:
            REQUIRE(1); glValidateProgramPipelineEXT(U(0)); return 0;
        case LC32OpenGLESOpVertexAttribDivisorEXT:
            REQUIRE(2);
            glVertexAttribDivisorEXT(U(0), U(1));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribDivisor(U(0), U(1));
            return 0;
        case LC32OpenGLESOpWaitSyncAPPLE: {
            REQUIRE(3);
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            glWaitSyncAPPLE(sync, U(1), Q(2));
            return 0;
        }
        case LC32OpenGLESOpVertexAttrib1f: REQUIRE(2); glVertexAttrib1f(U(0), F(1)); return 0;
        case LC32OpenGLESOpVertexAttrib2f: REQUIRE(3); glVertexAttrib2f(U(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpVertexAttrib3f: REQUIRE(4); glVertexAttrib3f(U(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpVertexAttrib4f: REQUIRE(5); glVertexAttrib4f(U(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpVertexAttribI4i:
            REQUIRE(5); glVertexAttribI4i(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpVertexAttribI4ui:
            REQUIRE(5); glVertexAttribI4ui(U(0), U(1), U(2), U(3), U(4)); return 0;
        case LC32OpenGLESOpViewport: REQUIRE(4); LC32_GL_TIME_NATIVE(glViewport(I(0), I(1), I(2), I(3))); return 0;
        case LC32OpenGLESOpAlphaFunc: REQUIRE(2); glAlphaFunc(U(0), F(1)); return 0;
        case LC32OpenGLESOpAlphaFuncx: REQUIRE(2); glAlphaFuncx(U(0), I(1)); return 0;
        case LC32OpenGLESOpClearColorx: REQUIRE(4); glClearColorx(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpClearDepthx: REQUIRE(1); glClearDepthx(I(0)); return 0;
        case LC32OpenGLESOpColor4f: REQUIRE(4); LC32_GL_TIME_NATIVE(glColor4f(F(0), F(1), F(2), F(3))); return 0;
        case LC32OpenGLESOpColor4ub: REQUIRE(4); LC32_GL_TIME_NATIVE(glColor4ub(U(0), U(1), U(2), U(3))); return 0;
        case LC32OpenGLESOpColor4x: REQUIRE(4); glColor4x(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpDepthRangex: REQUIRE(2); glDepthRangex(I(0), I(1)); return 0;
        case LC32OpenGLESOpDisableClientState:
            REQUIRE(1);
            LC32_GL_TIME_NATIVE(glDisableClientState(U(0)));
            SetClientStateEnabled(U(0), false);
            return 0;
        case LC32OpenGLESOpEnableClientState:
            REQUIRE(1);
            LC32_GL_TIME_NATIVE(glEnableClientState(U(0)));
            SetClientStateEnabled(U(0), true);
            return 0;
        case LC32OpenGLESOpFogf: REQUIRE(2); glFogf(U(0), F(1)); return 0;
        case LC32OpenGLESOpFogx: REQUIRE(2); glFogx(U(0), I(1)); return 0;
        case LC32OpenGLESOpFrustumf: REQUIRE(6); glFrustumf(F(0), F(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpFrustumx: REQUIRE(6); glFrustumx(I(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpLightModelf: REQUIRE(2); glLightModelf(U(0), F(1)); return 0;
        case LC32OpenGLESOpLightModelx: REQUIRE(2); glLightModelx(U(0), I(1)); return 0;
        case LC32OpenGLESOpLightf: REQUIRE(3); glLightf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpLightx: REQUIRE(3); glLightx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpLineWidthx: REQUIRE(1); glLineWidthx(I(0)); return 0;
        case LC32OpenGLESOpLoadIdentity: REQUIRE(0); LC32_GL_TIME_NATIVE(glLoadIdentity()); return 0;
        case LC32OpenGLESOpLogicOp: REQUIRE(1); glLogicOp(U(0)); return 0;
        case LC32OpenGLESOpMaterialf: REQUIRE(3); glMaterialf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpMaterialx: REQUIRE(3); glMaterialx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpMatrixMode: REQUIRE(1); LC32_GL_TIME_NATIVE(glMatrixMode(U(0))); return 0;
        case LC32OpenGLESOpMultiTexCoord4f: REQUIRE(5); glMultiTexCoord4f(U(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpMultiTexCoord4x: REQUIRE(5); glMultiTexCoord4x(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpNormal3f: REQUIRE(3); glNormal3f(F(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpNormal3x: REQUIRE(3); glNormal3x(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpOrthof: REQUIRE(6); glOrthof(F(0), F(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpOrthox: REQUIRE(6); glOrthox(I(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpPointParameterf: REQUIRE(2); glPointParameterf(U(0), F(1)); return 0;
        case LC32OpenGLESOpPointParameterx: REQUIRE(2); glPointParameterx(U(0), I(1)); return 0;
        case LC32OpenGLESOpPointSize: REQUIRE(1); glPointSize(F(0)); return 0;
        case LC32OpenGLESOpPointSizex: REQUIRE(1); glPointSizex(I(0)); return 0;
        case LC32OpenGLESOpPolygonOffsetx: REQUIRE(2); glPolygonOffsetx(I(0), I(1)); return 0;
        case LC32OpenGLESOpPopMatrix: REQUIRE(0); LC32_GL_TIME_NATIVE(glPopMatrix()); return 0;
        case LC32OpenGLESOpPushMatrix: REQUIRE(0); LC32_GL_TIME_NATIVE(glPushMatrix()); return 0;
        case LC32OpenGLESOpRotatef: REQUIRE(4); LC32_GL_TIME_NATIVE(glRotatef(F(0), F(1), F(2), F(3))); return 0;
        case LC32OpenGLESOpRotatex: REQUIRE(4); glRotatex(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpSampleCoveragex: REQUIRE(2); glSampleCoveragex(I(0), U(1)); return 0;
        case LC32OpenGLESOpScalef: REQUIRE(3); LC32_GL_TIME_NATIVE(glScalef(F(0), F(1), F(2))); return 0;
        case LC32OpenGLESOpScalex: REQUIRE(3); glScalex(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpShadeModel: REQUIRE(1); glShadeModel(U(0)); return 0;
        case LC32OpenGLESOpTexEnvx: REQUIRE(3); glTexEnvx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpTexParameterx:
            REQUIRE(3);
            glTexParameterx(U(0), U(1), HostTextureWrap(U(0), U(1), I(2)));
            return 0;
        case LC32OpenGLESOpTranslatef: REQUIRE(3); LC32_GL_TIME_NATIVE(glTranslatef(F(0), F(1), F(2))); return 0;
        case LC32OpenGLESOpTranslatex: REQUIRE(3); glTranslatex(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpCurrentPaletteMatrixOES:
            REQUIRE(1); glCurrentPaletteMatrixOES(U(0)); return 0;
        case LC32OpenGLESOpLoadPaletteFromModelViewMatrixOES:
            REQUIRE(0); glLoadPaletteFromModelViewMatrixOES(); return 0;
        case LC32OpenGLESOpDrawTexfOES:
            REQUIRE(5); glDrawTexfOES(F(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpDrawTexiOES:
            REQUIRE(5); glDrawTexiOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpDrawTexsOES:
            REQUIRE(5); glDrawTexsOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpDrawTexxOES:
            REQUIRE(5); glDrawTexxOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpBindRenderbufferOES: REQUIRE(2); glBindRenderbufferOES(U(0), U(1)); return 0;
        case LC32OpenGLESOpFramebufferRenderbufferOES: REQUIRE(4); glFramebufferRenderbufferOES(U(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpGenRenderbuffersOES:
            return DispatchObjectOutputArray(call, profileSample, [](GLsizei n, GLuint *v) { glGenRenderbuffersOES(n, v); });
        case LC32OpenGLESOpRenderbufferStorageOES:
            REQUIRE(4);
            ForgetBoundDrawableRenderbuffer(U(0));
            glRenderbufferStorageOES(U(0), U(1), I(2), I(3));
            return 0;
        default:
            break;
    }

    /* Pointer-bearing and variable-length calls are kept out of the terse cases. */
    switch(static_cast<LC32OpenGLESOpcode>(opcode)) {
        case LC32OpenGLESOpClearBufferfv:
        case LC32OpenGLESOpClearBufferiv:
        case LC32OpenGLESOpClearBufferuiv: {
            REQUIRE(3);
            const size_t count = ClearBufferElementCount(U(0));
            if(!count) {
                const GLuint dummy[4] = {};
                if(opcode == LC32OpenGLESOpClearBufferfv)
                    glClearBufferfv(U(0), I(1),
                        reinterpret_cast<const GLfloat *>(dummy));
                else if(opcode == LC32OpenGLESOpClearBufferiv)
                    glClearBufferiv(U(0), I(1),
                        reinterpret_cast<const GLint *>(dummy));
                else
                    glClearBufferuiv(U(0), I(1), dummy);
                return 0;
            }
            if(opcode == LC32OpenGLESOpClearBufferfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferfv(U(0), I(1), values.data());
            } else if(opcode == LC32OpenGLESOpClearBufferiv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferiv(U(0), I(1), values.data());
            } else {
                std::vector<GLuint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferuiv(U(0), I(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpCompressedTexImage3D:
        case LC32OpenGLESOpCompressedTexSubImage3D: {
            const bool image = opcode == LC32OpenGLESOpCompressedTexImage3D;
            if(!RequireSlots(call, image ? 9 : 11)) return 0;
            const size_t sizeSlot = image ? 7 : 9;
            const size_t pointerSlot = image ? 8 : 10;
            const int32_t signedSize = I(sizeSlot);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint unpackBuffer = 0;
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(signedSize && U(pointerSlot)) {
                if(!ReadGuestBytes(U(pointerSlot), signedSize, bytes)) return 0;
                data = bytes.data();
            } else if(signedSize && !image) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                LC32_GL_TIME_NATIVE(glCompressedTexImage3D(U(0), I(1), U(2), I(3), I(4), I(5),
                    I(6), signedSize, data));
            } else {
                LC32_GL_TIME_NATIVE(glCompressedTexSubImage3D(U(0), I(1), I(2), I(3), I(4),
                    I(5), I(6), I(7), U(8), signedSize, data));
            }
            return 0;
        }
        case LC32OpenGLESOpDrawBuffers: {
            REQUIRE(2);
            size_t count;
            if(!ReadCount(I(0), 1, count)) return 0;
            std::vector<GLenum> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glDrawBuffers(I(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpInvalidateFramebuffer:
        case LC32OpenGLESOpInvalidateSubFramebuffer: {
            const uint32_t required =
                opcode == LC32OpenGLESOpInvalidateSubFramebuffer ? 7 : 3;
            if(!RequireSlots(call, required)) return 0;
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<GLenum> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            if(opcode == LC32OpenGLESOpInvalidateFramebuffer)
                glInvalidateFramebuffer(U(0), I(1), values.data());
            else
                glInvalidateSubFramebuffer(U(0), I(1), values.data(),
                    I(3), I(4), I(5), I(6));
            return 0;
        }
        case LC32OpenGLESOpProgramBinary: {
            REQUIRE(4);
            const int32_t length = I(3);
            if(length < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> binary;
            if(!ReadGuestBytes(U(2), static_cast<size_t>(length), binary))
                return 0;
            ForgetProgramAttributes(U(0));
            glProgramBinary(U(0), U(1), length ? binary.data() : nullptr,
                length);
            ForgetProgramAttributes(U(0));
            return 0;
        }
        case LC32OpenGLESOpGetActiveUniformBlockName: {
            REQUIRE(5);
            return DispatchOutputString(call, 2, 3, 4,
                [&](GLsizei size, GLsizei *length, GLchar *name) {
                    glGetActiveUniformBlockName(U(0), U(1), size, length,
                        name);
                });
        }
        case LC32OpenGLESOpGetActiveUniformBlockiv: {
            REQUIRE(4);
            const size_t count = UniformBlockElementCount(U(0), U(1), U(2));
            if(count == std::numeric_limits<size_t>::max()) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLint> values(std::max<size_t>(count, 1));
            glGetActiveUniformBlockiv(U(0), U(1), U(2), values.data());
            WriteGuestArray(U(3), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetActiveUniformsiv: {
            REQUIRE(5);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<GLuint> indices;
            std::vector<GLint> values(count);
            if(!ReadGuestArray(U(2), count, indices)) return 0;
            glGetActiveUniformsiv(U(0), I(1), indices.data(), U(3),
                values.data());
            WriteGuestArray(U(4), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetBufferParameteri64v: {
            REQUIRE(3);
            GLint64 value = 0;
            glGetBufferParameteri64v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetFragDataLocation: {
            REQUIRE(2);
            std::string name;
            if(!ReadGuestCString(U(1), name)) return static_cast<uint32_t>(-1);
            return static_cast<uint32_t>(
                glGetFragDataLocation(U(0), name.c_str()));
        }
        case LC32OpenGLESOpGetInteger64i_v: {
            REQUIRE(3);
            GLint64 value = 0;
            glGetInteger64i_v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetIntegeri_v: {
            REQUIRE(3);
            GLint value = 0;
            glGetIntegeri_v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetInternalformativ: {
            REQUIRE(5);
            size_t byteCount;
            if(!ReadCount(I(3), sizeof(GLint), byteCount)) return 0;
            if(!GuestRangeValid(U(4), byteCount) ||
               (byteCount && !U(4))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            const size_t count = byteCount / sizeof(GLint);
            std::vector<GLint> values;
            try {
                values.resize(count);
            } catch(const std::bad_alloc &) {
                SetBridgeError(GL_OUT_OF_MEMORY);
                return 0;
            }
            glGetInternalformativ(U(0), U(1), U(2), I(3),
                count ? values.data() : nullptr);
            WriteGuestArray(U(4), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetProgramBinary: {
            REQUIRE(5);
            const int32_t size = I(1);
            if(size < 0 || static_cast<size_t>(size) > kMaximumTransfer ||
               (size && !U(4))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> binary(static_cast<size_t>(size));
            GLsizei length = 0;
            GLenum format = 0;
            glGetProgramBinary(U(0), size, &length, &format,
                size ? binary.data() : nullptr);
            if(U(2)) WriteGuestArray(U(2), &length, 1);
            if(U(3)) WriteGuestArray(U(3), &format, 1);
            if(size && length > 0) {
                const size_t written = std::min(static_cast<size_t>(size),
                    static_cast<size_t>(length));
                WriteGuestBytes(U(4), binary.data(), written);
            }
            return 0;
        }
        case LC32OpenGLESOpGetSamplerParameterfv:
        case LC32OpenGLESOpGetSamplerParameteriv: {
            REQUIRE(3);
            const size_t count = SamplerParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetSamplerParameterfv) {
                std::vector<GLfloat> values(count);
                glGetSamplerParameterfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetSamplerParameteriv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetStringiLength: {
            REQUIRE(2);
            const GLubyte *value = glGetStringi(U(0), U(1));
            if(!value) return 0;
            const size_t length =
                strlen(reinterpret_cast<const char *>(value)) + 1;
            return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
        }
        case LC32OpenGLESOpGetStringiCopy: {
            REQUIRE(4);
            const GLubyte *value = glGetStringi(U(0), U(1));
            if(!value) return 0;
            const size_t length =
                strlen(reinterpret_cast<const char *>(value)) + 1;
            if(length > U(3) || length > UINT32_MAX ||
               !WriteGuestBytes(U(2), value, length)) return 0;
            return static_cast<uint32_t>(length);
        }
        case LC32OpenGLESOpGetTransformFeedbackVarying: {
            REQUIRE(7);
            const int32_t size = I(2);
            if(size < 0 || static_cast<size_t>(size) > kMaximumString ||
               (size && !U(6))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLchar> name(static_cast<size_t>(size), 0);
            GLsizei length = 0;
            GLsizei varyingSize = 0;
            GLenum type = 0;
            glGetTransformFeedbackVarying(U(0), U(1), size, &length,
                &varyingSize, &type, size ? name.data() : nullptr);
            if(U(3)) WriteGuestArray(U(3), &length, 1);
            if(U(4)) WriteGuestArray(U(4), &varyingSize, 1);
            if(U(5)) WriteGuestArray(U(5), &type, 1);
            if(size) {
                const size_t written = std::min(static_cast<size_t>(size),
                    length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
                WriteGuestArray(U(6), name.data(), written);
            }
            return 0;
        }
        case LC32OpenGLESOpGetUniformBlockIndex: {
            REQUIRE(2);
            std::string name;
            if(!ReadGuestCString(U(1), name)) return GL_INVALID_INDEX;
            return glGetUniformBlockIndex(U(0), name.c_str());
        }
        case LC32OpenGLESOpGetUniformIndices: {
            REQUIRE(4);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestNames;
            if(!ReadGuestArray(U(2), count, guestNames)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> names(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestNames[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                names[i] = storage[i].c_str();
            }
            std::vector<GLuint> indices(count);
            glGetUniformIndices(U(0), I(1), names.data(), indices.data());
            WriteGuestArray(U(3), indices.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetUniformuiv: {
            REQUIRE(3);
            const size_t count = UniformElementCount(U(0), I(1));
            if(!count) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            std::vector<GLuint> values(count);
            glGetUniformuiv(U(0), I(1), values.data());
            WriteGuestArray(U(2), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribIiv:
        case LC32OpenGLESOpGetVertexAttribIuiv: {
            REQUIRE(3);
            const size_t count = VertexAttribElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetVertexAttribIiv) {
                std::vector<GLint> values(count);
                glGetVertexAttribIiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLuint> values(count);
                glGetVertexAttribIuiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpCompressedTexImage2D:
        case LC32OpenGLESOpCompressedTexSubImage2D: {
            const bool image = opcode == LC32OpenGLESOpCompressedTexImage2D;
            if(!RequireSlots(call, image ? 8 : 9)) return 0;
            const size_t sizeSlot = image ? 6 : 7;
            const size_t pointerSlot = image ? 7 : 8;
            const int32_t signedSize = I(sizeSlot);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint unpackBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(signedSize && U(pointerSlot)) {
                if(!ReadGuestBytes(U(pointerSlot), signedSize, bytes))
                    return 0;
                data = bytes.data();
            } else if(signedSize && !image) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                LC32_GL_TIME_NATIVE(glCompressedTexImage2D(U(0), I(1), U(2), I(3), I(4), I(5),
                    signedSize, data));
            } else {
                LC32_GL_TIME_NATIVE(glCompressedTexSubImage2D(U(0), I(1), I(2), I(3), I(4),
                    I(5), U(6), signedSize, data));
            }
            return 0;
        }
        case LC32OpenGLESOpBindAttribLocation:
        case LC32OpenGLESOpGetAttribLocation:
        case LC32OpenGLESOpGetUniformLocation: {
            const uint32_t count = opcode == LC32OpenGLESOpBindAttribLocation ? 3 : 2;
            if(!RequireSlots(call, count)) return 0;
            std::string name;
            uint32_t nameSlot = count - 1;
            if(!ReadGuestCString(U(nameSlot), name)) return 0;
            if(opcode == LC32OpenGLESOpBindAttribLocation) {
                glBindAttribLocation(U(0), U(1), name.c_str());
                return 0;
            }
            return opcode == LC32OpenGLESOpGetAttribLocation
                ? static_cast<uint32_t>(glGetAttribLocation(U(0), name.c_str()))
                : static_cast<uint32_t>(glGetUniformLocation(U(0), name.c_str()));
        }
        case LC32OpenGLESOpBufferData: {
            REQUIRE(4);
            const int32_t signedSize = I(1);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(U(2) && signedSize) {
                if(!ReadGuestBytes(U(2), signedSize, bytes)) return 0;
                data = bytes.data();
            }
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                LC32_GL_TIME_NATIVE(glBufferData(U(0), signedSize, data, U(3)));
                return 0;
            }
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            LC32EAGLContextStateLifetime *bufLifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            const EAGLRenderingAPI bufApi =
                bufLifetime ? bufLifetime->_api : kEAGLRenderingAPIOpenGLES1;
            ForgetElementRanges(sharegroupKey, buffer);
            uint32_t guestPointer = 0;
            {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                auto mapped = FindMappedBufferLocked(sharegroupKey, U(0),
                    buffer);
                bool leftMapped = false;
                LC32_GL_TIME_NATIVE(glBufferData(U(0), signedSize, data, U(3)));
                if(mapped != mappedBuffers.end()) {
                    GLint stillMapped = GL_TRUE;
                    glGetBufferParameteriv(U(0), GL_BUFFER_MAPPED_OES,
                        &stillMapped);
                    if(stillMapped == GL_FALSE) {
                        guestPointer = RetireMappedBufferLocked(
                            sharegroupKey, buffer);
                    } else {
                        leftMapped = true;
                    }
                }
                bool recordedShadow = false;
                if(!leftMapped && U(0) == GL_ELEMENT_ARRAY_BUFFER &&
                   (U(2) != 0 || signedSize == 0) &&
                   BufferUsageValid(U(3), bufApi)) {
                    GLint actualSize = -1;
                    glGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER,
                        GL_BUFFER_SIZE, &actualSize);
                    if(actualSize == signedSize) {
                        RecordBufferData(sharegroupKey, buffer,
                            std::move(bytes), /*scansIndices=*/true);
                        recordedShadow = true;
                    }
                }
                if(!recordedShadow) {
                    ForgetElementRanges(sharegroupKey, buffer);
                }
            }
            ReleaseGuestMappingPointer(guestPointer);
            return 0;
        }
        case LC32OpenGLESOpBufferSubData: {
            REQUIRE(4);
            const int32_t signedOffset = I(1);
            const int32_t signedSize = I(2);
            if(signedOffset < 0 || signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> bytes;
            if(!ReadGuestBytes(U(3), signedSize, bytes)) return 0;
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                LC32_GL_TIME_NATIVE(glBufferSubData(U(0), signedOffset,
                    signedSize, signedSize ? bytes.data() : nullptr));
                return 0;
            }
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            const bool isMapped = FindMappedBufferLocked(sharegroupKey, U(0),
                buffer) != mappedBuffers.end();
            GLint nativeMapped = GL_FALSE;
            if(!isMapped && U(0) == GL_ELEMENT_ARRAY_BUFFER &&
               signedOffset == 0 && signedSize > 0) {
                glGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER,
                    GL_BUFFER_MAPPED_OES, &nativeMapped);
            }
            LC32_GL_TIME_NATIVE(glBufferSubData(U(0), signedOffset, signedSize,
                signedSize ? bytes.data() : nullptr));
            if(!isMapped && nativeMapped == GL_FALSE) {
                GLint actualSize = -1;
                if(U(0) == GL_ELEMENT_ARRAY_BUFFER && signedOffset == 0 &&
                   signedSize > 0) {
                    glGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER,
                        GL_BUFFER_SIZE, &actualSize);
                }
                RecordBufferSubData(sharegroupKey, buffer,
                    static_cast<size_t>(signedOffset), bytes, actualSize);
            }
            return 0;
        }
        case LC32OpenGLESOpGetBufferParameteriv:
        case LC32OpenGLESOpGetRenderbufferParameteriv: {
            REQUIRE(3);
            GLint value = 0;
            if(opcode == LC32OpenGLESOpGetBufferParameteriv)
                glGetBufferParameteriv(U(0), U(1), &value);
            else if(CurrentContextIsES1())
                glGetRenderbufferParameterivOES(U(0), U(1), &value);
            else
                glGetRenderbufferParameteriv(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetBufferPointervOES: {
            REQUIRE(3);
            uint32_t guestPointer = 0;
            GLuint buffer = 0;
            if(U(1) == GL_BUFFER_MAP_POINTER_OES &&
               BoundBuffer(U(0), buffer)) {
                const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                auto mapped = FindMappedBufferLocked(
                    sharegroupKey, U(0), buffer);
                if(mapped != mappedBuffers.end())
                    guestPointer = mapped->guestPointer;
            } else {
                GLvoid *ignored = nullptr;
                glGetBufferPointervOES(U(0), U(1), &ignored);
            }
            WriteGuestArray(U(2), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpGetFramebufferAttachmentParameteriv: {
            REQUIRE(4);
            GLint value = 0;
            if(CurrentContextIsES1()) {
                glGetFramebufferAttachmentParameterivOES(
                    U(0), U(1), U(2), &value);
            } else {
                glGetFramebufferAttachmentParameteriv(
                    U(0), U(1), U(2), &value);
            }
            WriteGuestArray(U(3), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetInteger64vAPPLE: {
            REQUIRE(2);
            const size_t count = StateElementCount(U(0));
            if(count == std::numeric_limits<size_t>::max()) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            std::vector<GLint64> values(std::max<size_t>(count, 1));
            if(CurrentContextIsES3())
                glGetInteger64v(U(0), values.data());
            else
                glGetInteger64vAPPLE(U(0), values.data());
            WriteGuestArray(U(1), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetSyncivAPPLE: {
            REQUIRE(5);
            const int32_t signedSize = I(2);
            if(signedSize < 0 ||
               static_cast<size_t>(signedSize) >
                   kMaximumTransfer / sizeof(GLint) ||
               (signedSize && !U(4))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLint> values(static_cast<size_t>(signedSize));
            GLsizei length = 0;
            glGetSyncivAPPLE(sync, U(1), signedSize, &length,
                signedSize ? values.data() : nullptr);
            if(U(3) && !WriteGuestArray(U(3), &length, 1)) return 0;
            if(length > 0 && length <= signedSize)
                WriteGuestArray(U(4), values.data(),
                    static_cast<size_t>(length));
            return 0;
        }
        case LC32OpenGLESOpGetProgramPipelineivEXT: {
            REQUIRE(3);
            GLint value = 0;
            glGetProgramPipelineivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetQueryivEXT: {
            REQUIRE(3);
            GLint value = 0;
            glGetQueryivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetQueryObjectuivEXT: {
            REQUIRE(3);
            GLuint value = 0;
            glGetQueryObjectuivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetProgramiv:
        case LC32OpenGLESOpGetShaderiv: {
            REQUIRE(3);
            GLint value = 0;
            if(opcode == LC32OpenGLESOpGetProgramiv)
                glGetProgramiv(U(0), U(1), &value);
            else
                glGetShaderiv(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetProgramInfoLog:
            return DispatchInfoLog(call, false);
        case LC32OpenGLESOpGetShaderInfoLog:
            return DispatchInfoLog(call, true);
        case LC32OpenGLESOpGetObjectLabelEXT: {
            REQUIRE(5);
            GLuint object = U(1);
            if(U(0) == GL_SYNC_OBJECT_APPLE &&
               !NativeSyncObjectName(U(1), object)) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            return DispatchOutputString(call, 2, 3, 4,
                [&](GLsizei size, GLsizei *length, GLchar *output) {
                    glGetObjectLabelEXT(U(0), object, size, length, output);
                });
        }
        case LC32OpenGLESOpGetProgramPipelineInfoLogEXT:
            REQUIRE(4);
            return DispatchOutputString(call, 1, 2, 3,
                [&](GLsizei size, GLsizei *length, GLchar *output) {
                    glGetProgramPipelineInfoLogEXT(U(0), size, length,
                        output);
                });
        case LC32OpenGLESOpGetActiveAttrib:
            return DispatchActiveInfo(call, false);
        case LC32OpenGLESOpGetActiveUniform:
            return DispatchActiveInfo(call, true);
        case LC32OpenGLESOpGetAttachedShaders: {
            REQUIRE(4);
            const int32_t signedMaximum = I(1);
            if(signedMaximum < 0 ||
               static_cast<size_t>(signedMaximum) >
                   kMaximumTransfer / sizeof(GLuint) ||
               (signedMaximum && !U(3))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLuint> shaders(static_cast<size_t>(signedMaximum));
            GLsizei count = 0;
            glGetAttachedShaders(U(0), signedMaximum, &count,
                signedMaximum ? shaders.data() : nullptr);
            if(U(2) && !WriteGuestArray(U(2), &count, 1)) return 0;
            if(count > 0 && count <= signedMaximum)
                WriteGuestArray(U(3), shaders.data(), static_cast<size_t>(count));
            return 0;
        }
        case LC32OpenGLESOpGetShaderPrecisionFormat: {
            REQUIRE(4);
            GLint range[2] = {};
            GLint precision = 0;
            glGetShaderPrecisionFormat(U(0), U(1), range, &precision);
            if(!WriteGuestArray(U(2), range, 2)) return 0;
            WriteGuestArray(U(3), &precision, 1);
            return 0;
        }
        case LC32OpenGLESOpGetShaderSource: {
            REQUIRE(4);
            const int32_t signedSize = I(1);
            if(signedSize < 0 ||
               static_cast<size_t>(signedSize) > kMaximumString ||
               (signedSize && !U(3))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLchar> source(static_cast<size_t>(signedSize), 0);
            GLsizei length = 0;
            glGetShaderSource(U(0), signedSize, &length,
                signedSize ? source.data() : nullptr);
            if(U(2) && !WriteGuestArray(U(2), &length, 1)) return 0;
            if(signedSize) {
                const size_t written = std::min(
                    static_cast<size_t>(signedSize),
                    length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
                WriteGuestArray(U(3), source.data(), written);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexParameterfv:
        case LC32OpenGLESOpGetTexParameteriv: {
            REQUIRE(3);
            const size_t count = TextureParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetTexParameterfv) {
                std::vector<GLfloat> values(count);
                glGetTexParameterfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetTexParameteriv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetClipPlanef:
        case LC32OpenGLESOpGetClipPlanex: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpGetClipPlanef) {
                GLfloat values[4] = {};
                glGetClipPlanef(U(0), values);
                WriteGuestArray(U(1), values, 4);
            } else {
                GLfixed values[4] = {};
                glGetClipPlanex(U(0), values);
                WriteGuestArray(U(1), values, 4);
            }
            return 0;
        }
        case LC32OpenGLESOpGetLightfv:
        case LC32OpenGLESOpGetLightxv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetLightfv) {
                std::vector<GLfloat> values(count);
                glGetLightfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetLightxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetMaterialfv:
        case LC32OpenGLESOpGetMaterialxv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetMaterialfv) {
                std::vector<GLfloat> values(count);
                glGetMaterialfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetMaterialxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexEnvfv:
        case LC32OpenGLESOpGetTexEnviv:
        case LC32OpenGLESOpGetTexEnvxv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetTexEnvfv) {
                std::vector<GLfloat> values(count);
                glGetTexEnvfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else if(opcode == LC32OpenGLESOpGetTexEnviv) {
                std::vector<GLint> values(count);
                glGetTexEnviv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetTexEnvxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexParameterxv: {
            REQUIRE(3);
            const size_t count = TextureParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            std::vector<GLfixed> values(count);
            glGetTexParameterxv(U(0), U(1), values.data());
            WriteGuestArray(U(2), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetPointerv: {
            REQUIRE(2);
            const GLenum bindingPname = ClientPointerBufferBinding(U(0));
            if(!bindingPname) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            uint32_t guestPointer = 0;
            if(GuestClientPointer(U(0), guestPointer)) {
                WriteGuestArray(U(1), &guestPointer, 1);
                return 0;
            }
            GLvoid *nativePointer = nullptr;
            glGetPointerv(U(0), &nativePointer);
            GLint binding = 0;
            glGetIntegerv(bindingPname, &binding);
            const uintptr_t value = reinterpret_cast<uintptr_t>(nativePointer);
            if((!binding && value) || value > UINT32_MAX) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            guestPointer = static_cast<uint32_t>(value);
            WriteGuestArray(U(1), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpGetUniformfv:
        case LC32OpenGLESOpGetUniformiv: {
            REQUIRE(3);
            const size_t count = UniformElementCount(U(0), I(1));
            if(!count) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetUniformfv) {
                std::vector<GLfloat> values(count);
                glGetUniformfv(U(0), I(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetUniformiv(U(0), I(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribfv:
        case LC32OpenGLESOpGetVertexAttribiv: {
            REQUIRE(3);
            const size_t count = VertexAttribElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetVertexAttribfv) {
                std::vector<GLfloat> values(count);
                glGetVertexAttribfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetVertexAttribiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribPointerv: {
            REQUIRE(3);
            if(U(1) == GL_VERTEX_ATTRIB_ARRAY_POINTER) {
                uint32_t guestPointer;
                if(GuestVertexAttribPointer(U(0), guestPointer)) {
                    WriteGuestArray(U(2), &guestPointer, 1);
                    return 0;
                }
            }
            GLvoid *pointer = nullptr;
            glGetVertexAttribPointerv(U(0), U(1), &pointer);
            GLint binding = 0;
            glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                &binding);
            const uintptr_t value = reinterpret_cast<uintptr_t>(pointer);
            if((!binding && value) || value > UINT32_MAX) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const uint32_t guestPointer = static_cast<uint32_t>(value);
            WriteGuestArray(U(2), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpShaderSource: {
            REQUIRE(4);
            const int32_t signedCount = I(1);
            size_t count;
            if(!ReadCount(signedCount, 1, count)) return 0;
            std::vector<uint32_t> guestStrings;
            if(!ReadGuestArray(U(2), count, guestStrings)) return 0;
            std::vector<GLint> lengths;
            if(U(3) && !ReadGuestArray(U(3), count, lengths)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> strings(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(U(3) && lengths[i] >= 0) {
                    size_t length = static_cast<size_t>(lengths[i]);
                    if(length > kMaximumString || total > kMaximumString - length) {
                        SetBridgeError(GL_INVALID_VALUE);
                        return 0;
                    }
                    std::vector<char> bytes;
                    if(!ReadGuestArray(guestStrings[i], length, bytes)) return 0;
                    storage[i].assign(bytes.begin(), bytes.end());
                } else if(!ReadGuestCString(guestStrings[i], storage[i])) {
                    return 0;
                }
                total += storage[i].size();
                if(total > kMaximumString) { SetBridgeError(GL_INVALID_VALUE); return 0; }
                strings[i] = storage[i].c_str();
            }
            glShaderSource(U(0), signedCount, strings.data(),
                U(3) ? lengths.data() : nullptr);
            return 0;
        }
        case LC32OpenGLESOpCreateShaderProgramvEXT: {
            REQUIRE(3);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestStrings;
            if(!ReadGuestArray(U(2), count, guestStrings)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> strings(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestStrings[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                strings[i] = storage[i].c_str();
            }
            const GLuint program =
                glCreateShaderProgramvEXT(U(0), I(1), strings.data());
            if(program) ForgetProgramAttributes(program);
            return program;
        }
        case LC32OpenGLESOpLabelObjectEXT: {
            REQUIRE(4);
            GLuint object = U(1);
            if(U(0) == GL_SYNC_OBJECT_APPLE &&
               !NativeSyncObjectName(U(1), object)) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            std::vector<GLchar> storage;
            const GLchar *label = nullptr;
            if(!ReadGuestGLString(I(2), U(3), storage, label)) return 0;
            glLabelObjectEXT(U(0), object, I(2), label);
            return 0;
        }
        case LC32OpenGLESOpInsertEventMarkerEXT:
        case LC32OpenGLESOpPushGroupMarkerEXT: {
            REQUIRE(2);
            std::vector<GLchar> storage;
            const GLchar *marker = nullptr;
            if(!ReadGuestGLString(I(0), U(1), storage, marker)) return 0;
            if(opcode == LC32OpenGLESOpInsertEventMarkerEXT)
                glInsertEventMarkerEXT(I(0), marker);
            else
                glPushGroupMarkerEXT(I(0), marker);
            return 0;
        }
        case LC32OpenGLESOpReadPixels: {
            REQUIRE(7);
            GLint packBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &packBuffer);
            if(packBuffer) {
                const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
                ForgetElementRanges(sharegroupKey,
                    static_cast<GLuint>(packBuffer));
                {
                    std::lock_guard<std::mutex> lock(mappedBufferMutex);
                    LC32_GL_TIME_NATIVE(glReadPixels(I(0), I(1), I(2), I(3), U(4), U(5),
                        reinterpret_cast<void *>(
                            static_cast<uintptr_t>(U(6)))));
                    ForgetElementRanges(sharegroupKey,
                        static_cast<GLuint>(packBuffer));
                }
                return 0;
            }
            GLint alignment = 4;
            glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
            GLint rowLength = 0, skipPixels = 0, skipRows = 0;
            if(CurrentContextIsES3()) {
                glGetIntegerv(GL_PACK_ROW_LENGTH, &rowLength);
                glGetIntegerv(GL_PACK_SKIP_PIXELS, &skipPixels);
                glGetIntegerv(GL_PACK_SKIP_ROWS, &skipRows);
            }
            size_t byteCount;
            size_t rowBytes;
            size_t rowStride;
            size_t dataOffset;
            GLenum sizeError;
            if(!PixelVolumeSize(I(2), I(3), 1, U(4), U(5), alignment,
                    rowLength, 0, skipPixels, skipRows, 0, byteCount,
                    sizeError, &rowBytes, &rowStride, &dataOffset)) {
                SetBridgeError(sizeError);
                return 0;
            }
            std::vector<uint8_t> pixels(byteCount);
            LC32_GL_TIME_NATIVE(glReadPixels(I(0), I(1), I(2), I(3), U(4), U(5),
                byteCount ? pixels.data() : nullptr));
            if(rowBytes) {
                for(GLsizei row = 0; row < I(3); ++row) {
                    const size_t rowOffset = dataOffset +
                        static_cast<size_t>(row) * rowStride;
                    const uint64_t guestRow =
                        static_cast<uint64_t>(U(6)) + rowOffset;
                    if(guestRow > UINT32_MAX ||
                       !WriteGuestBytes(static_cast<uint32_t>(guestRow),
                           pixels.data() + rowOffset,
                           rowBytes)) return 0;
                }
            }
            return 0;
        }
        case LC32OpenGLESOpTexImage2D:
        case LC32OpenGLESOpTexSubImage2D: {
            const bool image = opcode == LC32OpenGLESOpTexImage2D;
            if(!RequireSlots(call, image ? 9 : 9)) return 0;
            const size_t widthSlot = image ? 3 : 4;
            const size_t heightSlot = image ? 4 : 5;
            const size_t formatSlot = image ? 6 : 6;
            const size_t typeSlot = image ? 7 : 7;
            const size_t pointerSlot = 8;
            GLint unpackBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> pixels;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(U(pointerSlot)) {
                GLint alignment = 4, rowLength = 0;
                GLint skipPixels = 0, skipRows = 0;
                glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
                if(CurrentContextIsES3()) {
                    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
                    glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
                    glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
                }
                size_t byteCount = 0;
                GLenum sizeError = GL_NO_ERROR;
                if(!PixelVolumeSize(I(widthSlot), I(heightSlot), 1,
                        U(formatSlot), U(typeSlot), alignment, rowLength, 0,
                        skipPixels, skipRows, 0, byteCount, sizeError)) {
                    SetBridgeError(sizeError);
                    return 0;
                }
                if(byteCount) {
                    if(!ReadGuestBytes(U(pointerSlot), byteCount, pixels))
                        return 0;
                    data = pixels.data();
                }
            } else if(!image && I(widthSlot) > 0 && I(heightSlot) > 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                LC32_GL_TIME_NATIVE(glTexImage2D(U(0), I(1), I(2), I(3), I(4), I(5),
                    U(6), U(7), data));
                NoteTexture2DSize(U(0), I(1), I(3), I(4));
            } else {
                LC32_GL_TIME_NATIVE(glTexSubImage2D(U(0), I(1), I(2), I(3), I(4), I(5),
                    U(6), U(7), data));
            }
            return 0;
        }
        case LC32OpenGLESOpTexParameterfv:
        case LC32OpenGLESOpTexParameteriv: {
            REQUIRE(3);
            size_t count = TextureParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpTexParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                if(count == 1) {
                    const GLint mode = static_cast<GLint>(values[0]);
                    const GLint hostMode = HostTextureWrap(U(0), U(1), mode);
                    if(hostMode != mode)
                        values[0] = static_cast<GLfloat>(hostMode);
                }
                glTexParameterfv(U(0), U(1), values.data());
            } else {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                if(count == 1)
                    values[0] = HostTextureWrap(U(0), U(1), values[0]);
                glTexParameteriv(U(0), U(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpShaderBinary: {
            REQUIRE(5);
            const int32_t signedCount = I(0);
            const int32_t signedLength = I(4);
            size_t shaderCount;
            if(!ReadCount(signedCount, 1, shaderCount) || signedLength < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLuint> shaders;
            std::vector<uint8_t> binary;
            if(!ReadGuestArray(U(1), shaderCount, shaders) ||
               !ReadGuestBytes(U(3), static_cast<size_t>(signedLength), binary))
                return 0;
            glShaderBinary(signedCount, shaders.data(), U(2),
                signedLength ? binary.data() : nullptr, signedLength);
            return 0;
        }
        case LC32OpenGLESOpMapBufferOES:
            return DispatchMapBuffer(call, false);
        case LC32OpenGLESOpMapBufferRangeEXT:
            return DispatchMapBuffer(call, true);
        case LC32OpenGLESOpFlushMappedBufferRangeEXT: {
            REQUIRE(3);
            const int32_t signedOffset = I(1);
            const int32_t signedLength = I(2);
            if(signedOffset < 0 || signedLength < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                SetBridgeError(BufferBindingPname(U(0))
                    ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
                return 0;
            }
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            ForgetElementRanges(sharegroupKey, buffer);
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            auto mapped = FindMappedBufferLocked(sharegroupKey,
                U(0), buffer);
            if(mapped == mappedBuffers.end()) {
                glFlushMappedBufferRangeEXT(U(0), signedOffset,
                    signedLength);
                return 0;
            }
            const size_t offset = static_cast<size_t>(signedOffset);
            const size_t length = static_cast<size_t>(signedLength);
            if(offset > mapped->length || length > mapped->length - offset) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(mapped->writable && mapped->flushExplicit && length) {
                std::vector<uint8_t> bytes;
                if(!ReadGuestBytes(mapped->guestPointer +
                        static_cast<uint32_t>(offset), length, bytes)) return 0;
                memcpy(static_cast<uint8_t *>(mapped->nativePointer) + offset,
                    bytes.data(), length);
            }
            glFlushMappedBufferRangeEXT(U(0), signedOffset, signedLength);
            return 0;
        }
        case LC32OpenGLESOpUnmapBufferOES: {
            REQUIRE(2);
            uint32_t guestPointer = 0;
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                SetBridgeError(BufferBindingPname(U(0))
                    ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
                WriteGuestArray(U(1), &guestPointer, 1);
                return GL_FALSE;
            }
            bool copySucceeded = true;
            GLboolean result = GL_FALSE;
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            ForgetElementRanges(sharegroupKey, buffer);
            {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                std::vector<uint8_t> bytes;
                bool keepsContents = false;
                auto mapped = FindMappedBufferLocked(sharegroupKey, U(0),
                    buffer);
                if(mapped != mappedBuffers.end()) {
                    guestPointer = mapped->guestPointer;
                    if(mapped->writable && !mapped->flushExplicit &&
                       mapped->length) {
                        copySucceeded = ReadGuestBytes(mapped->guestPointer,
                            mapped->length, bytes);
                        if(copySucceeded)
                            memcpy(mapped->nativePointer, bytes.data(),
                                mapped->length);
                        keepsContents = copySucceeded && mapped->keepsContents;
                    }
                    mappedBuffers.erase(mapped);
                }
                result = glUnmapBufferOES(U(0));
                if(keepsContents && result != GL_FALSE)
                    RecordBufferData(sharegroupKey, buffer, std::move(bytes),
                        /*scansIndices=*/false);
            }
            WriteGuestArray(U(1), &guestPointer, 1);
            return copySucceeded ? result : GL_FALSE;
        }
        case LC32OpenGLESOpSamplerParameterfv:
        case LC32OpenGLESOpSamplerParameteriv: {
            REQUIRE(3);
            const size_t count = SamplerParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpSamplerParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glSamplerParameterfv(U(0), U(1), values.data());
            } else {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glSamplerParameteriv(U(0), U(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpTexImage3D:
        case LC32OpenGLESOpTexSubImage3D: {
            const bool image = opcode == LC32OpenGLESOpTexImage3D;
            if(!RequireSlots(call, image ? 10 : 11)) return 0;
            const size_t widthSlot = image ? 3 : 5;
            const size_t heightSlot = image ? 4 : 6;
            const size_t depthSlot = image ? 5 : 7;
            const size_t formatSlot = image ? 7 : 8;
            const size_t typeSlot = image ? 8 : 9;
            const size_t pointerSlot = image ? 9 : 10;
            GLint unpackBuffer = 0;
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> pixels;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(U(pointerSlot)) {
                GLint alignment = 4, rowLength = 0, imageHeight = 0;
                GLint skipPixels = 0, skipRows = 0, skipImages = 0;
                glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
                glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
                glGetIntegerv(GL_UNPACK_IMAGE_HEIGHT, &imageHeight);
                glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
                glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
                glGetIntegerv(GL_UNPACK_SKIP_IMAGES, &skipImages);
                size_t byteCount = 0;
                GLenum sizeError = GL_NO_ERROR;
                if(!PixelVolumeSize(I(widthSlot), I(heightSlot), I(depthSlot),
                        U(formatSlot), U(typeSlot), alignment, rowLength,
                        imageHeight, skipPixels, skipRows, skipImages,
                        byteCount, sizeError)) {
                    SetBridgeError(sizeError);
                    return 0;
                }
                if(!ReadGuestBytes(U(pointerSlot), byteCount, pixels)) return 0;
                data = pixels.data();
            } else if(!image && I(widthSlot) > 0 && I(heightSlot) > 0 &&
                      I(depthSlot) > 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                LC32_GL_TIME_NATIVE(glTexImage3D(U(0), I(1), I(2), I(3), I(4), I(5), I(6),
                    U(7), U(8), data));
            } else {
                LC32_GL_TIME_NATIVE(glTexSubImage3D(U(0), I(1), I(2), I(3), I(4), I(5), I(6),
                    I(7), U(8), U(9), data));
            }
            return 0;
        }
        case LC32OpenGLESOpTransformFeedbackVaryings: {
            REQUIRE(4);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestNames;
            if(!ReadGuestArray(U(2), count, guestNames)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> names(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestNames[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                names[i] = storage[i].c_str();
            }
            glTransformFeedbackVaryings(U(0), I(1), names.data(), U(3));
            return 0;
        }
        case LC32OpenGLESOpVertexAttribI4iv:
        case LC32OpenGLESOpVertexAttribI4uiv: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpVertexAttribI4iv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glVertexAttribI4iv(U(0), values.data());
            } else {
                std::vector<GLuint> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glVertexAttribI4uiv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpVertexAttribIPointer: {
            REQUIRE(5);
            ForgetDetachedVertexAttrib(U(0));
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(4))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const bool valid = VertexAttribDescriptorValid(U(0), I(1), U(2),
                I(3), true);
            if(!valid) {
                const bool canCheckAcceptance =
                    VertexAttribIndexValid(U(0)) && I(1) >= 1 && I(1) <= 4 &&
                    I(3) >= 0 && ClientArrayScalarSize(U(2)) != 0;
                const bool es3 = canCheckAcceptance && CurrentContextIsES3();
                GLint beforeType = 0, beforeSize = 0, beforeStride = 0;
                GLint beforeBinding = 0, beforeInteger = GL_FALSE;
                if(canCheckAcceptance) {
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_TYPE,
                        &beforeType);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_SIZE,
                        &beforeSize);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_STRIDE,
                        &beforeStride);
                    glGetVertexAttribiv(U(0),
                        GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &beforeBinding);
#ifdef GL_VERTEX_ATTRIB_ARRAY_INTEGER
                    if(es3) {
                        glGetVertexAttribiv(U(0),
                            GL_VERTEX_ATTRIB_ARRAY_INTEGER, &beforeInteger);
                    }
#endif
                }
                glVertexAttribIPointer(U(0), I(1), U(2), I(3), binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(4)))
                    : nullptr);
                if(canCheckAcceptance) {
                    GLint afterType = 0, afterSize = 0, afterStride = 0;
                    GLint afterBinding = 0, afterInteger = GL_TRUE;
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_TYPE,
                        &afterType);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_SIZE,
                        &afterSize);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_STRIDE,
                        &afterStride);
                    glGetVertexAttribiv(U(0),
                        GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &afterBinding);
#ifdef GL_VERTEX_ATTRIB_ARRAY_INTEGER
                    if(es3) {
                        glGetVertexAttribiv(U(0),
                            GL_VERTEX_ATTRIB_ARRAY_INTEGER, &afterInteger);
                    }
#endif
                    const bool matches =
                        afterType == static_cast<GLint>(U(2)) &&
                        afterSize == I(1) && afterStride == I(3) &&
                        afterBinding == binding && afterInteger != GL_FALSE;
                    const bool changed =
                        afterType != beforeType || afterSize != beforeSize ||
                        afterStride != beforeStride ||
                        afterBinding != beforeBinding ||
                        (es3 && afterInteger != beforeInteger);
                    if(matches &&
                       (changed || TrackedVertexAttribIsInteger(U(0)))) {
                        if(!binding) {
                            ClientArrayDescriptor descriptor;
                            descriptor.kind = ClientArrayKind::VertexAttrib;
                            descriptor.index = U(0);
                            descriptor.size = I(1);
                            descriptor.type = U(2);
                            descriptor.stride = I(3);
                            descriptor.guestPointer = U(4);
                            descriptor.integer = true;
                            descriptor.valid = true;
                            RememberVertexAttribPointer(&descriptor,
                                descriptor.index);
                        } else {
                            RememberVertexAttribPointer(nullptr, U(0));
                            GLAttribCheckNotePointer(U(0), binding, U(4));
                        }
                    }
                }
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::VertexAttrib;
                descriptor.index = U(0);
                descriptor.size = I(1);
                descriptor.type = U(2);
                descriptor.stride = I(3);
                descriptor.guestPointer = U(4);
                descriptor.integer = true;
                descriptor.valid = true;
                RememberVertexAttribPointer(&descriptor, descriptor.index);
                glVertexAttribIPointer(descriptor.index, descriptor.size,
                    descriptor.type, descriptor.stride, nullptr);
                return 0;
            }
            RememberVertexAttribPointer(nullptr, U(0));
            glVertexAttribIPointer(U(0), I(1), U(2), I(3),
                reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(4))));
            return 0;
        }
        case LC32OpenGLESOpUniform1fv:
            return DispatchInputArray<GLfloat>(call, 1, profileSample,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform1fv(l, c, v); });
        case LC32OpenGLESOpUniform2fv:
            return DispatchInputArray<GLfloat>(call, 2, profileSample,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform2fv(l, c, v); });
        case LC32OpenGLESOpUniform3fv:
            return DispatchInputArray<GLfloat>(call, 3, profileSample,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform3fv(l, c, v); });
        case LC32OpenGLESOpUniform4fv:
            return DispatchInputArray<GLfloat>(call, 4, profileSample,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform4fv(l, c, v); });
        case LC32OpenGLESOpUniform1iv:
            return DispatchInputArray<GLint>(call, 1, profileSample,
                [](GLint l, GLsizei c, const GLint *v) { glUniform1iv(l, c, v); });
        case LC32OpenGLESOpUniform2iv:
            return DispatchInputArray<GLint>(call, 2, profileSample,
                [](GLint l, GLsizei c, const GLint *v) { glUniform2iv(l, c, v); });
        case LC32OpenGLESOpUniform3iv:
            return DispatchInputArray<GLint>(call, 3, profileSample,
                [](GLint l, GLsizei c, const GLint *v) { glUniform3iv(l, c, v); });
        case LC32OpenGLESOpUniform4iv:
            return DispatchInputArray<GLint>(call, 4, profileSample,
                [](GLint l, GLsizei c, const GLint *v) { glUniform4iv(l, c, v); });
        case LC32OpenGLESOpUniform1uiv:
            return DispatchInputArray<GLuint>(call, 1, profileSample,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform1uiv(l, c, v); });
        case LC32OpenGLESOpUniform2uiv:
            return DispatchInputArray<GLuint>(call, 2, profileSample,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform2uiv(l, c, v); });
        case LC32OpenGLESOpUniform3uiv:
            return DispatchInputArray<GLuint>(call, 3, profileSample,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform3uiv(l, c, v); });
        case LC32OpenGLESOpUniform4uiv:
            return DispatchInputArray<GLuint>(call, 4, profileSample,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform4uiv(l, c, v); });
        case LC32OpenGLESOpProgramUniform1fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 1, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform1fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 2, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform2fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 3, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform3fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 4, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform4fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform1ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 1, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform1ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 2, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform2ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 3, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform3ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 4, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform4ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform1uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 1, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform1uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 2, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform2uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 3, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform3uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 4, profileSample,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform4uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpUniformMatrix2fv:
        case LC32OpenGLESOpUniformMatrix3fv:
        case LC32OpenGLESOpUniformMatrix4fv: {
            REQUIRE(4);
            size_t side = opcode == LC32OpenGLESOpUniformMatrix2fv ? 2 :
                          opcode == LC32OpenGLESOpUniformMatrix3fv ? 3 : 4;
            size_t count;
            if(!ReadCount(I(1), side * side, count)) return 0;
            SmallBuffer<GLfloat, 64> values;
            if(!ReadGuestArray(U(3), count, values)) return 0;
            if(side == 2) LC32_GL_TIME_NATIVE(glUniformMatrix2fv(I(0), I(1), U(2), values.Data()));
            else if(side == 3) LC32_GL_TIME_NATIVE(glUniformMatrix3fv(I(0), I(1), U(2), values.Data()));
            else LC32_GL_TIME_NATIVE(glUniformMatrix4fv(I(0), I(1), U(2), values.Data()));
            return 0;
        }
        case LC32OpenGLESOpProgramUniformMatrix2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4fvEXT: {
            REQUIRE(5);
            const size_t side =
                opcode == LC32OpenGLESOpProgramUniformMatrix2fvEXT ? 2 :
                opcode == LC32OpenGLESOpProgramUniformMatrix3fvEXT ? 3 : 4;
            size_t elementCount;
            if(!ReadCount(I(2), side * side, elementCount)) return 0;
            SmallBuffer<GLfloat, 64> values;
            if(!ReadGuestArray(U(4), elementCount, values)) return 0;
            if(side == 2)
                glProgramUniformMatrix2fvEXT(U(0), I(1), I(2), U(3),
                    values.Data());
            else if(side == 3)
                glProgramUniformMatrix3fvEXT(U(0), I(1), I(2), U(3),
                    values.Data());
            else
                glProgramUniformMatrix4fvEXT(U(0), I(1), I(2), U(3),
                    values.Data());
            return 0;
        }
        case LC32OpenGLESOpUniformMatrix2x3fv:
        case LC32OpenGLESOpUniformMatrix2x4fv:
        case LC32OpenGLESOpUniformMatrix3x2fv:
        case LC32OpenGLESOpUniformMatrix3x4fv:
        case LC32OpenGLESOpUniformMatrix4x2fv:
        case LC32OpenGLESOpUniformMatrix4x3fv: {
            REQUIRE(4);
            size_t width = 0, height = 0;
            if(opcode == LC32OpenGLESOpUniformMatrix2x3fv) {
                width = 2; height = 3;
            } else if(opcode == LC32OpenGLESOpUniformMatrix2x4fv) {
                width = 2; height = 4;
            } else if(opcode == LC32OpenGLESOpUniformMatrix3x2fv) {
                width = 3; height = 2;
            } else if(opcode == LC32OpenGLESOpUniformMatrix3x4fv) {
                width = 3; height = 4;
            } else if(opcode == LC32OpenGLESOpUniformMatrix4x2fv) {
                width = 4; height = 2;
            } else {
                width = 4; height = 3;
            }
            size_t elementCount;
            if(!ReadCount(I(1), width * height, elementCount)) return 0;
            SmallBuffer<GLfloat, 64> values;
            if(!ReadGuestArray(U(3), elementCount, values)) return 0;
            if(width == 2 && height == 3)
                glUniformMatrix2x3fv(I(0), I(1), U(2), values.Data());
            else if(width == 2 && height == 4)
                glUniformMatrix2x4fv(I(0), I(1), U(2), values.Data());
            else if(width == 3 && height == 2)
                glUniformMatrix3x2fv(I(0), I(1), U(2), values.Data());
            else if(width == 3 && height == 4)
                glUniformMatrix3x4fv(I(0), I(1), U(2), values.Data());
            else if(width == 4 && height == 2)
                glUniformMatrix4x2fv(I(0), I(1), U(2), values.Data());
            else
                glUniformMatrix4x3fv(I(0), I(1), U(2), values.Data());
            return 0;
        }
        case LC32OpenGLESOpProgramUniformMatrix2x3fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix2x4fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3x2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3x4fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4x2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4x3fvEXT: {
            REQUIRE(5);
            size_t width = 0, height = 0;
            if(opcode == LC32OpenGLESOpProgramUniformMatrix2x3fvEXT) {
                width = 2; height = 3;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix2x4fvEXT) {
                width = 2; height = 4;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix3x2fvEXT) {
                width = 3; height = 2;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix3x4fvEXT) {
                width = 3; height = 4;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix4x2fvEXT) {
                width = 4; height = 2;
            } else {
                width = 4; height = 3;
            }
            size_t elementCount;
            if(!ReadCount(I(2), width * height, elementCount)) return 0;
            SmallBuffer<GLfloat, 64> values;
            if(!ReadGuestArray(U(4), elementCount, values)) return 0;
            if(width == 2 && height == 3)
                glProgramUniformMatrix2x3fvEXT(U(0), I(1), I(2), U(3), values.Data());
            else if(width == 2 && height == 4)
                glProgramUniformMatrix2x4fvEXT(U(0), I(1), I(2), U(3), values.Data());
            else if(width == 3 && height == 2)
                glProgramUniformMatrix3x2fvEXT(U(0), I(1), I(2), U(3), values.Data());
            else if(width == 3 && height == 4)
                glProgramUniformMatrix3x4fvEXT(U(0), I(1), I(2), U(3), values.Data());
            else if(width == 4 && height == 2)
                glProgramUniformMatrix4x2fvEXT(U(0), I(1), I(2), U(3), values.Data());
            else
                glProgramUniformMatrix4x3fvEXT(U(0), I(1), I(2), U(3), values.Data());
            return 0;
        }
        case LC32OpenGLESOpDrawRangeElements: {
            REQUIRE(6);
            DetachedVertexAttribDrawGuard detachedAttribs;
            const int32_t count = I(3);
            if(count < 0 || U(2) < U(1)) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            LC32EAGLContextStateLifetime *lifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            if(binding) {
                if(count == 0) {
                    LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), U(2), count, U(4),
                        reinterpret_cast<const void *>(
                            static_cast<uintptr_t>(U(5)))));
                    return 0;
                }
                ScopedDrawStagingScratch scratch;
                const uint64_t checkStart =
                    profileSample ? mach_absolute_time() : 0;
                ClientArrayList descriptors;
                CollectEnabledClientArrays(lifetime, descriptors);
                GLuint drawEnd = U(2);
                if(!descriptors.Empty()) {
                    if(profileSample) {
                        profileSample->stagingSetupTicks +=
                            mach_absolute_time() - checkStart;
                    }
                    size_t stagedMaxIndex = 0;
                    bool stagedAny = false;
                    if(!StageClientArraysForElementBuffer(lifetime,
                            static_cast<GLuint>(binding), U(4), count, U(5), 1,
                            descriptors, scratch, profileSample,
                            &stagedMaxIndex, &stagedAny)) return 0;
                    if(stagedAny && stagedMaxIndex < drawEnd) {
                        drawEnd = static_cast<GLuint>(stagedMaxIndex);
                    }
                }
                LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), drawEnd, count, U(4),
                    reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(5)))));
                return 0;
            }
            const size_t elementSize = IndexElementSize(U(4));
            size_t byteCount;
            if(!elementSize || !ReadCount(count, elementSize, byteCount)) {
                SetBridgeError(!elementSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
                return 0;
            }
            ScopedDrawStagingScratch scratchScope;
            DrawStagingScratch &scratch = scratchScope.Ensure();
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!ReadGuestBytesUninitialized(U(5), byteCount, scratch.indexBytes,
                                            scratch.hasOversized)) return 0;
            if(profileSample && byteCount) {
                profileSample->stagingCopyTicks +=
                    mach_absolute_time() - idxCopyStart;
                profileSample->stagingBytes += byteCount;
                profileSample->stagingCopiedBytes += byteCount;
                profileSample->stagingRecorded = true;
            }
            if(!count) {
                LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), U(2), count, U(4), nullptr));
                return 0;
            }
            size_t maximumIndex;
            bool hasIndex;
            const bool isES3 =
                lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES3;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndex(U(4), scratch.indexBytes.Data(),
                             scratch.indexBytes.Size(), isES3,
                             maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            GLuint drawEnd = U(2);
            if(hasIndex) {
                bool stagedAny = false;
                if(!StageClientArrays(lifetime, maximumIndex, 1,
                                      scratchScope, nullptr, profileSample,
                                      &stagedAny))
                    return 0;
                if(stagedAny && maximumIndex < drawEnd) {
                    drawEnd = static_cast<GLuint>(maximumIndex);
                }
            } else {
                DisableAllClientVertexAttribsForEmptyDraw(lifetime,
                                                          scratchScope);
            }
            LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), drawEnd, count, U(4),
                scratch.indexBytes.Data()));
            return 0;
        }
        case LC32OpenGLESOpDrawElements: {
            REQUIRE(4);
            DetachedVertexAttribDrawGuard detachedAttribs;
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            LC32EAGLContextStateLifetime *lifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            if(binding) {
                ScopedDrawStagingScratch scratch;
                if(I(1) > 0) {
                    const uint64_t checkStart =
                        profileSample ? mach_absolute_time() : 0;
                    ClientArrayList descriptors;
                    CollectEnabledClientArrays(lifetime, descriptors);
                    if(!descriptors.Empty()) {
                        if(profileSample) {
                            profileSample->stagingSetupTicks +=
                                mach_absolute_time() - checkStart;
                        }
                        if(!StageClientArraysForElementBuffer(lifetime,
                                static_cast<GLuint>(binding), U(2), I(1), U(3), 1,
                                descriptors, scratch, profileSample)) return 0;
                    }
                }
                if(GLAttribCheckSkipsDraw("DrawElements, element buffer"))
                    return 0;
                LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2),
                    reinterpret_cast<const void *>(static_cast<uintptr_t>(U(3)))));
                return 0;
            }
            size_t elementSize = IndexElementSize(U(2));
            size_t count;
            if(!elementSize || !ReadCount(I(1), elementSize, count)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            ScopedDrawStagingScratch scratchScope;
            DrawStagingScratch &scratch = scratchScope.Ensure();
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!ReadGuestBytesUninitialized(U(3), count, scratch.indexBytes,
                                            scratch.hasOversized)) return 0;
            if(profileSample && count) {
                profileSample->stagingCopyTicks +=
                    mach_absolute_time() - idxCopyStart;
                profileSample->stagingBytes += count;
                profileSample->stagingCopiedBytes += count;
                profileSample->stagingRecorded = true;
            }
            if(I(1) == 0) {
                LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2), nullptr));
                return 0;
            }
            size_t maximumIndex;
            bool hasIndex;
            const bool isES3 =
                lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES3;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndex(U(2), scratch.indexBytes.Data(),
                             scratch.indexBytes.Size(), isES3,
                             maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            if(hasIndex) {
                if(!StageClientArrays(lifetime, maximumIndex,
                                      scratchScope, profileSample))
                    return 0;
            } else {
                DisableAllClientVertexAttribsForEmptyDraw(lifetime,
                                                          scratchScope);
            }
            if(GLAttribCheckSkipsDraw("DrawElements, client indices"))
                return 0;
            LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2),
                scratch.indexBytes.Data()));
            return 0;
        }
        case LC32OpenGLESOpDrawElementsInstancedEXT: {
            REQUIRE(5);
            DetachedVertexAttribDrawGuard detachedAttribs;
            const int32_t count = I(1);
            const int32_t instanceCount = I(4);
            if(count < 0 || instanceCount < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            if(!count || !instanceCount) {
                const void *indices = binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2), indices,
                    instanceCount));
                return 0;
            }
            LC32EAGLContextStateLifetime *lifetime =
                ContextStateLifetimeForContext(EAGLContext.currentContext);
            if(binding) {
                ScopedDrawStagingScratch scratch;
                const uint64_t checkStart =
                    profileSample ? mach_absolute_time() : 0;
                ClientArrayList descriptors;
                CollectEnabledClientArrays(lifetime, descriptors);
                if(!descriptors.Empty()) {
                    if(profileSample) {
                        profileSample->stagingSetupTicks +=
                            mach_absolute_time() - checkStart;
                    }
                    if(!StageClientArraysForElementBuffer(lifetime,
                            static_cast<GLuint>(binding), U(2), count, U(3),
                            static_cast<size_t>(instanceCount), descriptors,
                            scratch, profileSample)) return 0;
                }
                LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2),
                    reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(3))), instanceCount));
                return 0;
            }
            const size_t elementSize = IndexElementSize(U(2));
            size_t byteCount;
            if(!elementSize || !ReadCount(count, elementSize, byteCount)) {
                SetBridgeError(!elementSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
                return 0;
            }
            ScopedDrawStagingScratch scratchScope;
            DrawStagingScratch &scratch = scratchScope.Ensure();
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!ReadGuestBytesUninitialized(U(3), byteCount, scratch.indexBytes,
                                            scratch.hasOversized)) return 0;
            if(profileSample && byteCount) {
                profileSample->stagingCopyTicks +=
                    mach_absolute_time() - idxCopyStart;
                profileSample->stagingBytes += byteCount;
                profileSample->stagingCopiedBytes += byteCount;
                profileSample->stagingRecorded = true;
            }
            size_t maximumIndex;
            bool hasIndex;
            const bool isES3 =
                lifetime != nil && lifetime->_api == kEAGLRenderingAPIOpenGLES3;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndex(U(2), scratch.indexBytes.Data(),
                             scratch.indexBytes.Size(), isES3,
                             maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            if(hasIndex) {
                if(!StageClientArrays(lifetime, maximumIndex,
                        static_cast<size_t>(instanceCount), scratchScope,
                        nullptr, profileSample)) return 0;
            } else {
                DisableAllClientVertexAttribsForEmptyDraw(lifetime,
                                                          scratchScope);
            }
            LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2),
                scratch.indexBytes.Data(), instanceCount));
            return 0;
        }
        case LC32OpenGLESOpVertexAttribPointer: {
            REQUIRE(6);
            ForgetDetachedVertexAttrib(U(0));
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(5))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const bool valid = VertexAttribDescriptorValid(U(0), I(1), U(2),
                I(4), false);
            if(GLAttribCheckEnabled() && (!valid || (!binding && U(5) < 0x10000)))
                fprintf(stderr, "LC32GL VertexAttribPointer(%u, %d, 0x%x, %u, "
                    "%d, 0x%x) ARRAY_BUFFER %d valid %d\n", U(0), I(1), U(2),
                    U(3), I(4), U(5), binding, valid);
            if(!valid) {
                bool packedType = false;
#ifdef GL_INT_2_10_10_10_REV
                packedType = (U(2) == GL_INT_2_10_10_10_REV ||
                    U(2) == GL_UNSIGNED_INT_2_10_10_10_REV) && I(1) == 4;
#endif
                const bool canCheckAcceptance =
                    VertexAttribIndexValid(U(0)) && I(1) >= 1 && I(1) <= 4 &&
                    I(4) >= 0 &&
                    (ClientArrayScalarSize(U(2)) != 0 || packedType);
                LC32_GL_TIME_NATIVE(glVertexAttribPointer(U(0), I(1), U(2), U(3), I(4), binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(5)))
                    : nullptr));
                if(canCheckAcceptance) {
                    GLint afterType = 0, afterSize = 0, afterStride = 0;
                    GLint afterBinding = 0;
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_TYPE,
                        &afterType);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_SIZE,
                        &afterSize);
                    glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_STRIDE,
                        &afterStride);
                    glGetVertexAttribiv(U(0),
                        GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &afterBinding);
                    if(afterType == static_cast<GLint>(U(2)) &&
                       afterSize == I(1) && afterStride == I(4) &&
                       afterBinding == binding) {
                        if(!binding) {
                            ClientArrayDescriptor descriptor;
                            descriptor.kind = ClientArrayKind::VertexAttrib;
                            descriptor.index = U(0);
                            descriptor.size = I(1);
                            descriptor.type = U(2);
                            descriptor.normalized = static_cast<GLboolean>(U(3));
                            descriptor.stride = I(4);
                            descriptor.guestPointer = U(5);
                            descriptor.valid = true;
                            RememberVertexAttribPointer(&descriptor,
                                descriptor.index);
                        } else {
                            RememberVertexAttribPointer(nullptr, U(0));
                            GLAttribCheckNotePointer(U(0), binding, U(5));
                        }
                    }
                }
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::VertexAttrib;
                descriptor.index = U(0);
                descriptor.size = I(1);
                descriptor.type = U(2);
                descriptor.normalized = static_cast<GLboolean>(U(3));
                descriptor.stride = I(4);
                descriptor.guestPointer = U(5);
                descriptor.valid = true;
                RememberVertexAttribPointer(&descriptor, descriptor.index);
                /* Preserve the host-side metadata without retaining a guest
                 * address that is meaningless in the host address space. */
                LC32_GL_TIME_NATIVE(glVertexAttribPointer(descriptor.index, descriptor.size,
                    descriptor.type, descriptor.normalized,
                    descriptor.stride, nullptr));
                return 0;
            }
            RememberVertexAttribPointer(nullptr, U(0));
            GLAttribCheckNotePointer(U(0), binding, U(5));
            LC32_GL_TIME_NATIVE(glVertexAttribPointer(U(0), I(1), U(2), U(3), I(4),
                reinterpret_cast<const void *>(static_cast<uintptr_t>(U(5)))));
            return 0;
        }
        case LC32OpenGLESOpVertexAttrib1fv:
        case LC32OpenGLESOpVertexAttrib2fv:
        case LC32OpenGLESOpVertexAttrib3fv:
        case LC32OpenGLESOpVertexAttrib4fv: {
            REQUIRE(2);
            const size_t count =
                static_cast<size_t>(opcode - LC32OpenGLESOpVertexAttrib1fv) + 1;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            switch(count) {
                case 1: glVertexAttrib1fv(U(0), values.data()); break;
                case 2: glVertexAttrib2fv(U(0), values.data()); break;
                case 3: glVertexAttrib3fv(U(0), values.data()); break;
                case 4: glVertexAttrib4fv(U(0), values.data()); break;
            }
            return 0;
        }
        case LC32OpenGLESOpFogfv: {
            REQUIRE(2);
            const size_t count = FogElementCount(U(0));
            if(!count) {
                const GLfloat dummy[4] = {};
                glFogfv(U(0), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glFogfv(U(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpFogxv: {
            REQUIRE(2);
            const size_t count = FogElementCount(U(0));
            if(!count) {
                const GLfixed dummy[4] = {};
                glFogxv(U(0), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glFogxv(U(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpClipPlanef:
        case LC32OpenGLESOpClipPlanex: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpClipPlanef) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glClipPlanef(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glClipPlanex(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpLightfv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glLightfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glLightfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpLightxv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                const GLfixed dummy[4] = {};
                glLightxv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glLightxv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpMaterialfv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glMaterialfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glMaterialfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpMaterialxv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                const GLfixed dummy[4] = {};
                glMaterialxv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glMaterialxv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpLightModelfv:
        case LC32OpenGLESOpLightModelxv: {
            REQUIRE(2);
            const size_t count = LightModelElementCount(U(0));
            if(!count) {
                if(opcode == LC32OpenGLESOpLightModelfv) {
                    const GLfloat dummy[4] = {};
                    glLightModelfv(U(0), dummy);
                } else {
                    const GLfixed dummy[4] = {};
                    glLightModelxv(U(0), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpLightModelfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glLightModelfv(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glLightModelxv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpPointParameterfv:
        case LC32OpenGLESOpPointParameterxv: {
            REQUIRE(2);
            const size_t count = PointParameterElementCount(U(0));
            if(!count) {
                if(opcode == LC32OpenGLESOpPointParameterfv) {
                    const GLfloat dummy[3] = {};
                    glPointParameterfv(U(0), dummy);
                } else {
                    const GLfixed dummy[3] = {};
                    glPointParameterxv(U(0), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpPointParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glPointParameterfv(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glPointParameterxv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpClientActiveTexture: {
            REQUIRE(1);
            glClientActiveTexture(U(0));
            GLint activeTexture = GL_TEXTURE0;
            glGetIntegerv(GL_CLIENT_ACTIVE_TEXTURE, &activeTexture);
            SetClientActiveTexture((GLenum)activeTexture);
            return 0;
        }
        case LC32OpenGLESOpNormalPointer: {
            REQUIRE(3);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(2))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(ClientArrayKind::Normal, 3, U(0),
                    I(1))) {
                glNormalPointer(U(0), I(1), binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(2)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::Normal;
                descriptor.size = 3;
                descriptor.type = U(0);
                descriptor.stride = I(1);
                descriptor.guestPointer = U(2);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, ClientArrayKind::Normal);
                glNormalPointer(U(0), I(1), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, ClientArrayKind::Normal);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(2)));
            glNormalPointer(U(0), I(1), pointer);
            return 0;
        }
        case LC32OpenGLESOpTexEnvi: {
            REQUIRE(3);
            glTexEnvi(U(0), U(1), I(2));
            return 0;
        }
        case LC32OpenGLESOpTexEnvf: {
            REQUIRE(3);
            glTexEnvf(U(0), U(1), F(2));
            return 0;
        }
        case LC32OpenGLESOpTexEnvfv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glTexEnvfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glTexEnvfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpTexEnviv:
        case LC32OpenGLESOpTexEnvxv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                if(opcode == LC32OpenGLESOpTexEnviv) {
                    const GLint dummy[4] = {};
                    glTexEnviv(U(0), U(1), dummy);
                } else {
                    const GLfixed dummy[4] = {};
                    glTexEnvxv(U(0), U(1), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpTexEnviv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glTexEnviv(U(0), U(1), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glTexEnvxv(U(0), U(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpTexParameterxv: {
            REQUIRE(3);
            const size_t count = TextureParameterElementCount(U(1));
            if(!count) {
                const GLfixed dummy[4] = {};
                glTexParameterxv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glTexParameterxv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpMultMatrixf: {
            REQUIRE(1);
            SmallBuffer<GLfloat, 16> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            LC32_GL_TIME_NATIVE(glMultMatrixf(matrix.Data()));
            return 0;
        }
        case LC32OpenGLESOpLoadMatrixf: {
            REQUIRE(1);
            SmallBuffer<GLfloat, 16> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            LC32_GL_TIME_NATIVE(glLoadMatrixf(matrix.Data()));
            return 0;
        }
        case LC32OpenGLESOpMultMatrixx:
        case LC32OpenGLESOpLoadMatrixx: {
            REQUIRE(1);
            SmallBuffer<GLfixed, 16> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            if(opcode == LC32OpenGLESOpMultMatrixx)
                glMultMatrixx(matrix.Data());
            else
                glLoadMatrixx(matrix.Data());
            return 0;
        }
        case LC32OpenGLESOpDrawTexfvOES:
        case LC32OpenGLESOpDrawTexivOES:
        case LC32OpenGLESOpDrawTexsvOES:
        case LC32OpenGLESOpDrawTexxvOES: {
            REQUIRE(1);
            if(opcode == LC32OpenGLESOpDrawTexfvOES) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexfvOES(values.data());
            } else if(opcode == LC32OpenGLESOpDrawTexivOES) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexivOES(values.data());
            } else if(opcode == LC32OpenGLESOpDrawTexsvOES) {
                std::vector<GLshort> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexsvOES(values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexxvOES(values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpMatrixIndexPointerOES:
        case LC32OpenGLESOpWeightPointerOES: {
            REQUIRE(4);
            const ClientArrayKind kind =
                opcode == LC32OpenGLESOpMatrixIndexPointerOES
                    ? ClientArrayKind::MatrixIndex
                    : ClientArrayKind::Weight;
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(3))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(kind, I(0), U(1), I(2))) {
                const GLvoid *pointer = binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                if(kind == ClientArrayKind::MatrixIndex)
                    glMatrixIndexPointerOES(I(0), U(1), I(2), pointer);
                else
                    glWeightPointerOES(I(0), U(1), I(2), pointer);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = kind;
                descriptor.size = I(0);
                descriptor.type = U(1);
                descriptor.stride = I(2);
                descriptor.guestPointer = U(3);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, kind);
                if(kind == ClientArrayKind::MatrixIndex)
                    glMatrixIndexPointerOES(I(0), U(1), I(2), nullptr);
                else
                    glWeightPointerOES(I(0), U(1), I(2), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, kind);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(3)));
            if(kind == ClientArrayKind::MatrixIndex)
                glMatrixIndexPointerOES(I(0), U(1), I(2), pointer);
            else
                glWeightPointerOES(I(0), U(1), I(2), pointer);
            return 0;
        }
        case LC32OpenGLESOpPointSizePointerOES: {
            REQUIRE(3);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(2))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(ClientArrayKind::PointSize, 1,
                    U(0), I(1))) {
                glPointSizePointerOES(U(0), I(1), binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(2)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::PointSize;
                descriptor.size = 1;
                descriptor.type = U(0);
                descriptor.stride = I(1);
                descriptor.guestPointer = U(2);
                descriptor.valid = true;
                RememberClientPointer(&descriptor,
                    ClientArrayKind::PointSize);
                glPointSizePointerOES(U(0), I(1), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, ClientArrayKind::PointSize);
            glPointSizePointerOES(U(0), I(1),
                reinterpret_cast<const GLvoid *>(
                    static_cast<uintptr_t>(U(2))));
            return 0;
        }
        case LC32OpenGLESOpDiscardFramebufferEXT: {
            REQUIRE(3);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            SmallBuffer<GLenum, 16> attachments;
            if(!ReadGuestArray(U(2), count, attachments)) return 0;
            LC32_GL_TIME_NATIVE(glDiscardFramebufferEXT(U(0), I(1), attachments.Data()));
            return 0;
        }
        case LC32OpenGLESOpColorPointer:
        case LC32OpenGLESOpTexCoordPointer:
        case LC32OpenGLESOpVertexPointer: {
            REQUIRE(4);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            ClientArrayKind kind = opcode == LC32OpenGLESOpColorPointer
                ? ClientArrayKind::Color
                : opcode == LC32OpenGLESOpTexCoordPointer
                    ? ClientArrayKind::TexCoord : ClientArrayKind::Vertex;
            if(!ClientMemoryPointerAllowed(binding, U(3))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(kind, I(0), U(1), I(2))) {
                const GLvoid *pointer = binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                if(kind == ClientArrayKind::Color)
                    LC32_GL_TIME_NATIVE(glColorPointer(I(0), U(1), I(2), pointer));
                else if(kind == ClientArrayKind::TexCoord)
                    LC32_GL_TIME_NATIVE(glTexCoordPointer(I(0), U(1), I(2), pointer));
                else
                    LC32_GL_TIME_NATIVE(glVertexPointer(I(0), U(1), I(2), pointer));
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = kind;
                descriptor.size = I(0);
                descriptor.type = U(1);
                descriptor.stride = I(2);
                descriptor.guestPointer = U(3);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, kind);
                if(kind == ClientArrayKind::Color)
                    LC32_GL_TIME_NATIVE(glColorPointer(I(0), U(1), I(2), nullptr));
                else if(kind == ClientArrayKind::TexCoord)
                    LC32_GL_TIME_NATIVE(glTexCoordPointer(I(0), U(1), I(2), nullptr));
                else
                    LC32_GL_TIME_NATIVE(glVertexPointer(I(0), U(1), I(2), nullptr));
                return 0;
            }
            RememberClientPointer(nullptr, kind);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(3)));
            if(kind == ClientArrayKind::Color)
                LC32_GL_TIME_NATIVE(glColorPointer(I(0), U(1), I(2), pointer));
            else if(kind == ClientArrayKind::TexCoord)
                LC32_GL_TIME_NATIVE(glTexCoordPointer(I(0), U(1), I(2), pointer));
            else
                LC32_GL_TIME_NATIVE(glVertexPointer(I(0), U(1), I(2), pointer));
            return 0;
        }
        default:
            SetBridgeError(GL_INVALID_OPERATION);
            return 0;
    }

#undef REQUIRE
#undef U
#undef Q
#undef I
#undef F
}

#pragma clang diagnostic pop
