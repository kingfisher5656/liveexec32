#import <Foundation/Foundation.h>
#import <LC32/LC32.h>

/* iOS returns its own constants from these getters, so apps compare them by
 * address: Unity 5 does that with NSURLAuthenticationMethodServerTrust and
 * otherwise cancels the challenge, which fails every HTTPS request with
 * NSURLErrorUserCancelledAuthentication. A bridged string is only equal in
 * value; return the guest's constant for it. */
static NSString *LC32CanonicalConstant(
        NSString *value, NSString *const *constants, unsigned count) {
    for(unsigned i = 0; value && i < count; i++) {
        if(value == constants[i] || [value isEqualToString:constants[i]])
            return constants[i];
    }
    return value;
}
#define LC32_CANONICAL(value, ...) ({ \
    NSString *const constants[] = {__VA_ARGS__}; \
    LC32CanonicalConstant((value), constants, \
        sizeof(constants) / sizeof(constants[0])); \
})

static NSString *LC32ProtectionSpaceString(
        NSURLProtectionSpace *space, uint64_t *cache, SEL command) {
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        space.host_self, LC32CachedHostSelector(cache, command, NO),
        (uint64_t)0));
}

@implementation NSURLProtectionSpace (LC32Constants)
- (NSString *)authenticationMethod {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32_CANONICAL(
        LC32ProtectionSpaceString(self, &hostSelector, _cmd),
        NSURLAuthenticationMethodServerTrust,
        NSURLAuthenticationMethodDefault,
        NSURLAuthenticationMethodHTTPBasic,
        NSURLAuthenticationMethodHTTPDigest,
        NSURLAuthenticationMethodHTMLForm,
        NSURLAuthenticationMethodNTLM,
        NSURLAuthenticationMethodNegotiate,
        NSURLAuthenticationMethodClientCertificate);
}

- (NSString *)protocol {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32_CANONICAL(
        LC32ProtectionSpaceString(self, &hostSelector, _cmd),
        NSURLProtectionSpaceHTTP, NSURLProtectionSpaceHTTPS,
        NSURLProtectionSpaceFTP);
}

- (NSString *)proxyType {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32_CANONICAL(
        LC32ProtectionSpaceString(self, &hostSelector, _cmd),
        NSURLProtectionSpaceHTTPProxy, NSURLProtectionSpaceHTTPSProxy,
        NSURLProtectionSpaceFTPProxy, NSURLProtectionSpaceSOCKSProxy);
}
@end
