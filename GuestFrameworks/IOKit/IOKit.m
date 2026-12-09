/*
 * IOKit was a private framework on 32-bit iOS, so the SDK-driven shim
 * generator never produced it. Some games still list it as a required library
 * without importing a single symbol (WWE Rumblers), and dyld refuses to start
 * them when the image is missing. Provide the image and nothing else: there is
 * no I/O registry behind it, so dlsym() must keep failing for callers that
 * probe for one.
 */
__attribute__((used)) static const char LC32IOKitPlaceholder[] =
    "LiveExec32 IOKit placeholder";
