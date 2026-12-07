/* Public-API regression for the ten vDSP imports used by WheresMyXYY.
 * Native oracle: xcrun clang -O2 -Wall -Wextra -Werror accelerate_vdsp.c
 *                 -framework Accelerate -o /private/tmp/lc32-vdsp-native
 */
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__arm__) && !defined(__LP64__)
_Static_assert(sizeof(vDSP_Stride) == 4, "guest stride must be signed ARM32 long");
_Static_assert(sizeof(vDSP_Length) == 4, "guest count must be ARM32 unsigned long");
#endif

enum Operation { Dot, Squares, Add, Distance, Divide, Interpolate,
                 Multiply, ScalarDivide, ScalarMultiply, Subtract, OperationCount };
static const char *names[] = {"dotpr", "svesq", "vadd", "vdist", "vdiv",
                             "vintb", "vmul", "vsdiv", "vsmul", "vsub"};
static const float guard = -12345.0f;
static unsigned checks, failures;

typedef struct {
    float *storage;
    float *first;
    size_t size;
} Vector;

static void check(const char *name, int passed) {
    printf("vDSP-%s: %s\n", name, passed ? "PASS" : "FAIL");
    ++checks;
    failures += !passed;
}

static Vector vector(vDSP_Length count, vDSP_Stride stride, unsigned seed) {
    size_t span = count ? 1 + (count - 1) * (size_t)(stride < 0 ? -stride : stride) : 1;
    Vector result = {calloc(span + 2, sizeof(float)), NULL, span + 2};
    if(!result.storage) { perror("allocate vDSP fixture"); exit(2); }
    result.first = result.storage + 1 + (stride < 0 ? span - 1 : 0);
    for(size_t i = 0; i < result.size; ++i)
        result.storage[i] = !seed || i == 0 || i == result.size - 1 ? guard :
            (1.0f + (float)((i * seed) % 19) * 0.125f) * (i % 3 ? 1.0f : -1.0f);
    return result;
}

static float *copy(const Vector *source) {
    float *result = malloc(source->size * sizeof(float));
    if(!result) { perror("copy vDSP fixture"); exit(2); }
    memcpy(result, source->storage, source->size * sizeof(float));
    return result;
}

static int closeEnough(float actual, float expected) {
    /* The SDK explicitly permits reassociation and does not promise IEEE-754
     * behavior for NaNs/infinities. Do not require payloads or exact rounding. */
    if(!isfinite(expected)) return !isfinite(actual);
    if(expected == guard) return actual == guard; // Untouched gaps/canaries.
    return isfinite(actual) && fabsf(actual - expected) <=
        0.00003f * fmaxf(1.0f, fabsf(expected));
}

static void call(enum Operation operation, const float *a, vDSP_Stride ia,
                 const float *b, vDSP_Stride ib, const float *scalar,
                 float *output, vDSP_Stride io, vDSP_Length count) {
    switch(operation) {
        case Dot: vDSP_dotpr(a, ia, b, ib, output, count); break;
        case Squares: vDSP_svesq(a, ia, output, count); break;
        case Add: vDSP_vadd(a, ia, b, ib, output, io, count); break;
        case Distance: vDSP_vdist(a, ia, b, ib, output, io, count); break;
        case Divide: vDSP_vdiv(a, ia, b, ib, output, io, count); break;
        case Interpolate: vDSP_vintb(a, ia, b, ib, scalar, output, io, count); break;
        case Multiply: vDSP_vmul(a, ia, b, ib, output, io, count); break;
        case ScalarDivide: vDSP_vsdiv(a, ia, scalar, output, io, count); break;
        case ScalarMultiply: vDSP_vsmul(a, ia, scalar, output, io, count); break;
        case Subtract: vDSP_vsub(a, ia, b, ib, output, io, count); break;
        default: abort();
    }
}

