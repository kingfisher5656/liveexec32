/*
 * Where mmap and mach_vm_map place memory when the caller leaves it to them: the
 * first gap that is big enough and aligned (Dynarmic_mem_reserve). Also prints
 * how long a mapping takes when a lot of memory is mapped already.
 */
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/time.h>

extern kern_return_t mach_vm_map(vm_map_t, mach_vm_address_t *, mach_vm_size_t,
    mach_vm_offset_t, int, mem_entry_name_port_t, memory_object_offset_t,
    boolean_t, vm_prot_t, vm_prot_t, vm_inherit_t);

#define PAGE 0x1000u
#define CHECK(x) do { if(!(x)) { printf("line %d: %s\n", __LINE__, #x); failures++; } } while(0)

static double Now(void) {
    struct timeval t;
    gettimeofday(&t, NULL);
    return t.tv_sec + t.tv_usec / 1e6;
}

static uint8_t *Map(void *hint, size_t size) {
    void *p = mmap(hint, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}

int main(void) {
    int failures = 0;

    /* A region nothing else uses, so that the gaps are known. */
    const uintptr_t base = 0x60000000;
    enum { Pages = 1024 };
    uint8_t *region = mmap((void *)base, Pages * PAGE, PROT_READ | PROT_WRITE,
        MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
    if(region != (uint8_t *)base) {
        printf("FAILED: no fixed mapping\n");
        return 1;
    }
    for(unsigned i = 0; i < Pages; i++) region[i * PAGE] = (uint8_t)i;

    /* Gaps of 1 page at 63, 2 at 64+63 (across a word), 5 at 301, 70 at 600. */
    munmap(region + 63 * PAGE, PAGE);
    munmap(region + 127 * PAGE, 2 * PAGE);
    munmap(region + 301 * PAGE, 5 * PAGE);
    munmap(region + 600 * PAGE, 70 * PAGE);
    CHECK(Map(region, 70 * PAGE) == region + 600 * PAGE);
    CHECK(Map(region, 3 * PAGE) == region + 301 * PAGE);
    CHECK(Map(region, 2 * PAGE) == region + 127 * PAGE);
    CHECK(Map(region, PAGE) == region + 63 * PAGE);
    CHECK(Map(region, 2 * PAGE) == region + 304 * PAGE);
    CHECK(Map(region, PAGE) == region + Pages * PAGE);
    munmap(region + Pages * PAGE, PAGE);
    /* A hint inside the gap, and one past it. */
    munmap(region + 600 * PAGE, 70 * PAGE);
    CHECK(Map(region + 610 * PAGE, 4 * PAGE) == region + 610 * PAGE);
    CHECK(Map(region + 601 * PAGE, 10 * PAGE) == region + 614 * PAGE);
    /* 16 KiB alignment, wherever the search starts. */
    mach_vm_address_t aligned = (uintptr_t)(region + 601 * PAGE);
    CHECK(mach_vm_map(mach_task_self(), &aligned, 4 * PAGE, 4 * PAGE - 1,
        VM_FLAGS_ANYWHERE, MACH_PORT_NULL, 0, FALSE, VM_PROT_DEFAULT,
        VM_PROT_ALL, VM_INHERIT_DEFAULT) == KERN_SUCCESS);
    CHECK(aligned != 0 && aligned % (4 * PAGE) == 0);
    printf("aligned mapping at %#llx\n", (unsigned long long)aligned);
    /* Untouched neighbours keep their contents; new pages are zero. */
    CHECK(region[62 * PAGE] == 62 && region[306 * PAGE] == (uint8_t)306);
    CHECK(region[63 * PAGE] == 0 && region[610 * PAGE] == 0);
    /* Nothing that big is left: an error, and the process lives on. */
    CHECK(Map((void *)0xf0000000, 0x20000000) == NULL);

    /* 256 MiB in pieces, then many small mappings behind them. */
    for(int i = 0; i < 64; i++) CHECK(Map(NULL, 4 << 20) != NULL);
    uint8_t *small[500];
    const double start = Now();
    for(int i = 0; i < 500; i++) small[i] = Map(NULL, 16 * PAGE);
    printf("mmap with 256 MiB mapped: %.1f us each\n", (Now() - start) / 500 * 1e6);
    for(int i = 0; i < 500; i++) {
        CHECK(small[i] != NULL);
        if(i) CHECK(small[i] != small[i - 1]);
    }

    printf(failures ? "FAILED (%d)\n" : "passed\n", failures);
    return failures != 0;
}
