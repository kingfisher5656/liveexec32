/*
 * MediaToolbox has no Objective-C classes, so the ObjC shim generator never
 * produced a guest framework for it. Some games still link it as a required
 * library without importing any symbol (e.g., Sky Gamblers: Storm Raiders),
 * causing dyld to abort before main() when the image is missing. Provide the
 * image with no public exports so dyld can load it while dlsym() probes keep
 * their fallback behavior.
 */
__attribute__((used)) static const char LC32MediaToolboxPlaceholder[] =
    "LiveExec32 MediaToolbox placeholder";
