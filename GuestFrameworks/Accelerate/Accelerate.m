#import <Accelerate/Accelerate.h>
#import <LC32/LC32.h>
#include "LC32AccelerateBridge.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t dispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t dispatcher;
static uint64_t fft2dDispatcher;
static uint64_t boxConvolveDispatcher;

static void ResolveDispatcher(void) {
    dispatcher = LC32Dlsym("LC32_Accelerate_Dispatch", YES);
    fft2dDispatcher = LC32Dlsym("LC32_Accelerate_FFT2D_ZRIPT", YES);
    boxConvolveDispatcher = LC32Dlsym(
        "LC32_Accelerate_vImageBoxConvolve_ARGB8888", YES);
}

static void Dispatch(LC32AccelerateOpcode operation,
        const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB,
        float *output, vDSP_Stride strideOutput,
        const float *scalar, vDSP_Length count) {
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    const LC32AccelerateCall call = {
        .version = LC32AccelerateABIVersion,
        .a = (uint32_t)(uintptr_t)a,
        .b = (uint32_t)(uintptr_t)b,
        .output = (uint32_t)(uintptr_t)output,
        .scalar = (uint32_t)(uintptr_t)scalar,
        .strideA = strideA, .strideB = strideB,
        .strideOutput = strideOutput, .count = count,
    };
    if(!dispatcher || !LC32InvokeHostCRet32(dispatcher,
            (uint32_t)operation, (uint32_t)(uintptr_t)&call)) {
        CRSetCrashLogMessage("Accelerate vDSP bridge: invalid request or inaccessible guest vector");
    }
}

// Keep the public positional order: vsub and vdiv take B before A.
#define VECTOR_PAIR(name, operation) \
    void name(const float *a, vDSP_Stride strideA, \
              const float *b, vDSP_Stride strideB, \
              float *output, vDSP_Stride strideOutput, vDSP_Length count) { \
        Dispatch(operation, a, strideA, b, strideB, output, strideOutput, NULL, count); \
    }
VECTOR_PAIR(vDSP_vmul, LC32AccelerateVMul)
VECTOR_PAIR(vDSP_vadd, LC32AccelerateVAdd)
VECTOR_PAIR(vDSP_vsub, LC32AccelerateVSub)
VECTOR_PAIR(vDSP_vdiv, LC32AccelerateVDiv)
VECTOR_PAIR(vDSP_vdist, LC32AccelerateVDist)

#define VECTOR_SCALAR(name, operation) \
    void name(const float *a, vDSP_Stride strideA, const float *scalar, \
              float *output, vDSP_Stride strideOutput, vDSP_Length count) { \
        Dispatch(operation, a, strideA, NULL, 0, output, strideOutput, scalar, count); \
    }
VECTOR_SCALAR(vDSP_vsmul, LC32AccelerateVSMul)
VECTOR_SCALAR(vDSP_vsdiv, LC32AccelerateVSDiv)

void vDSP_vintb(const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB, const float *scalar,
        float *output, vDSP_Stride strideOutput, vDSP_Length count) {
    Dispatch(LC32AccelerateVIntB, a, strideA, b, strideB,
        output, strideOutput, scalar, count);
}

void vDSP_dotpr(const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB, float *output, vDSP_Length count) {
    Dispatch(LC32AccelerateDotPr, a, strideA, b, strideB, output, 0, NULL, count);
}

void vDSP_svesq(const float *a, vDSP_Stride strideA, float *output, vDSP_Length count) {
    Dispatch(LC32AccelerateSVESq, a, strideA, NULL, 0, output, 0, NULL, count);
}

void vDSP_vsq(const float *a, vDSP_Stride strideA,
              float *output, vDSP_Stride strideOutput, vDSP_Length count) {
    for(vDSP_Length n = 0; n < count; ++n) {
        const float v = a[(intptr_t)n * strideA];
        output[(intptr_t)n * strideOutput] = v * v;
    }
}

void vDSP_vswap(float *a, vDSP_Stride strideA,
                float *b, vDSP_Stride strideB, vDSP_Length count) {
    for(vDSP_Length n = 0; n < count; ++n) {
        float *pa = a + (intptr_t)n * strideA;
        float *pb = b + (intptr_t)n * strideB;
        const float tmp = *pa;
        *pa = *pb;
        *pb = tmp;
    }
}

void vDSP_ctoz(const DSPComplex *c, vDSP_Stride ic,
               const DSPSplitComplex *z, vDSP_Stride iz, vDSP_Length count) {
    const float *src = (const float *)c;
    for(vDSP_Length n = 0; n < count; ++n) {
        const intptr_t srcOffset = (intptr_t)n * ic;
        const intptr_t dstOffset = (intptr_t)n * iz;
        z->realp[dstOffset] = src[srcOffset];
        z->imagp[dstOffset] = src[srcOffset + 1];
    }
}

void vDSP_ztoc(const DSPSplitComplex *z, vDSP_Stride iz,
               DSPComplex *c, vDSP_Stride ic, vDSP_Length count) {
    float *dst = (float *)c;
    for(vDSP_Length n = 0; n < count; ++n) {
        const intptr_t srcOffset = (intptr_t)n * iz;
        const intptr_t dstOffset = (intptr_t)n * ic;
        dst[dstOffset] = z->realp[srcOffset];
        dst[dstOffset + 1] = z->imagp[srcOffset];
    }
}

