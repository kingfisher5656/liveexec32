@import Accelerate;

#include "dynarmic_internal.h"
#include "../../GuestFrameworks/Accelerate/LC32AccelerateBridge.h"

#include <algorithm>
#include <mutex>
#include <stdint.h>
#include <sys/mman.h>
#include <unordered_map>
#include <vector>

namespace {

constexpr uint32_t ChunkFloats = 256;
constexpr uint32_t FloatBytes = sizeof(float);
static_assert(FloatBytes == 4, "Accelerate bridge requires binary32 floats");

bool Range(uint32_t address, uint32_t size) {
    return address && uint64_t(address) + size <= uint64_t(UINT32_MAX) + 1;
}

bool VectorRange(uint32_t address, int32_t stride, uint32_t count) {
    if(!count) return true;
    if(!Range(address, FloatBytes)) return false;
    /* int32 * (uint32 - 1) fits int64, but multiplying that product by four
     * need not. Check the displacement in floats before converting to bytes.
     * For a linear stride, valid endpoints also bound every intermediate one. */
    const int64_t displacement = int64_t(stride) * int64_t(count - 1);
    return displacement >= -int64_t((address - 1) / FloatBytes) &&
        displacement <= int64_t((UINT32_MAX - (FloatBytes - 1) - address) / FloatBytes);
}

uint32_t ElementAddress(uint32_t address, int32_t stride, uint32_t index) {
    // Only called after VectorRange has bounded this entire vector.
    return uint32_t(int64_t(address) + int64_t(stride) * index * FloatBytes);
}

bool ReadFloat(uint32_t address, float &value) {
    return Range(address, FloatBytes) &&
        read_guest_memory_with_permissions(address, &value, FloatBytes, PROT_READ);
}

bool WriteFloat(uint32_t address, float &value) {
    return Range(address, FloatBytes) &&
        write_guest_memory_with_permissions(address, &value, FloatBytes, PROT_WRITE);
}

bool Gather(uint32_t address, int32_t stride, uint32_t index,
            uint32_t count, float repeated, float *values) {
    if(stride == 0) {
        std::fill_n(values, count, repeated);
        return true;
    }
    if(stride == 1) {
        return read_guest_memory_with_permissions(ElementAddress(address, stride, index),
            values, count * FloatBytes, PROT_READ);
    }
    for(uint32_t i = 0; i < count; ++i) {
        if(!ReadFloat(ElementAddress(address, stride, index + i), values[i])) return false;
    }
    return true;
}

bool Scatter(uint32_t address, int32_t stride, uint32_t index,
             uint32_t count, float *values) {
    if(stride == 0) return WriteFloat(address, values[count - 1]);
    if(stride == 1) {
        return write_guest_memory_with_permissions(ElementAddress(address, stride, index),
            values, count * FloatBytes, PROT_WRITE);
    }
    for(uint32_t i = 0; i < count; ++i) {
        if(!WriteFloat(ElementAddress(address, stride, index + i), values[i])) return false;
    }
    return true;
}

} // namespace

/* Gather both inputs before scattering each bounded chunk, preserving exact
 * same-pointer/same-stride in-place operation without exposing host addresses.
 * Broadcast inputs and scalar pointers are sampled once before any writes.
 * General partial overlap between differently based/strided vectors has no
 * additional guarantee. An inaccessible later chunk may leave earlier output
 * chunks written; reductions publish output only after all input reads succeed.
 * Native vDSP computes each chunk; reduction grouping/rounding may differ from
 * a single native call, as permitted by vDSP's floating-point contract. */
