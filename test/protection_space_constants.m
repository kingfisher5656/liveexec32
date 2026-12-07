#import <Foundation/Foundation.h>
#include <stdio.h>

// Unity 5 compares authenticationMethod with the constant by address.
int main(void) {
    @autoreleasepool {
        NSString *methods[] = {
            NSURLAuthenticationMethodServerTrust,
            NSURLAuthenticationMethodHTTPBasic,
            NSURLAuthenticationMethodClientCertificate,
        };
        BOOL valid = YES;
        for(int i = 0; i < 3; i++) {
            NSURLProtectionSpace *space = [[[NSURLProtectionSpace alloc]
                initWithHost:@"example.com" port:443
                    protocol:NSURLProtectionSpaceHTTPS realm:nil
                    authenticationMethod:
                        [NSMutableString stringWithString:methods[i]]]
                autorelease];
            BOOL same = space.authenticationMethod == methods[i] &&
                space.protocol == NSURLProtectionSpaceHTTPS;
            if(!same) printf("%s: method %p != %p\n", methods[i].UTF8String,
                space.authenticationMethod, methods[i]);
            valid = valid && same;
        }
        puts(valid ? "protection space constants: PASS"
            : "protection space constants: FAIL");
        return !valid;
    }
}
