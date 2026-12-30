#import <CoreFoundation/CoreFoundation.h>

#include <math.h>
#include <stdio.h>

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"

    /* Reference epoch: 2001-01-01 00:00:00.0 UTC */
    const CFGregorianDate epoch = CFAbsoluteTimeGetGregorianDate(0.0, NULL);
    const int epochPassed =
        epoch.year == 2001 && epoch.month == 1 && epoch.day == 1 &&
        epoch.hour == 0 && epoch.minute == 0 && fabs(epoch.second) < 1e-6;
    passed &= epochPassed;
    printf("cfdate-gregorian-epoch: %s (%d-%02d-%02d %02d:%02d:%.3f)\n",
        epochPassed ? "PASS" : "FAIL",
        (int)epoch.year, (int)epoch.month, (int)epoch.day,
        (int)epoch.hour, (int)epoch.minute, epoch.second);

    /* Known positive timestamp with fractional seconds:
     * 2001-01-01 + (365 + 31 + 28 + 14) days + 15:23:45.5 = 2002-03-15 15:23:45.5 UTC */
    const CFAbsoluteTime sampleTime =
        (365 + 31 + 28 + 14) * 86400.0 + 15 * 3600.0 + 23 * 60.0 + 45.5;
    const CFGregorianDate sample =
        CFAbsoluteTimeGetGregorianDate(sampleTime, NULL);
    const int samplePassed =
        sample.year == 2002 && sample.month == 3 && sample.day == 15 &&
        sample.hour == 15 && sample.minute == 23 &&
        fabs(sample.second - 45.5) < 1e-6;
    passed &= samplePassed;
    printf("cfdate-gregorian-sample-utc: %s (%d-%02d-%02d %02d:%02d:%.3f)\n",
        samplePassed ? "PASS" : "FAIL",
        (int)sample.year, (int)sample.month, (int)sample.day,
        (int)sample.hour, (int)sample.minute, sample.second);

    /* Negative timestamp (pre-2001 leap year): 2000-02-29 23:59:59.0 UTC
     * Mar(31)+Apr(30)+May(31)+Jun(30)+Jul(31)+Aug(31)+Sep(30)+Oct(31)+Nov(30)+Dec(31) = 306 days */
    const CFAbsoluteTime preEpochTime =
        -(306 * 86400.0) - 1.0;
    const CFGregorianDate preEpoch =
        CFAbsoluteTimeGetGregorianDate(preEpochTime, NULL);
    const int preEpochPassed =
        preEpoch.year == 2000 && preEpoch.month == 2 && preEpoch.day == 29 &&
        preEpoch.hour == 23 && preEpoch.minute == 59 &&
        fabs(preEpoch.second - 59.0) < 1e-6;
    passed &= preEpochPassed;
    printf("cfdate-gregorian-pre-epoch: %s (%d-%02d-%02d %02d:%02d:%.3f)\n",
        preEpochPassed ? "PASS" : "FAIL",
        (int)preEpoch.year, (int)preEpoch.month, (int)preEpoch.day,
        (int)preEpoch.hour, (int)preEpoch.minute, preEpoch.second);

    /* Explicit non-NULL timezone (UTC+09:00):
     * 2002-03-15 15:23:45.5 UTC -> 2002-03-16 00:23:45.5 UTC+9 */
    CFTimeZoneRef plus9 = CFTimeZoneCreateWithTimeIntervalFromGMT(
        kCFAllocatorDefault, 9 * 3600.0);
    const CFGregorianDate tzSample =
        CFAbsoluteTimeGetGregorianDate(sampleTime, plus9);
    const int tzPassed = plus9 != NULL &&
        tzSample.year == 2002 && tzSample.month == 3 && tzSample.day == 16 &&
        tzSample.hour == 0 && tzSample.minute == 23 &&
        fabs(tzSample.second - 45.5) < 1e-6;
    if(plus9) CFRelease(plus9);
    passed &= tzPassed;
    printf("cfdate-gregorian-timezone: %s (%d-%02d-%02d %02d:%02d:%.3f)\n",
        tzPassed ? "PASS" : "FAIL",
        (int)tzSample.year, (int)tzSample.month, (int)tzSample.day,
        (int)tzSample.hour, (int)tzSample.minute, tzSample.second);

    #pragma clang diagnostic pop

    return !passed;
}