static float reference(enum Operation operation, float a, float b, float scalar) {
    switch(operation) {
        case Add: return a + b;
        case Distance: return sqrtf(a * a + b * b);
        // Apple's real-vector subtraction/division take the denominator or
        // subtrahend FIRST, unlike their mathematical pseudocode argument names.
        case Divide: return b / a;
        case Interpolate: return a + scalar * (b - a);
        case Multiply: return a * b;
        case ScalarDivide: return a / scalar;
        case ScalarMultiply: return a * scalar;
        case Subtract: return b - a;
        default: abort();
    }
}

static void run(enum Operation operation, const char *label, vDSP_Length count,
                vDSP_Stride ia, vDSP_Stride ib, vDSP_Stride io, int alias,
                float scalar, int special) {
    Vector a = vector(count, ia, 3), b = vector(count, ib, 7), c = vector(count, io, 0);
    if(special) {
        const float values[] = {NAN, INFINITY, -INFINITY, 3.0f, -4.0f};
        for(vDSP_Length i = 0; i < count; ++i) {
            a.first[(vDSP_Stride)i * ia] = values[i % 5];
            b.first[(vDSP_Stride)i * ib] = 2.0f;
        }
    }
    Vector *output = alias == 1 ? &a : alias == 2 ? &b : &c;
    if(alias) io = alias == 1 ? ia : ib;
    float *aBefore = copy(&a), *bBefore = copy(&b), *expected = copy(output);
    float *expectedFirst = expected + (output->first - output->storage);
    if(operation == Dot || operation == Squares) {
        double sum = 0;
        for(vDSP_Length i = 0; i < count; ++i) {
            double av = a.first[(vDSP_Stride)i * ia];
            sum += av * (operation == Dot ? b.first[(vDSP_Stride)i * ib] : av);
        }
        expectedFirst[0] = (float)sum;
    } else {
        for(vDSP_Length i = 0; i < count; ++i)
            expectedFirst[(vDSP_Stride)i * io] = reference(operation,
                a.first[(vDSP_Stride)i * ia], b.first[(vDSP_Stride)i * ib], scalar);
    }
    float scalarBefore = scalar;
    call(operation, a.first, ia, b.first, ib, &scalar, output->first, io, count);
    int valid = scalar == scalarBefore &&
        (alias == 1 || !memcmp(a.storage, aBefore, a.size * sizeof(float))) &&
        (alias == 2 || !memcmp(b.storage, bBefore, b.size * sizeof(float)));
    for(size_t i = 0; i < output->size; ++i) {
        if(!closeEnough(output->storage[i], expected[i])) {
            fprintf(stderr, "%s/%s: slot %zu got %.9g, expected %.9g\n",
                    names[operation], label, i, output->storage[i], expected[i]);
            valid = 0;
            break;
        }
    }
    char name[128];
    snprintf(name, sizeof(name), "%s/%s", names[operation], label);
    check(name, valid);
    free(expected); free(aBefore); free(bBefore);
    free(a.storage); free(b.storage); free(c.storage);
}

