/*
 * The guest maps memory in 4 KiB pages, so every way of asking for the page
 * size has to answer 4096 on a 16 KiB host. Boehm's collector (Unity 3's Mono)
 * rounds each thread's stack top up to getpagesize() and scans up to it; with
 * 16384 it read past the stack's mapping (Robo5 crashed on launch).
 */
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/sysctl.h>
#include <unistd.h>

enum { kGuestPageSize = 4096 };

static int failures;
static char scratch[kGuestPageSize] __attribute__((aligned(kGuestPageSize)));

static void report(const char *name, int passed) {
    printf("page-size-%s: %s\n", name, passed ? "PASS" : "FAIL");
    if (!passed) ++failures;
}

static void report_value(const char *name, long long value) {
    if (value != kGuestPageSize) printf("  %s = %lld\n", name, value);
    report(name, value == kGuestPageSize);
}

/* Boehm GC_start_routine_head: the stack end it will scan up to. */
static void *stack_scan(void *argument) {
    int dummy = 0;
    const uintptr_t page = (uintptr_t)getpagesize();
    const uintptr_t end = ((uintptr_t)&dummy + page - 1) & ~(page - 1);
    for (uintptr_t at = (uintptr_t)&dummy & ~(uintptr_t)(kGuestPageSize - 1);
            at < end; at += kGuestPageSize) {
        if (vm_copy(mach_task_self(), at, kGuestPageSize,
                (vm_address_t)scratch) != KERN_SUCCESS) {
            printf("  stack %p: scan to 0x%lx leaves the mapping at 0x%lx\n",
                (void *)&dummy, (unsigned long)end, (unsigned long)at);
            *(int *)argument = 0;
            break;
        }
    }
    return NULL;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    report_value("getpagesize", getpagesize());
    report_value("sysconf", sysconf(_SC_PAGESIZE));
    report_value("vm_page_size", (long long)vm_page_size);

    vm_size_t hostPage = 0;
    host_page_size(mach_host_self(), &hostPage);
    report_value("host_page_size", (long long)hostPage);

    int mib[2] = { CTL_HW, HW_PAGESIZE };
    int value = 0;
    size_t length = sizeof(value);
    report("mib-result", sysctl(mib, 2, &value, &length, NULL, 0) == 0 &&
        length == sizeof(value));
    report_value("mib", value);

    /* The kernel fills a 64-bit buffer with a 64-bit value. */
    int64_t wide = -1;
    length = sizeof(wide);
    report("name-wide-result",
        sysctlbyname("hw.pagesize", &wide, &length, NULL, 0) == 0);
    printf("  hw.pagesize length %lu\n", (unsigned long)length);
    report_value("name-wide", length == sizeof(value) ? *(int *)&wide : wide);

    value = 0;
    length = sizeof(value);
    report("name-result",
        sysctlbyname("hw.pagesize", &value, &length, NULL, 0) == 0);
    report_value("name", value);

    length = 0;
    report("name-length",
        sysctlbyname("hw.pagesize", NULL, &length, NULL, 0) == 0 &&
        length != 0);
    printf("  hw.pagesize queried length %lu\n", (unsigned long)length);

    value = 0;
    length = sizeof(value);
    report("compat-name-result",
        sysctlbyname("hw.pagesize_compat", &value, &length, NULL, 0) == 0);
    report_value("compat-name", value);

    /* The name resolves to an OID of its own, not {CTL_HW, HW_PAGESIZE}. */
    int resolved[4];
    size_t count = 4;
    value = 0;
    length = sizeof(value);
    report("resolved-result",
        sysctlnametomib("hw.pagesize", resolved, &count) == 0 &&
        sysctl(resolved, (u_int)count, &value, &length, NULL, 0) == 0);
    report_value("resolved", value);

    char byte = 0x5a;
    length = sizeof(byte);
    errno = 0;
    report("short-buffer", sysctl(mib, 2, &byte, &length, NULL, 0) == -1 &&
        errno == ENOMEM && byte == 0x5a);

    /* Threads whose stacks end at every 4 KiB offset of a 16 KiB page. */
    int scanned = 1;
    for (int step = 0; step < 8; ++step) {
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_setstacksize(&attributes,
            65536 + (size_t)step * kGuestPageSize);
        pthread_t thread;
        if (pthread_create(&thread, &attributes, stack_scan, &scanned) != 0 ||
                pthread_join(thread, NULL) != 0) {
            scanned = 0;
        }
        pthread_attr_destroy(&attributes);
    }
    report("stack-scan", scanned);

    printf("page-size: %s\n", failures ? "FAIL" : "PASS");
    return failures != 0;
}
