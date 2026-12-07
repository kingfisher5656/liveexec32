#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#include <dlfcn.h>

static char LC32BundleGuestExecutableLoadedGlobally;

/* -[NSBundle load] makes a framework's symbols visible to the whole process.
 * Kept apart from -classNamed:'s private load so that a later -load still
 * publishes them; the image stays open for the reason given there
 * (NSBundle+LC32Classes.m). */
static BOOL LC32LoadBundleGuestExecutable(NSBundle *bundle) {
    @synchronized(bundle) {
        if(objc_getAssociatedObject(bundle,
                &LC32BundleGuestExecutableLoadedGlobally)) return YES;
        const char *path = bundle.executablePath.fileSystemRepresentation;
        if(!path || !dlopen(path, RTLD_LAZY | RTLD_GLOBAL)) return NO;
        objc_setAssociatedObject(bundle,
            &LC32BundleGuestExecutableLoadedGlobally, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
}

@implementation NSBundle (LC32GuestLoading)
/* The native -load only loads the ARM64 framework. Guest code looks for the
 * framework's symbols and classes in guest dyld: Unity 5 loads Metal.framework
 * this way, then calls dlsym's MTLCreateSystemDefaultDevice unchecked. */
- (BOOL)load {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(load), NO);
    const BOOL hostLoaded = (char)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0) != 0;
    return LC32LoadBundleGuestExecutable(self) || hostLoaded;
}

- (BOOL)loadAndReturnError:(NSError **)error {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(loadAndReturnError:), NO);
    uint64_t hostError = 0;
    const BOOL hostLoaded = (char)LC32InvokeHostSelector(
        self.host_self, selector,
        LC32HostIndirectArgument(error ? &hostError : NULL),
        (uint64_t)0) != 0;
    if(LC32LoadBundleGuestExecutable(self) || hostLoaded) return YES;
    if(error && hostError) *error = LC32HostToGuestObject(hostError);
    return NO;
}
@end
