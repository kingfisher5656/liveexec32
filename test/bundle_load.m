#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>

// Deliberately do not link Metal. Unity 5 loads it at runtime and calls
// MTLCreateSystemDefaultDevice without checking dlsym's result.
int main(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle bundleWithPath:
            @"/System/Library/Frameworks/Metal.framework"];
        if(!bundle) {
            puts("bundle guest load: SKIP (native bundle unavailable)");
            return 77;
        }
        void *program = dlopen(NULL, RTLD_LAZY | RTLD_LOCAL);
        BOOL valid = !dlsym(program, "MTLCreateSystemDefaultDevice");
        valid = valid && [bundle load];
        id (*create)(void) = (id (*)(void))dlsym(
            program, "MTLCreateSystemDefaultDevice");
        // This executable does not require Metal: no device, as on ARM32.
        valid = valid && create && create() == nil;
        NSError *error = nil;
        valid = valid && [bundle loadAndReturnError:&error] && !error;
        // Unity unloads the bundle again when there is no device.
        [bundle unload];
        valid = valid && [bundle load] &&
            dlsym(program, "MTLCreateSystemDefaultDevice") == (void *)create;

        NSString *empty = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"lc32-empty.bundle"];
        [[NSFileManager defaultManager] createDirectoryAtPath:empty
            withIntermediateDirectories:YES attributes:nil error:NULL];
        NSBundle *resources = [NSBundle bundleWithPath:empty];
        error = nil;
        valid = valid && resources && ![resources load] &&
            ![resources loadAndReturnError:&error] && error;
        puts(valid ? "bundle guest load: PASS" : "bundle guest load: FAIL");
        return !valid;
    }
}
