#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <stdio.h>
#include <unistd.h>

enum { LC32ErrSecMissingEntitlement = -34018 };

typedef enum {
    kSecECCurveNone = -1,
    kSecECCurveSecp256r1 = 23,
    kSecECCurveSecp384r1 = 24,
    kSecECCurveSecp521r1 = 25,
} SecECNamedCurve;

extern SecCertificateRef SecCertificateCreateWithBytes(
    CFAllocatorRef allocator, const UInt8 *bytes, CFIndex length);
extern const UInt8 *SecCertificateGetBytePtr(
    SecCertificateRef certificate);
extern CFIndex SecCertificateGetLength(SecCertificateRef certificate);
extern CFDataRef SecECKeyCopyPublicBits(SecKeyRef key);
extern SecECNamedCurve SecECKeyGetNamedCurve(SecKeyRef key);
extern CFDataRef SecKeyCopyExponent(SecKeyRef key);
extern CFDataRef SecKeyCopyModulus(SecKeyRef key);
extern CFIndex SecKeyGetAlgorithmId(SecKeyRef key);
extern OSStatus SecTrustSetSignedCertificateTimestamps(
    SecTrustRef trust, CFArrayRef sctArray);
extern CFDictionaryRef SecTrustCopyInfo(SecTrustRef trust);
extern const CFStringRef kSecTrustInfoExtendedValidationKey;