extern "C" uint32_t LC32_Accelerate_Dispatch(uint32_t operation, uint32_t guestCall) {
    LC32AccelerateCall call;
    if(!Range(guestCall, sizeof(call)) ||
            !read_guest_memory_with_permissions(guestCall, &call, sizeof(call), PROT_READ) ||
            call.version != LC32AccelerateABIVersion) return 0;

    bool binary = false, scalarOperation = false, reduction = false;
    switch(operation) {
        case LC32AccelerateVMul:
        case LC32AccelerateVAdd:
        case LC32AccelerateVSub:
        case LC32AccelerateVDiv:
        case LC32AccelerateVDist:
            binary = true;
            break;
        case LC32AccelerateVSMul:
        case LC32AccelerateVSDiv:
            scalarOperation = true;
            break;
        case LC32AccelerateVIntB:
            binary = scalarOperation = true;
            break;
        case LC32AccelerateDotPr:
            binary = reduction = true;
            break;
        case LC32AccelerateSVESq:
            reduction = true;
            break;
        default:
            return 0;
    }

    float total = 0;
    if(!call.count) return !reduction || WriteFloat(call.output, total);
    if(!VectorRange(call.a, call.strideA, call.count) ||
            (binary && !VectorRange(call.b, call.strideB, call.count)) ||
            !(reduction ? Range(call.output, FloatBytes) :
                VectorRange(call.output, call.strideOutput, call.count))) return 0;

    float scalar = 0, repeatedA = 0, repeatedB = 0;
    if((scalarOperation && !ReadFloat(call.scalar, scalar)) ||
            (!call.strideA && !ReadFloat(call.a, repeatedA)) ||
            (binary && !call.strideB && !ReadFloat(call.b, repeatedB))) return 0;

    alignas(16) float a[ChunkFloats], b[ChunkFloats], output[ChunkFloats];
    for(uint32_t index = 0; index < call.count;) {
        const uint32_t count = std::min(ChunkFloats, call.count - index);
        if(!Gather(call.a, call.strideA, index, count, repeatedA, a) ||
                (binary && !Gather(call.b, call.strideB, index, count, repeatedB, b))) return 0;
        float partial = 0;
        switch(operation) {
            case LC32AccelerateVMul: vDSP_vmul(a, 1, b, 1, output, 1, count); break;
            case LC32AccelerateVAdd: vDSP_vadd(a, 1, b, 1, output, 1, count); break;
            // Public vsub/vdiv order is (B, IB, A, IA, ...), not (A, IA, B, IB).
            case LC32AccelerateVSub: vDSP_vsub(a, 1, b, 1, output, 1, count); break;
            case LC32AccelerateVDiv: vDSP_vdiv(a, 1, b, 1, output, 1, count); break;
            case LC32AccelerateVDist: vDSP_vdist(a, 1, b, 1, output, 1, count); break;
            case LC32AccelerateVSMul: vDSP_vsmul(a, 1, &scalar, output, 1, count); break;
            case LC32AccelerateVSDiv: vDSP_vsdiv(a, 1, &scalar, output, 1, count); break;
            case LC32AccelerateVIntB: vDSP_vintb(a, 1, b, 1, &scalar, output, 1, count); break;
            case LC32AccelerateDotPr: vDSP_dotpr(a, 1, b, 1, &partial, count); break;
            case LC32AccelerateSVESq: vDSP_svesq(a, 1, &partial, count); break;
            default: return 0;
        }
        if(reduction) total += partial;
        else if(!Scatter(call.output, call.strideOutput, index, count, output)) return 0;
        index += count;
    }
    return !reduction || WriteFloat(call.output, total);
}

namespace {

std::mutex FFTSetupCacheMutex;
std::unordered_map<uint64_t, FFTSetup> FFTSetupCache;

FFTSetup CachedFFTSetup(uint32_t log2n, uint32_t radix) {
    const uint64_t key = (uint64_t(radix) << 32) | log2n;
    std::lock_guard<std::mutex> lock(FFTSetupCacheMutex);
    auto it = FFTSetupCache.find(key);
    if(it != FFTSetupCache.end()) return it->second;
    FFTSetup setup = vDSP_create_fftsetup(log2n, static_cast<FFTRadix>(radix));
    if(setup) FFTSetupCache[key] = setup;
    return setup;
}

} // namespace