void vDSP_zvmul(const DSPSplitComplex *a, vDSP_Stride ia,
                const DSPSplitComplex *b, vDSP_Stride ib,
                const DSPSplitComplex *c, vDSP_Stride ic,
                vDSP_Length count, int conjugate) {
    for(vDSP_Length n = 0; n < count; ++n) {
        const intptr_t oa = (intptr_t)n * ia;
        const intptr_t ob = (intptr_t)n * ib;
        const intptr_t oc = (intptr_t)n * ic;
        const float ar = a->realp[oa];
        const float ai = a->imagp[oa];
        const float br = b->realp[ob];
        const float bi = b->imagp[ob];
        if(conjugate < 0) {
            c->realp[oc] = ar * br + ai * bi;
            c->imagp[oc] = ar * bi - ai * br;
        } else {
            c->realp[oc] = ar * br - ai * bi;
            c->imagp[oc] = ar * bi + ai * br;
        }
    }
}

typedef struct {
    uint32_t magic;
    uint32_t log2n;
    uint32_t radix;
} LC32GuestFFTSetup;

static const uint32_t LC32GuestFFTSetupMagic = 0x46465432u;

FFTSetup vDSP_create_fftsetup(vDSP_Length log2n, FFTRadix radix) {
    if(log2n > 20 || (radix != kFFTRadix2 && radix != kFFTRadix3 &&
                      radix != kFFTRadix5)) {
        return NULL;
    }
    LC32GuestFFTSetup *setup = malloc(sizeof(*setup));
    if(!setup) return NULL;
    setup->magic = LC32GuestFFTSetupMagic;
    setup->log2n = (uint32_t)log2n;
    setup->radix = (uint32_t)radix;
    return (FFTSetup)setup;
}

void vDSP_destroy_fftsetup(FFTSetup setup) {
    free(setup);
}

void vDSP_fft2d_zript(FFTSetup setup, const DSPSplitComplex *c,
                      vDSP_Stride ic0, vDSP_Stride ic1,
                      const DSPSplitComplex *buffer __attribute__((unused)),
                      vDSP_Length log2n0, vDSP_Length log2n1,
                      FFTDirection direction) {
    const LC32GuestFFTSetup *guestSetup = (const LC32GuestFFTSetup *)setup;
    if(!guestSetup || guestSetup->magic != LC32GuestFFTSetupMagic ||
       !c || !c->realp || !c->imagp) {
        return;
    }
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    const LC32AccelerateFFT2DCall call = {
        .version = LC32AccelerateABIVersion,
        .setupLog2n = guestSetup->log2n,
        .setupRadix = guestSetup->radix,
        .realp = (uint32_t)(uintptr_t)c->realp,
        .imagp = (uint32_t)(uintptr_t)c->imagp,
        .ic0 = (int32_t)ic0,
        .ic1 = (int32_t)ic1,
        .log2n0 = (uint32_t)log2n0,
        .log2n1 = (uint32_t)log2n1,
        .direction = (int32_t)direction,
    };
    if(!fft2dDispatcher || !LC32InvokeHostCRet32(fft2dDispatcher,
            (uint32_t)(uintptr_t)&call, 0, 0)) {
        CRSetCrashLogMessage("Accelerate vDSP_fft2d_zript bridge failed");
    }
}

vImage_Error vImageBoxConvolve_ARGB8888(
        const vImage_Buffer *src, const vImage_Buffer *dest,
        void *tempBuffer __attribute__((unused)),
        vImagePixelCount srcOffsetToROI_X, vImagePixelCount srcOffsetToROI_Y,
        uint32_t kernel_height, uint32_t kernel_width,
        const Pixel_8888 backgroundColor, vImage_Flags flags) {
    if(!src || !dest) return kvImageNullPointerArgument;
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    LC32AccelerateBoxConvolveCall call = {
        .version = LC32AccelerateABIVersion,
        .srcData = (uint32_t)(uintptr_t)src->data,
        .srcHeight = (uint32_t)src->height,
        .srcWidth = (uint32_t)src->width,
        .srcRowBytes = (uint32_t)src->rowBytes,
        .destData = (uint32_t)(uintptr_t)dest->data,
        .destHeight = (uint32_t)dest->height,
        .destWidth = (uint32_t)dest->width,
        .destRowBytes = (uint32_t)dest->rowBytes,
        .srcOffsetX = (uint32_t)srcOffsetToROI_X,
        .srcOffsetY = (uint32_t)srcOffsetToROI_Y,
        .kernelHeight = kernel_height,
        .kernelWidth = kernel_width,
        .hasBackgroundColor = backgroundColor != NULL,
        .flags = flags,
    };
    if(backgroundColor) {
        memcpy(call.backgroundColor, backgroundColor, 4);
    }
    if(!boxConvolveDispatcher) return kvImageInternalError;
    return (vImage_Error)(int32_t)LC32InvokeHostCRet32(
        boxConvolveDispatcher, (uint32_t)(uintptr_t)&call, 0, 0);
}