int main(void) {
    const struct {
        const char *name;
        vDSP_Length count;
        vDSP_Stride a, b, output;
    } cases[] = {
        {"unit", 9, 1, 1, 1},
        {"nonunit", 9, 2, 3, 2},
        {"negative", 9, -2, -3, -2},
        {"mixed-sign", 9, -2, 3, -3},
        {"broadcast-first", 9, 0, 2, 1},
        {"broadcast-second", 9, 2, 0, 1},
        // Constant inputs make repeated writes independent of store order.
        {"zero-strides", 9, 0, 0, 0},
        {"zero-count", 0, -2, 3, -3},
        {"cross-page", 4099, 1, 1, 1},
        {"cross-page-strided", 4099, -2, 3, -2},
    };
    for(enum Operation operation = Dot; operation < OperationCount; ++operation) {
        for(size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
            run(operation, cases[i].name, cases[i].count, cases[i].a, cases[i].b,
                cases[i].output, 0, 0.25f, 0);
        if(operation != Dot && operation != Squares) {
            run(operation, "in-place-first", 9, 1, 1, 1, 1, 0.25f, 0);
            run(operation, "in-place-second", 9, 1, 1, 1, 2, 0.25f, 0);
            run(operation, "in-place-negative", 9, -2, 3, -2, 1, 0.25f, 0);
        }
        run(operation, "nonfinite", 5, 1, 1, 1, 0, 0.25f, 1);
    }
    run(Interpolate, "weight-zero", 9, 2, -2, 3, 0, 0.0f, 0);
    run(Interpolate, "weight-one", 9, 2, -2, 3, 0, 1.0f, 0);
    run(Interpolate, "extrapolation", 9, 2, -2, 3, 0, 1.5f, 0);
    run(ScalarDivide, "negative-scalar", 9, -2, 1, 3, 0, -2.0f, 0);
    run(ScalarMultiply, "zero-scalar", 9, -2, 1, 3, 0, 0.0f, 0);

    // Cycloramic panorama stitcher & blur Accelerate additions:
    {
        float in[4] = {-3.0f, 2.5f, 0.0f, 4.0f};
        float out[4] = {};
        vDSP_vsq(in, 1, out, 1, 4);
        check("vsq", out[0] == 9.0f && out[1] == 6.25f &&
                     out[2] == 0.0f && out[3] == 16.0f);

        float sa[3] = {1.0f, 2.0f, 3.0f};
        float sb[3] = {10.0f, 20.0f, 30.0f};
        vDSP_vswap(sa, 1, sb, 1, 3);
        check("vswap", sa[0] == 10.0f && sa[2] == 30.0f &&
                       sb[0] == 1.0f && sb[2] == 3.0f);

        float interleaved[8] = {1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f, 7.0f, 8.0f};
        float zr[4] = {}, zi[4] = {};
        DSPSplitComplex z = {zr, zi};
        vDSP_ctoz((const DSPComplex *)interleaved, 2, &z, 1, 4);
        float roundtrip[8] = {};
        vDSP_ztoc(&z, 1, (DSPComplex *)roundtrip, 2, 4);
        int ctozOk = zr[0] == 1.0f && zi[0] == 2.0f && zr[3] == 7.0f && zi[3] == 8.0f;
        for(int i = 0; i < 8; ++i) ctozOk = ctozOk && (roundtrip[i] == interleaved[i]);
        check("ctoz-ztoc", ctozOk);

        float ar[2] = {1.0f, 3.0f}, ai[2] = {2.0f, 4.0f};
        float br[2] = {5.0f, 7.0f}, bi[2] = {6.0f, 8.0f};
        float cr[2] = {}, ci[2] = {};
        DSPSplitComplex za = {ar, ai}, zb = {br, bi}, zc = {cr, ci};
        vDSP_zvmul(&za, 1, &zb, 1, &zc, 1, 2, 1);
        int zmulPosOk = cr[0] == -7.0f && ci[0] == 16.0f &&
                        cr[1] == -11.0f && ci[1] == 52.0f;
        vDSP_zvmul(&za, 1, &zb, 1, &zc, 1, 2, -1);
        // conj(1+2i)*(5+6i) = (1-2i)*(5+6i) = 17 - 4i
        // conj(3+4i)*(7+8i) = (3-4i)*(7+8i) = 53 - 4i
        int zmulConjOk = cr[0] == 17.0f && ci[0] == -4.0f &&
                         cr[1] == 53.0f && ci[1] == -4.0f;
        check("zvmul", zmulPosOk && zmulConjOk);

        // 2D real-to-complex FFT round-trip: 8x8 real image -> 4x8 split complex
        FFTSetup setup = vDSP_create_fftsetup(3, kFFTRadix2);
        float raw[64], rbuf[32], ibuf[32], tr[32], ti[32], outRaw[64];
        for(int i = 0; i < 64; ++i) raw[i] = (float)((i * 7) % 13) - 6.0f;
        DSPSplitComplex split = {rbuf, ibuf};
        DSPSplitComplex temp = {tr, ti};
        vDSP_ctoz((const DSPComplex *)raw, 2, &split, 1, 32);
        vDSP_fft2d_zript(setup, &split, 1, 0, &temp, 3, 3, kFFTDirection_Forward);
        vDSP_fft2d_zript(setup, &split, 1, 0, &temp, 3, 3, kFFTDirection_Inverse);
        vDSP_ztoc(&split, 1, (DSPComplex *)outRaw, 2, 32);
        vDSP_destroy_fftsetup(setup);
        // Apple vDSP_fft2d_zript forward*inverse scales by 2 * N0 * N1 = 128
        int fftOk = setup != NULL;
        for(int i = 0; i < 64; ++i) {
            if(fabsf(outRaw[i] / 128.0f - raw[i]) > 1e-3f) {
                fprintf(stderr, "fft2d[%d]: got %.6f expected %.6f\n",
                        i, outRaw[i] / 128.0f, raw[i]);
                fftOk = 0;
                break;
            }
        }
        check("fft2d-zript-roundtrip", fftOk);

        // Bottom-up 32x32 real 2D FFT (negative row stride ic1 = -16)
        float buRaw[32 * 32], buReal[32 * 16], buImag[32 * 16], buOut[32 * 32];
        float buTmpReal[32 * 16], buTmpImag[32 * 16];
        for(int i = 0; i < 32 * 32; ++i) {
            buRaw[i] = sinf((float)i * 0.17f) + 0.25f * cosf((float)i * 0.05f);
        }
        DSPSplitComplex buSplit = {buReal, buImag};
        DSPSplitComplex buTmp = {buTmpReal, buTmpImag};
        vDSP_ctoz((const DSPComplex *)buRaw, 2, &buSplit, 1, 32 * 16);
        DSPSplitComplex buLastRow = {buReal + 31 * 16, buImag + 31 * 16};
        FFTSetup buSetup = vDSP_create_fftsetup(5, kFFTRadix2);
        vDSP_fft2d_zript(buSetup, &buLastRow, 1, -16, &buTmp, 5, 5, kFFTDirection_Forward);
        vDSP_fft2d_zript(buSetup, &buLastRow, 1, -16, &buTmp, 5, 5, kFFTDirection_Inverse);
        vDSP_destroy_fftsetup(buSetup);
        vDSP_ztoc(&buSplit, 1, (DSPComplex *)buOut, 2, 32 * 16);
        int buOk = 1;
        for(int i = 0; i < 32 * 32; ++i) {
            if(fabsf(buOut[i] / 2048.0f - buRaw[i]) > 1e-3f) {
                fprintf(stderr, "bu-fft2d[%d]: got %.6f expected %.6f\n",
                        i, buOut[i] / 2048.0f, buRaw[i]);
                buOk = 0;
                break;
            }
        }
        check("fft2d-zript-bottom-up", buOk);

        // Reversed-column 32x32 real 2D FFT (negative column stride ic0 = -1, ic1 = 16)
        float rcReal[32 * 16], rcImag[32 * 16], refReal[32 * 16], refImag[32 * 16];
        for(int r = 0; r < 32; ++r) {
            for(int c = 0; c < 16; ++c) {
                float rv = sinf((float)(r * 16 + c) * 0.13f);
                float iv = cosf((float)(r * 16 + c) * 0.19f);
                refReal[r * 16 + c] = rv;
                refImag[r * 16 + c] = iv;
                rcReal[r * 16 + (15 - c)] = rv;
                rcImag[r * 16 + (15 - c)] = iv;
            }
        }
        DSPSplitComplex refSplit = {refReal, refImag};
        DSPSplitComplex rcSplit = {rcReal + 15, rcImag + 15};
        FFTSetup rcSetup = vDSP_create_fftsetup(5, kFFTRadix2);
        vDSP_fft2d_zript(rcSetup, &refSplit, 1, 16, &buTmp, 5, 5, kFFTDirection_Forward);
        vDSP_fft2d_zript(rcSetup, &rcSplit, -1, 16, &buTmp, 5, 5, kFFTDirection_Forward);
        vDSP_destroy_fftsetup(rcSetup);
        int rcOk = 1;
        for(int r = 0; r < 32 && rcOk; ++r) {
            for(int c = 0; c < 16; ++c) {
                if(fabsf(rcReal[r * 16 + (15 - c)] - refReal[r * 16 + c]) > 1e-2f ||
                   fabsf(rcImag[r * 16 + (15 - c)] - refImag[r * 16 + c]) > 1e-2f) {
                    rcOk = 0;
                    break;
                }
            }
        }
        check("fft2d-zript-reversed-cols", rcOk);

        // vImageBoxConvolve_ARGB8888 on an 8x8 constant image -> must preserve color
        uint8_t srcPixels[8 * 8 * 4];
        uint8_t dstPixels[8 * 8 * 4];
        for(int i = 0; i < 64; ++i) {
            srcPixels[i * 4 + 0] = 255;
            srcPixels[i * 4 + 1] = 40;
            srcPixels[i * 4 + 2] = 120;
            srcPixels[i * 4 + 3] = 200;
        }
        memset(dstPixels, 0, sizeof(dstPixels));
        vImage_Buffer srcBuf = {srcPixels, 8, 8, 8 * 4};
        vImage_Buffer dstBuf = {dstPixels, 8, 8, 8 * 4};
        vImage_Error tempSize = vImageBoxConvolve_ARGB8888(
            &srcBuf, &dstBuf, NULL, 0, 0, 3, 3, NULL,
            kvImageEdgeExtend | kvImageGetTempBufferSize);
        vImage_Error blurErr = vImageBoxConvolve_ARGB8888(
            &srcBuf, &dstBuf, NULL, 0, 0, 3, 3, NULL, kvImageEdgeExtend);
        int blurOk = (tempSize >= 0) && (blurErr == kvImageNoError);
        for(int i = 0; i < 64 && blurOk; ++i) {
            if(dstPixels[i * 4 + 0] != 255 || dstPixels[i * 4 + 1] != 40 ||
               dstPixels[i * 4 + 2] != 120 || dstPixels[i * 4 + 3] != 200) {
                blurOk = 0;
            }
        }
        check("vImageBoxConvolve-ARGB8888", blurOk);

        // Small ROI (4x4 at offset 1,1) inside an >64 MiB source (8192x2160 ARGB8888)
        size_t bigRowBytes = 8192u * 4u;
        size_t bigBytes = 2160u * bigRowBytes;
        uint8_t *bigSrc = (uint8_t *)calloc(1, bigBytes);
        int bigRoiOk = 0;
        if(bigSrc) {
            for(int y = 0; y < 6; ++y) {
                for(int x = 0; x < 6; ++x) {
                    uint8_t *px = bigSrc + (size_t)y * bigRowBytes + (size_t)x * 4u;
                    px[0] = 255; px[1] = 18; px[2] = 90; px[3] = 180;
                }
            }
            uint8_t roiDst[4 * 4 * 4];
            memset(roiDst, 0, sizeof(roiDst));
            vImage_Buffer bigSrcBuf = {bigSrc, 2160, 8192, bigRowBytes};
            vImage_Buffer roiDstBuf = {roiDst, 4, 4, 4 * 4};
            vImage_Error roiErr = vImageBoxConvolve_ARGB8888(
                &bigSrcBuf, &roiDstBuf, NULL, 1, 1, 3, 3, NULL, kvImageEdgeExtend);
            bigRoiOk = (roiErr == kvImageNoError);
            for(int i = 0; i < 16 && bigRoiOk; ++i) {
                if(roiDst[i * 4 + 0] != 255 || roiDst[i * 4 + 1] != 18 ||
                   roiDst[i * 4 + 2] != 90 || roiDst[i * 4 + 3] != 180) {
                    bigRoiOk = 0;
                }
            }
            free(bigSrc);
        }
        check("vImageBoxConvolve-large-roi", bigRoiOk);
    }

    printf("vDSP summary: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