extern "C" uint32_t LC32_Accelerate_FFT2D_ZRIPT(uint32_t guestCall, uint32_t, uint32_t) {
    LC32AccelerateFFT2DCall call;
    if(!Range(guestCall, sizeof(call)) ||
            !read_guest_memory_with_permissions(guestCall, &call, sizeof(call), PROT_READ) ||
            call.version != LC32AccelerateABIVersion) {
        return 0;
    }
    if(call.setupLog2n > 20 || call.log2n0 == 0 ||
            call.log2n0 > call.setupLog2n || call.log2n1 > call.setupLog2n ||
            call.log2n0 + call.log2n1 > 24 ||
            call.ic0 == 0 ||
            (call.direction != kFFTDirection_Forward &&
             call.direction != kFFTDirection_Inverse)) {
        return 0;
    }
    if(call.setupRadix != kFFTRadix2 && call.setupRadix != kFFTRadix3 &&
            call.setupRadix != kFFTRadix5) {
        return 0;
    }

    const uint64_t halfN0 = uint64_t(1) << (call.log2n0 - 1);
    const uint64_t n1 = uint64_t(1) << call.log2n1;
    const uint64_t totalElements = halfN0 * n1;
    if(totalElements == 0 || totalElements > (8u << 20)) return 0;

    const int64_t ic1 = call.ic1 == 0
        ? int64_t(call.ic0) * int64_t(halfN0)
        : int64_t(call.ic1);

    auto computeRowAddr = [](uint32_t base, int64_t rowStride, uint64_t row,
                             uint32_t &out) -> bool {
        if(!Range(base, FloatBytes)) return false;
        if(row == 0 || rowStride == 0) {
            out = base;
            return true;
        }
        if(rowStride > 0) {
            const uint64_t maxFloats =
                (UINT32_MAX - (FloatBytes - 1) - base) / FloatBytes;
            if(static_cast<uint64_t>(rowStride) > maxFloats / row) return false;
            out = static_cast<uint32_t>(
                uint64_t(base) + static_cast<uint64_t>(rowStride) * row * FloatBytes);
            return true;
        }
        const uint64_t absStride = static_cast<uint64_t>(-rowStride);
        const uint64_t maxBackFloats = (base - 1) / FloatBytes;
        if(absStride > maxBackFloats / row) return false;
        out = static_cast<uint32_t>(uint64_t(base) - absStride * row * FloatBytes);
        return true;
    };

    // Validate all guest row bounds before reading or mutating memory.
    for(uint64_t row = 0; row < n1; ++row) {
        uint32_t rowReal = 0;
        uint32_t rowImag = 0;
        if(!computeRowAddr(call.realp, ic1, row, rowReal) ||
                !computeRowAddr(call.imagp, ic1, row, rowImag) ||
                !VectorRange(rowReal, call.ic0, static_cast<uint32_t>(halfN0)) ||
                !VectorRange(rowImag, call.ic0, static_cast<uint32_t>(halfN0))) {
            return 0;
        }
    }

    FFTSetup setup = CachedFFTSetup(call.setupLog2n, call.setupRadix);
    if(!setup) return 0;

    std::vector<float> realBuf(totalElements);
    std::vector<float> imagBuf(totalElements);
    for(uint64_t row = 0; row < n1; ++row) {
        uint32_t rowReal = 0;
        uint32_t rowImag = 0;
        if(!computeRowAddr(call.realp, ic1, row, rowReal) ||
                !computeRowAddr(call.imagp, ic1, row, rowImag) ||
                !Gather(rowReal, call.ic0, 0, static_cast<uint32_t>(halfN0), 0.0f,
                    realBuf.data() + row * halfN0) ||
                !Gather(rowImag, call.ic0, 0, static_cast<uint32_t>(halfN0), 0.0f,
                    imagBuf.data() + row * halfN0)) {
            return 0;
        }
    }

    DSPSplitComplex split = { realBuf.data(), imagBuf.data() };
    vDSP_fft2d_zrip(setup, &split, 1, 0, call.log2n0, call.log2n1,
        static_cast<FFTDirection>(call.direction));

    for(uint64_t row = 0; row < n1; ++row) {
        uint32_t rowReal = 0;
        uint32_t rowImag = 0;
        if(!computeRowAddr(call.realp, ic1, row, rowReal) ||
                !computeRowAddr(call.imagp, ic1, row, rowImag) ||
                !Scatter(rowReal, call.ic0, 0, static_cast<uint32_t>(halfN0),
                    realBuf.data() + row * halfN0) ||
                !Scatter(rowImag, call.ic0, 0, static_cast<uint32_t>(halfN0),
                    imagBuf.data() + row * halfN0)) {
            return 0;
        }
    }
    return 1;
}