static int report(const char *name, BOOL passed, OSStatus status) {
    printf("%s: %s (%d)\n", name, passed ? "PASS" : "FAIL",
        (int)status);
    return passed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    @autoreleasepool {
        const BOOL constantsValid =
            CFEqual(kSecAttrAccessibleAfterFirstUnlock, CFSTR("ck")) &&
            CFEqual(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                    CFSTR("cku")) &&
            CFEqual(kSecAttrAccessibleAlways, CFSTR("dk")) &&
            CFEqual(kSecAttrAccessibleAlwaysThisDeviceOnly,
                    CFSTR("dku")) &&
            CFEqual(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                    CFSTR("akpu")) &&
            CFEqual(kSecAttrAccessGroup, CFSTR("agrp")) &&
            CFEqual(kSecAttrAccessibleWhenUnlocked, CFSTR("ak")) &&
            CFEqual(kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                    CFSTR("aku")) &&
            CFEqual(kSecAttrApplicationLabel, CFSTR("klbl")) &&
            CFEqual(kSecAttrCanDecrypt, CFSTR("decr")) &&
            CFEqual(kSecAttrCanDerive, CFSTR("drve")) &&
            CFEqual(kSecAttrCanEncrypt, CFSTR("encr")) &&
            CFEqual(kSecAttrCanSign, CFSTR("sign")) &&
            CFEqual(kSecAttrCanUnwrap, CFSTR("unwp")) &&
            CFEqual(kSecAttrCanVerify, CFSTR("vrfy")) &&
            CFEqual(kSecAttrCanWrap, CFSTR("wrap")) &&
            CFEqual(kSecAttrComment, CFSTR("icmt")) &&
            CFEqual(kSecAttrCreationDate, CFSTR("cdat")) &&
            CFEqual(kSecAttrDescription, CFSTR("desc")) &&
            CFEqual(kSecAttrEffectiveKeySize, CFSTR("esiz")) &&
            CFEqual(kSecAttrIsPermanent, CFSTR("perm")) &&
            CFEqual(kSecAttrKeyClassPrivate, CFSTR("1")) &&
            CFEqual(kSecAttrKeyClassSymmetric, CFSTR("2")) &&
            CFEqual(kSecAttrKeySizeInBits, CFSTR("bsiz")) &&
            CFEqual(kSecAttrLabel, CFSTR("labl")) &&
            CFEqual(kSecAttrModificationDate, CFSTR("mdat")) &&
            CFEqual(kSecAttrSynchronizable, CFSTR("sync")) &&
            CFEqual(kSecAttrSynchronizableAny, CFSTR("syna")) &&
            CFEqual(kSecClassCertificate, CFSTR("cert")) &&
            CFEqual(kSecClassIdentity, CFSTR("idnt")) &&
            CFEqual(kSecClassInternetPassword, CFSTR("inet")) &&
            CFEqual(kSecMatchLimitAll, CFSTR("m_LimitAll")) &&
            CFEqual(kSecValuePersistentRef,
                    CFSTR("v_PersistentRef")) &&
            CFEqual(kSecValueRef, CFSTR("v_Ref")) &&
            CFEqual(kSecReturnAttributes, CFSTR("r_Attributes")) &&
            CFEqual(kSecUseNoAuthenticationUI, CFSTR("u_NoAuthUI")) &&
            CFEqual(kSecUseOperationPrompt, CFSTR("u_OpPrompt")) &&
            CFEqual(kSecAttrAccessControl, CFSTR("accc")) &&
            CFEqual(kSecAttrAuthenticationTypeHTTPBasic,
                    CFSTR("http")) &&
            CFEqual(kSecAttrCertificateEncoding, CFSTR("cenc")) &&
            CFEqual(kSecAttrKeyTypeEC, CFSTR("73")) &&
            CFEqual(kSecAttrProtocolFTP, CFSTR("ftp ")) &&
            CFEqual(kSecAttrProtocolHTTP, CFSTR("http")) &&
            CFEqual(kSecAttrProtocolHTTPS, CFSTR("htps")) &&
            CFEqual(kSecAttrTokenIDSecureEnclave,
                    CFSTR("com.apple.setoken")) &&
            CFEqual(kSecMatchPolicy, CFSTR("m_Policy")) &&
            CFEqual(kSecUseAuthenticationUIFail,
                    CFSTR("u_AuthUIF")) &&
            CFEqual(kSecPolicyAppleSSL,
                    CFSTR("1.2.840.113635.100.1.3")) &&
            CFEqual(kSecTrustEvaluationDate,
                    CFSTR("TrustEvaluationDate")) &&
            CFEqual(kSecTrustInfoExtendedValidationKey,
                    CFSTR("ExtendedValidation")) &&
            CFEqual(kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1,
                    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA1")) &&
            CFEqual(kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256,
                    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA256")) &&
            CFEqual(kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA384,
                    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA384")) &&
            CFEqual(kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA512,
                    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA512")) &&
            CFEqual(kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                    CFSTR("algid:sign:ECDSA:digest-X962:SHA256")) &&
            CFEqual(kSecKeyAlgorithmRSAEncryptionOAEPSHA256,
                    CFSTR("algid:encrypt:RSA:OAEP:SHA256")) &&
            CFEqual(kSecKeyKeyExchangeParameterSharedInfo,
                    CFSTR("sharedInfo"));
        passed &= report("security-constants", constantsValid, noErr);

        SecCertificateRef copiedCertificate =
            (SecCertificateRef)(uintptr_t)1;
        SecKeyRef copiedPrivateKey = (SecKeyRef)(uintptr_t)1;
        CFErrorRef signatureError = (CFErrorRef)(uintptr_t)1;
        size_t plainTextLength = 1;
        size_t signatureLength = 1;

        const SecCertificateRef createdCertificate =
            SecCertificateCreateWithBytes(NULL, NULL, 0);
        const UInt8 *certificateBytes = SecCertificateGetBytePtr(NULL);
        const CFIndex certificateLength = SecCertificateGetLength(NULL);
        const CFTypeID certificateType = SecCertificateGetTypeID();
        const CFDataRef publicBits = SecECKeyCopyPublicBits(NULL);
        const SecECNamedCurve namedCurve = SecECKeyGetNamedCurve(NULL);
        const OSStatus copyCertificateStatus =
            SecIdentityCopyCertificate(NULL, &copiedCertificate);
        const OSStatus copyPrivateKeyStatus =
            SecIdentityCopyPrivateKey(NULL, &copiedPrivateKey);
        const CFTypeID identityType = SecIdentityGetTypeID();
        const CFDataRef exponent = SecKeyCopyExponent(NULL);
        const CFDataRef modulus = SecKeyCopyModulus(NULL);
        const CFDataRef signature = SecKeyCreateSignature(
            NULL, kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256,
            NULL, &signatureError);
        const OSStatus decryptStatus = SecKeyDecrypt(
            NULL, kSecPaddingNone, NULL, 0, NULL, &plainTextLength);
        const CFIndex algorithmID = SecKeyGetAlgorithmId(NULL);
        const OSStatus signStatus = SecKeyRawSign(
            NULL, kSecPaddingNone, NULL, 0, NULL, &signatureLength);
        const CFTypeID policyType = SecPolicyGetTypeID();
        const OSStatus evaluateAsyncStatus = SecTrustEvaluateAsync(
            NULL, NULL, (SecTrustCallback)NULL);
        const CFTypeID trustType = SecTrustGetTypeID();
        const OSStatus ocspStatus = SecTrustSetOCSPResponse(NULL, NULL);
        const OSStatus sctStatus =
            SecTrustSetSignedCertificateTimestamps(NULL, NULL);
        const CFDictionaryRef trustInfo = SecTrustCopyInfo(NULL);

        const BOOL failureStubsValid =
            createdCertificate == NULL &&
            certificateBytes == NULL && certificateLength == 0 &&
            certificateType == 0 && publicBits == NULL &&
            namedCurve == kSecECCurveNone &&
            copyCertificateStatus == errSecUnimplemented &&
            copiedCertificate == NULL &&
            copyPrivateKeyStatus == errSecUnimplemented &&
            copiedPrivateKey == NULL && identityType == 0 &&
            exponent == NULL && modulus == NULL && signature == NULL &&
            signatureError == NULL &&
            decryptStatus == errSecUnimplemented &&
            plainTextLength == 0 && algorithmID == 0 &&
            signStatus == errSecUnimplemented && signatureLength == 0 &&
            policyType == 0 &&
            evaluateAsyncStatus == errSecUnimplemented &&
            trustType == 0 && ocspStatus == errSecUnimplemented &&
            sctStatus == errSecUnimplemented && trustInfo == NULL;
        passed &= report("security-failure-stubs", failureStubsValid,
            noErr);

        /* Exercise the AFNetworking AFSecurityPolicy trust-evaluation path
         * (SecPolicyCreateSSL/BasicX509 -> NSMutableArray -> SecTrust*). */
        static const uint8_t testCertDER[] = {
            0x30, 0x82, 0x01, 0x79, 0x30, 0x82, 0x01, 0x1e, 0xa0, 0x03, 0x02, 0x01,
            0x02, 0x02, 0x14, 0x3d, 0xb8, 0x6e, 0x50, 0xf4, 0x5c, 0x86, 0x9f, 0xed,
            0x00, 0xe3, 0x22, 0x05, 0x36, 0x5c, 0x34, 0x26, 0x3f, 0xe8, 0x05, 0x30,
            0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02, 0x30,
            0x16, 0x31, 0x14, 0x30, 0x12, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x0b,
            0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x2e, 0x63, 0x6f, 0x6d, 0x30,
            0x1e, 0x17, 0x0d, 0x32, 0x36, 0x31, 0x32, 0x32, 0x31, 0x31, 0x30, 0x30,
            0x35, 0x32, 0x31, 0x5a, 0x17, 0x0d, 0x33, 0x36, 0x31, 0x32, 0x31, 0x38,
            0x31, 0x30, 0x30, 0x35, 0x32, 0x31, 0x5a, 0x30, 0x16, 0x31, 0x14, 0x30,
            0x12, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x0b, 0x65, 0x78, 0x61, 0x6d,
            0x70, 0x6c, 0x65, 0x2e, 0x63, 0x6f, 0x6d, 0x30, 0x59, 0x30, 0x13, 0x06,
            0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86,
            0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04, 0xfa, 0xfa,
            0x09, 0x81, 0x73, 0xdf, 0xe5, 0x25, 0x8a, 0xca, 0x3b, 0xb1, 0xcc, 0x32,
            0xd6, 0x52, 0x49, 0x92, 0x29, 0x06, 0x14, 0xf0, 0x65, 0x30, 0x66, 0x76,
            0x5d, 0x0c, 0x8b, 0xd8, 0x20, 0x42, 0xd6, 0x40, 0x57, 0x99, 0x2e, 0xb2,
            0x83, 0x71, 0xf5, 0xaf, 0x54, 0x8b, 0x11, 0x78, 0x8b, 0xb5, 0x58, 0x4a,
            0x50, 0x10, 0x1e, 0x53, 0xbe, 0x15, 0xf1, 0xfb, 0x1b, 0xdd, 0x0b, 0x6a,
            0xe6, 0x5c, 0xa3, 0x4a, 0x30, 0x48, 0x30, 0x1d, 0x06, 0x03, 0x55, 0x1d,
            0x0e, 0x04, 0x16, 0x04, 0x14, 0x6c, 0xf8, 0xec, 0xe8, 0x34, 0x80, 0x1f,
            0x86, 0xdb, 0xd5, 0x8f, 0xe4, 0x89, 0x53, 0x09, 0x96, 0x24, 0x9f, 0xe6,
            0x7a, 0x30, 0x0f, 0x06, 0x03, 0x55, 0x1d, 0x13, 0x01, 0x01, 0xff, 0x04,
            0x05, 0x30, 0x03, 0x01, 0x01, 0xff, 0x30, 0x16, 0x06, 0x03, 0x55, 0x1d,
            0x11, 0x04, 0x0f, 0x30, 0x0d, 0x82, 0x0b, 0x65, 0x78, 0x61, 0x6d, 0x70,
            0x6c, 0x65, 0x2e, 0x63, 0x6f, 0x6d, 0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86,
            0x48, 0xce, 0x3d, 0x04, 0x03, 0x02, 0x03, 0x49, 0x00, 0x30, 0x46, 0x02,
            0x21, 0x00, 0x95, 0xf6, 0x00, 0x14, 0x8e, 0xe5, 0x21, 0xc9, 0xe8, 0x1f,
            0x22, 0x0c, 0xa8, 0xd4, 0x4e, 0x8a, 0x3f, 0x3d, 0x6b, 0x97, 0x6f, 0x1d,
            0x84, 0xff, 0x0c, 0x4c, 0x29, 0xa4, 0x8e, 0x96, 0x88, 0x41, 0x02, 0x21,
            0x00, 0xd2, 0x4a, 0x20, 0x93, 0xa8, 0x4a, 0x28, 0x3e, 0x34, 0xe1, 0x93,
            0xf7, 0x97, 0x91, 0xd7, 0xc0, 0xab, 0xd7, 0x5f, 0x4b, 0x58, 0xd3, 0xd2,
            0x13, 0xb4, 0xb3, 0x07, 0x64, 0xcd, 0xbf, 0x7c, 0xb9,
        };
        CFDataRef certData = CFDataCreate(kCFAllocatorDefault,
            testCertDER, (CFIndex)sizeof(testCertDER));
        SecPolicyRef sslPolicy = SecPolicyCreateSSL(true, CFSTR("example.com"));
        SecPolicyRef x509Policy = SecPolicyCreateBasicX509();
        NSMutableArray *policies = [NSMutableArray array];
        if(sslPolicy) [policies addObject:(id)sslPolicy];
        if(x509Policy) [policies addObject:(id)x509Policy];

        SecTrustRef trust = NULL;
        OSStatus trustCreateStatus = errSecParam;
        OSStatus setAnchorsStatus = errSecParam;
        @autoreleasepool {
            SecCertificateRef cert = SecCertificateCreateWithData(
                kCFAllocatorDefault, certData);
            trustCreateStatus = SecTrustCreateWithCertificates(
                cert, x509Policy, &trust);
            setAnchorsStatus = cert
                ? SecTrustSetAnchorCertificates(trust, (CFArrayRef)@[ (id)cert ])
                : errSecParam;
            if(cert) CFRelease(cert);
        }
        const OSStatus setAnchorsOnlyStatus =
            SecTrustSetAnchorCertificatesOnly(trust, true);
        SecTrustResultType evalResult = kSecTrustResultInvalid;
        const OSStatus evalStatus = SecTrustEvaluate(trust, &evalResult);
        SecTrustResultType storedResult = kSecTrustResultInvalid;
        const OSStatus getResultStatus = SecTrustGetTrustResult(
            trust, &storedResult);
        const CFIndex certCount = SecTrustGetCertificateCount(trust);

        SecCertificateRef borrowedCert = NULL;
        NSAutoreleasePool *innerPool = [[NSAutoreleasePool alloc] init];
        borrowedCert = SecTrustGetCertificateAtIndex(trust, 0);
        [innerPool drain];
        CFDataRef borrowedData = borrowedCert
            ? SecCertificateCopyData(borrowedCert) : NULL;
        SecKeyRef publicKey = SecTrustCopyPublicKey(trust);

        const OSStatus setPoliciesStatus = SecTrustSetPolicies(
            trust, (CFArrayRef)policies);
        SecTrustResultType sslEvalResult = kSecTrustResultInvalid;
        const OSStatus sslEvalStatus = SecTrustEvaluate(trust, &sslEvalResult);
        SecTrustResultType sslStoredResult = kSecTrustResultInvalid;
        const OSStatus sslGetResultStatus = SecTrustGetTrustResult(
            trust, &sslStoredResult);

        const BOOL trustValid =
            sslPolicy != NULL && x509Policy != NULL &&
            policies.count == 2 &&
            trustCreateStatus == errSecSuccess && trust != NULL &&
            setAnchorsStatus == errSecSuccess &&
            setAnchorsOnlyStatus == errSecSuccess &&
            evalStatus == errSecSuccess &&
            (evalResult == kSecTrustResultProceed ||
             evalResult == kSecTrustResultUnspecified) &&
            getResultStatus == errSecSuccess &&
            storedResult == evalResult &&
            certCount >= 1 &&
            borrowedCert != NULL &&
            SecTrustGetCertificateAtIndex(trust, certCount) == NULL &&
            borrowedData != NULL &&
            CFEqual(borrowedData, certData) &&
            publicKey != NULL &&
            setPoliciesStatus == errSecSuccess &&
            sslEvalStatus == errSecSuccess &&
            sslEvalResult != kSecTrustResultInvalid &&
            sslGetResultStatus == errSecSuccess &&
            sslStoredResult == sslEvalResult;
        if(!trustValid) {
            printf("security-policy-and-trust debug: ssl=%p x509=%p "
                   "create=%d anch=%d anchOnly=%d eval=%d(%u) get=%d(%u) "
                   "cnt=%ld bCert=%p bData=%d key=%p setPol=%d sslEval=%d(%u)\n",
                   sslPolicy, x509Policy, (int)trustCreateStatus,
                   (int)setAnchorsStatus, (int)setAnchorsOnlyStatus,
                   (int)evalStatus, (unsigned)evalResult,
                   (int)getResultStatus, (unsigned)storedResult,
                   (long)certCount, borrowedCert,
                   borrowedData ? (int)CFEqual(borrowedData, certData) : -1,
                   publicKey, (int)setPoliciesStatus,
                   (int)sslEvalStatus, (unsigned)sslEvalResult);
        }
        passed &= report("security-policy-and-trust", trustValid, evalStatus);

        if(publicKey) CFRelease(publicKey);
        if(borrowedData) CFRelease(borrowedData);
        if(trust) CFRelease(trust);
        if(x509Policy) CFRelease(x509Policy);
        if(sslPolicy) CFRelease(sslPolicy);
        if(certData) CFRelease(certData);

        CFTypeRef invalidResult = (CFTypeRef)(uintptr_t)1;
        const OSStatus invalidStatus =
            SecItemCopyMatching(NULL, &invalidResult);
        passed &= report("security-native-invalid-query",
            invalidStatus == errSecParam && invalidResult == NULL,
            invalidStatus);

        NSString *service = [NSString stringWithFormat:
            @"org.liveexec32.security-test.%d", getpid()];
        NSString *account = @"guest-account";
        NSData *firstData = [@"guest-secret-one"
            dataUsingEncoding:NSUTF8StringEncoding];
        NSData *secondData = [@"guest-secret-two"
            dataUsingEncoding:NSUTF8StringEncoding];

        NSDictionary *identity = @{
            (id)kSecClass: (id)kSecClassGenericPassword,
            (id)kSecAttrService: service,
            (id)kSecAttrAccount: account,
        };
        const OSStatus predeleteStatus = SecItemDelete(
            (CFDictionaryRef)identity);
        if(predeleteStatus == errSecNotAvailable ||
           predeleteStatus == LC32ErrSecMissingEntitlement) {
            CFTypeRef unavailableResult = (CFTypeRef)(uintptr_t)1;
            NSMutableDictionary *unavailableAdd =
                [identity mutableCopy];
            unavailableAdd[(id)kSecValueData] = firstData;
            const OSStatus unavailableStatus = SecItemAdd(
                (CFDictionaryRef)unavailableAdd, &unavailableResult);
            passed &= report("security-host-keychain-unavailable",
                unavailableStatus == predeleteStatus &&
                    unavailableResult == NULL,
                unavailableStatus);
            printf("security-keychain-cycle: SKIP (host keychain unavailable)\n");
            [unavailableAdd release];
            return !passed;
        }
        passed &= report("security-predelete",
            predeleteStatus == errSecSuccess ||
                predeleteStatus == errSecItemNotFound,
            predeleteStatus);

        NSMutableDictionary *add = [identity mutableCopy];
        add[(id)kSecValueData] = firstData;
        add[(id)kSecReturnPersistentRef] = (id)kCFBooleanTrue;
        CFTypeRef persistentReference = NULL;
        const OSStatus addStatus = SecItemAdd(
            (CFDictionaryRef)add, &persistentReference);
        const BOOL addValid = addStatus == errSecSuccess &&
            persistentReference != NULL &&
            CFGetTypeID(persistentReference) == CFDataGetTypeID();
        passed &= report("security-add-persistent-ref", addValid,
            addStatus);

        CFTypeRef duplicateResult = (CFTypeRef)(uintptr_t)1;
        const OSStatus duplicateStatus = SecItemAdd(
            (CFDictionaryRef)add, &duplicateResult);
        passed &= report("security-duplicate-result-zeroed",
            duplicateStatus == errSecDuplicateItem &&
                duplicateResult == NULL,
            duplicateStatus);

        NSDictionary *updatedAttributes = @{
            (id)kSecValueData: secondData,
        };
        const OSStatus updateStatus = SecItemUpdate(
            (CFDictionaryRef)identity,
            (CFDictionaryRef)updatedAttributes);
        passed &= report("security-update", updateStatus == errSecSuccess,
            updateStatus);

        NSMutableDictionary *dataQuery = [identity mutableCopy];
        dataQuery[(id)kSecReturnData] = (id)kCFBooleanTrue;
        dataQuery[(id)kSecMatchLimit] = (id)kSecMatchLimitOne;
        CFTypeRef copiedData = NULL;
        const OSStatus copyStatus = SecItemCopyMatching(
            (CFDictionaryRef)dataQuery, &copiedData);
        const BOOL copyValid = copyStatus == errSecSuccess &&
            copiedData && CFEqual(copiedData, (CFDataRef)secondData);
        passed &= report("security-copy-updated-data", copyValid,
            copyStatus);
        if(copiedData) CFRelease(copiedData);

        if(persistentReference) {
            NSDictionary *persistentQuery = @{
                (id)kSecValuePersistentRef: (id)persistentReference,
                (id)kSecReturnData: (id)kCFBooleanTrue,
            };
            CFTypeRef persistentData = NULL;
            const OSStatus persistentStatus = SecItemCopyMatching(
                (CFDictionaryRef)persistentQuery, &persistentData);
            const BOOL persistentValid =
                persistentStatus == errSecSuccess && persistentData &&
                CFEqual(persistentData, (CFDataRef)secondData);
            passed &= report("security-persistent-ref-roundtrip",
                persistentValid, persistentStatus);
            if(persistentData) CFRelease(persistentData);
            CFRelease(persistentReference);
        }

        const OSStatus deleteStatus = SecItemDelete(
            (CFDictionaryRef)identity);
        passed &= report("security-delete", deleteStatus == errSecSuccess,
            deleteStatus);

        CFTypeRef missingResult = (CFTypeRef)(uintptr_t)1;
        const OSStatus missingStatus = SecItemCopyMatching(
            (CFDictionaryRef)dataQuery, &missingResult);
        passed &= report("security-missing-result-zeroed",
            missingStatus == errSecItemNotFound && missingResult == NULL,
            missingStatus);

        [add release];
        [dataQuery release];
    }

    return !passed;
}
