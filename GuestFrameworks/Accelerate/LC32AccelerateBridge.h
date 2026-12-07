#ifndef LC32_ACCELERATE_BRIDGE_H
#define LC32_ACCELERATE_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

enum { LC32AccelerateABIVersion = 1 };

/* All pointers name guest float storage; strides count floats, not bytes.
 * a/b follow public argument order, including vsub/vdiv's reversed B,A order.
 * Scalar operations use scalar; reductions write one float to output and
 * ignore strideOutput. Fields unused by an operation are ignored. */
typedef struct {
    uint32_t version;
    uint32_t a, b, output, scalar;
    int32_t strideA, strideB, strideOutput;
    uint32_t count;
} LC32AccelerateCall;

typedef enum {
    LC32AccelerateVMul = 1,
    LC32AccelerateVAdd,
    LC32AccelerateVSub,
    LC32AccelerateVDiv,
    LC32AccelerateVDist,
    LC32AccelerateVSMul,
    LC32AccelerateVSDiv,
    LC32AccelerateVIntB,
    LC32AccelerateDotPr,
    LC32AccelerateSVESq,
} LC32AccelerateOpcode;

typedef struct {
    uint32_t version;
    uint32_t setupLog2n;
    uint32_t setupRadix;
    uint32_t realp;
    uint32_t imagp;
    int32_t ic0;
    int32_t ic1;
    uint32_t log2n0;
    uint32_t log2n1;
    int32_t direction;
} LC32AccelerateFFT2DCall;

typedef struct {
    uint32_t version;
    uint32_t srcData;
    uint32_t srcHeight;
    uint32_t srcWidth;
    uint32_t srcRowBytes;
    uint32_t destData;
    uint32_t destHeight;
    uint32_t destWidth;
    uint32_t destRowBytes;
    uint32_t srcOffsetX;
    uint32_t srcOffsetY;
    uint32_t kernelHeight;
    uint32_t kernelWidth;
    uint8_t backgroundColor[4];
    uint32_t hasBackgroundColor;
    uint32_t flags;
} LC32AccelerateBoxConvolveCall;

#ifdef __cplusplus
static_assert(sizeof(LC32AccelerateCall) == 36 &&
    offsetof(LC32AccelerateCall, strideA) == 20 &&
    offsetof(LC32AccelerateCall, count) == 32,
    "Accelerate request layout must match ARM32");
static_assert(sizeof(LC32AccelerateFFT2DCall) == 40,
    "Accelerate FFT2D layout must match ARM32");
static_assert(sizeof(LC32AccelerateBoxConvolveCall) == 64,
    "Accelerate BoxConvolve layout must match ARM32");
#else
_Static_assert(sizeof(LC32AccelerateCall) == 36 &&
    offsetof(LC32AccelerateCall, strideA) == 20 &&
    offsetof(LC32AccelerateCall, count) == 32,
    "Accelerate request layout must match ARM64");
_Static_assert(sizeof(LC32AccelerateFFT2DCall) == 40,
    "Accelerate FFT2D layout must match ARM64");
_Static_assert(sizeof(LC32AccelerateBoxConvolveCall) == 64,
    "Accelerate BoxConvolve layout must match ARM64");
#endif

#endif