extern "C" uint32_t LC32_Accelerate_vImageBoxConvolve_ARGB8888(
        uint32_t guestCall, uint32_t, uint32_t) {
    LC32AccelerateBoxConvolveCall call;
    if(!Range(guestCall, sizeof(call)) ||
            !read_guest_memory_with_permissions(guestCall, &call, sizeof(call), PROT_READ) ||
            call.version != LC32AccelerateABIVersion) {
        return static_cast<uint32_t>(static_cast<int32_t>(kvImageInvalidParameter));
    }

    const Pixel_8888 *bg = call.hasBackgroundColor ? &call.backgroundColor : nullptr;
    if(call.flags & kvImageGetTempBufferSize) {
        vImage_Buffer srcBuf = { nullptr, call.srcHeight, call.srcWidth, call.srcRowBytes };
        vImage_Buffer destBuf = { nullptr, call.destHeight, call.destWidth, call.destRowBytes };
        const vImage_Error result = vImageBoxConvolve_ARGB8888(
            &srcBuf, &destBuf, nullptr,
            call.srcOffsetX, call.srcOffsetY,
            call.kernelHeight, call.kernelWidth,
            bg ? *bg : nullptr, call.flags);
        return static_cast<uint32_t>(static_cast<int32_t>(result));
    }

    if(!call.srcData || !call.destData) {
        return static_cast<uint32_t>(static_cast<int32_t>(kvImageNullPointerArgument));
    }
    if(call.srcWidth == 0 || call.srcHeight == 0 ||
            call.destWidth == 0 || call.destHeight == 0 ||
            uint64_t(call.srcOffsetX) + call.destWidth > call.srcWidth ||
            uint64_t(call.srcOffsetY) + call.destHeight > call.srcHeight) {
        return static_cast<uint32_t>(static_cast<int32_t>(kvImageRoiLargerThanInputBuffer));
    }
    constexpr uint64_t MaxImageBytes = 256u << 20;
    const uint64_t srcRowBytesTight = uint64_t(call.srcWidth) * 4;
    const uint64_t destRowBytesTight = uint64_t(call.destWidth) * 4;
    if(call.srcRowBytes < srcRowBytesTight || call.destRowBytes < destRowBytesTight) {
        return static_cast<uint32_t>(static_cast<int32_t>(kvImageInvalidRowBytes));
    }

    // Copy only the ROI plus kernel half-width halo from guest memory so small
    // regions of large panoramas do not allocate or touch the entire source.
    const uint64_t padX = call.kernelWidth / 2;
    const uint64_t padY = call.kernelHeight / 2;
    const uint64_t cropX0 = call.srcOffsetX > padX ? call.srcOffsetX - padX : 0;
    const uint64_t cropY0 = call.srcOffsetY > padY ? call.srcOffsetY - padY : 0;
    const uint64_t cropX1 = std::min<uint64_t>(
        call.srcWidth, uint64_t(call.srcOffsetX) + call.destWidth + padX);
    const uint64_t cropY1 = std::min<uint64_t>(
        call.srcHeight, uint64_t(call.srcOffsetY) + call.destHeight + padY);
    const uint64_t cropWidth = cropX1 - cropX0;
    const uint64_t cropHeight = cropY1 - cropY0;
    const uint64_t cropRowBytesTight = cropWidth * 4;
    const uint64_t cropSrcPackedBytes = cropHeight * cropRowBytesTight;
    const uint64_t destPackedBytes = uint64_t(call.destHeight) * destRowBytesTight;
    const uint64_t lastCropRowEnd = uint64_t(call.srcData) +
        (cropY1 - 1) * uint64_t(call.srcRowBytes) + cropX1 * 4;
    const uint64_t destSpan = uint64_t(call.destHeight - 1) * call.destRowBytes + destRowBytesTight;
    if(cropSrcPackedBytes > MaxImageBytes || destPackedBytes > MaxImageBytes ||
            lastCropRowEnd > uint64_t(UINT32_MAX) + 1 ||
            destSpan > UINT32_MAX ||
            !Range(call.destData, static_cast<uint32_t>(destSpan))) {
        return static_cast<uint32_t>(static_cast<int32_t>(kvImageBufferSizeMismatch));
    }

    std::vector<uint8_t> hostSrc(cropSrcPackedBytes);
    for(uint64_t row = 0; row < cropHeight; ++row) {
        const uint32_t rowAddr = static_cast<uint32_t>(
            uint64_t(call.srcData) + (cropY0 + row) * uint64_t(call.srcRowBytes) +
            cropX0 * 4);
        if(!read_guest_memory_with_permissions(rowAddr,
                hostSrc.data() + row * cropRowBytesTight,
                static_cast<size_t>(cropRowBytesTight), PROT_READ)) {
            return static_cast<uint32_t>(static_cast<int32_t>(kvImageInvalidParameter));
        }
    }

    std::vector<uint8_t> hostDest(destPackedBytes);
    vImage_Buffer srcBuf = {
        hostSrc.data(),
        static_cast<vImagePixelCount>(cropHeight),
        static_cast<vImagePixelCount>(cropWidth),
        static_cast<size_t>(cropRowBytesTight),
    };
    vImage_Buffer destBuf = {
        hostDest.data(), call.destHeight, call.destWidth,
        static_cast<size_t>(destRowBytesTight),
    };
    const vImage_Error result = vImageBoxConvolve_ARGB8888(
        &srcBuf, &destBuf, nullptr,
        static_cast<vImagePixelCount>(call.srcOffsetX - cropX0),
        static_cast<vImagePixelCount>(call.srcOffsetY - cropY0),
        call.kernelHeight, call.kernelWidth,
        bg ? *bg : nullptr, call.flags);
    if(result != kvImageNoError) {
        return static_cast<uint32_t>(static_cast<int32_t>(result));
    }

    for(uint32_t row = 0; row < call.destHeight; ++row) {
        const uint32_t rowAddr = static_cast<uint32_t>(
            uint64_t(call.destData) + uint64_t(row) * call.destRowBytes);
        if(!write_guest_memory_with_permissions(rowAddr,
                hostDest.data() + uint64_t(row) * destRowBytesTight,
                static_cast<size_t>(destRowBytesTight), PROT_WRITE)) {
            return static_cast<uint32_t>(static_cast<int32_t>(kvImageInvalidParameter));
        }
    }
    return static_cast<uint32_t>(kvImageNoError);
}
