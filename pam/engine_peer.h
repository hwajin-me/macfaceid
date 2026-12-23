/*
 * Shared by pam_faceid.so and MugshotAuth.bundle: decide whether the process at the
 * other end of the engine socket is the real Mugshot engine.
 *
 * The engine must run as the expected user and be signed with identifier "faceid" and
 * the same leaf certificate as the calling module (taken from the module's own code
 * signature at runtime, so no identity is hard-coded), and it must be the installed copy: an
 * engine of an older release carries the same signature and ignores newer sealed limits.
 * A process running as the user,
 * which can bind a socket in the user's home, therefore cannot answer "OK" itself.
 */
#ifndef MUGSHOT_ENGINE_PEER_H
#define MUGSHOT_ENGINE_PEER_H

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>

#define MUGSHOT_ENGINE_IDENTIFIER "faceid"

typedef enum {
    MugshotPeerTrusted,
    MugshotPeerRejected,
    /* The calling module has no certificate (ad hoc development build). */
    MugshotPeerUnsignedCaller,
} MugshotPeerResult;

/* Requirement built from the leaf certificate of the image containing `anchor`.
 * `*unsigned_module` is set only when the image was read and carries no certificate
 * (a local ad hoc build); every other failure returns NULL with it left at 0, so
 * callers fail closed on transient Security errors. */
static SecRequirementRef mugshot_engine_requirement(const void *anchor, int *unsigned_module) {
    if (unsigned_module) *unsigned_module = 0;
    Dl_info info;
    if (!dladdr(anchor, &info) || !info.dli_fname) return NULL;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        NULL, (const UInt8 *)info.dli_fname, (CFIndex)strlen(info.dli_fname), false);
    if (!url) return NULL;
    SecStaticCodeRef code = NULL;
    OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code);
    CFRelease(url);
    if (status != errSecSuccess || !code) return NULL;
    /* The module's own signature must be intact before its leaf is trusted. */
    if (SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, NULL) != errSecSuccess) {
        CFRelease(code);
        return NULL;
    }

    CFDictionaryRef signing = NULL;
    status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &signing);
    CFRelease(code);
    if (status != errSecSuccess || !signing) return NULL;

    SecRequirementRef requirement = NULL;
    CFArrayRef certificates = (CFArrayRef)CFDictionaryGetValue(signing, kSecCodeInfoCertificates);
    if (certificates && CFGetTypeID(certificates) == CFArrayGetTypeID() && CFArrayGetCount(certificates) > 0) {
        CFDataRef der = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(certificates, 0));
        if (der) {
            unsigned char digest[CC_SHA1_DIGEST_LENGTH];
            /* SHA-1 is what code-signing requirements use for `certificate leaf = H"…"`. */
            CC_SHA1(CFDataGetBytePtr(der), (CC_LONG)CFDataGetLength(der), digest);
            CFRelease(der);
            char hex[2 * CC_SHA1_DIGEST_LENGTH + 1];
            for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) snprintf(hex + i * 2, 3, "%02X", digest[i]);
            CFStringRef text = CFStringCreateWithFormat(
                NULL, NULL, CFSTR("identifier \"%s\" and certificate leaf = H\"%s\""),
                MUGSHOT_ENGINE_IDENTIFIER, hex);
            if (text) {
                SecRequirementCreateWithString(text, kSecCSDefaultFlags, &requirement);
                CFRelease(text);
            }
        }
    }
    else if (unsigned_module) {
        *unsigned_module = 1;
    }
    CFRelease(signing);
    return requirement;
}

#define MUGSHOT_ENGINE_APP "/Applications/Mugshot.app"

/* Exactly the installed engine; every step owned by root, writable by nobody else, and on the
 * volume of /Applications (an image mounted there could claim any owner). */
static bool mugshot_engine_installed(SecCodeRef code) {
    static const char *const steps[] = { MUGSHOT_ENGINE_APP, MUGSHOT_ENGINE_APP "/Contents",
        MUGSHOT_ENGINE_APP "/Contents/Resources", MUGSHOT_ENGINE_APP "/Contents/Resources/faceid",
        MUGSHOT_ENGINE_APP "/Contents/Resources/faceid/faceid" };
    const size_t count = sizeof(steps) / sizeof(steps[0]);
    SecStaticCodeRef image = NULL;
    CFURLRef url = NULL;
    char path[1024] = "";
    if (SecCodeCopyStaticCode(code, kSecCSDefaultFlags, &image) == errSecSuccess && image
            && SecCodeCopyPath(image, kSecCSDefaultFlags, &url) == errSecSuccess && url)
        CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path));
    if (url) CFRelease(url);
    if (image) CFRelease(image);
    if (strcmp(path, steps[count - 1]) != 0) return false;
    struct stat parent, st;
    if (lstat("/Applications", &parent) != 0) return false;
    for (size_t i = 0; i < count; i++) {
        if (lstat(steps[i], &st) != 0 || st.st_uid != 0 || (st.st_mode & 022) != 0
                || S_ISLNK(st.st_mode) || st.st_dev != parent.st_dev) return false;
    }
    return true;
}

static MugshotPeerResult mugshot_check_engine_peer(int fd, uid_t user, const void *anchor) {
    audit_token_t token;
    socklen_t length = sizeof(token);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) != 0 || length != sizeof(token))
        return MugshotPeerRejected;
    if (audit_token_to_euid(token) != user) return MugshotPeerRejected;

    int unsigned_module = 0;
    SecRequirementRef requirement = mugshot_engine_requirement(anchor, &unsigned_module);
    if (!requirement) return unsigned_module ? MugshotPeerUnsignedCaller : MugshotPeerRejected;

    CFDataRef tokenData = CFDataCreate(NULL, (const UInt8 *)&token, sizeof(token));
    const void *keys[] = { kSecGuestAttributeAudit };
    const void *values[] = { tokenData };
    CFDictionaryRef attributes = tokenData ? CFDictionaryCreate(NULL, keys, values, 1,
                                                                &kCFTypeDictionaryKeyCallBacks,
                                                                &kCFTypeDictionaryValueCallBacks) : NULL;
    SecCodeRef code = NULL;
    OSStatus status = attributes ? SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code)
                                 : errSecAllocate;
    if (status == errSecSuccess && code) status = SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement);
    if (status == errSecSuccess && !mugshot_engine_installed(code)) status = errSecCSReqFailed;
    if (code) CFRelease(code);
    if (attributes) CFRelease(attributes);
    if (tokenData) CFRelease(tokenData);
    CFRelease(requirement);
    return status == errSecSuccess ? MugshotPeerTrusted : MugshotPeerRejected;
}

/* Exactly "OK" or "OK\n": a prefix match would accept "OKAY". */
static bool mugshot_reply_is_ok(const char *reply, ssize_t count) {
    return (count == 2 || (count == 3 && reply[2] == '\n')) && reply[0] == 'O' && reply[1] == 'K';
}

/* True when the root-owned enrollment seal requires approval from a paired Mac for this uid.
 * Only lengthens the wait; the engine still enforces the seal itself. */
static int mugshot_seal_requires_peer(uid_t uid) {
    int fd = open("/Library/Application Support/Mugshot/enrollment-seal.plist", O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return 0;
    struct stat st;
    int result = 0;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 && (st.st_mode & 022) == 0
            && st.st_size > 0 && st.st_size <= 1024 * 1024) {
        size_t expected = (size_t)st.st_size, got = 0;
        UInt8 *bytes = malloc(expected);
        if (bytes) {
            while (got < expected) {
                ssize_t n = read(fd, bytes + got, expected - got);
                if (n < 0) { if (errno == EINTR) continue; break; }
                if (n == 0) break;
                got += (size_t)n;
            }
        }
        if (bytes && got == expected) {
            CFDataRef data = CFDataCreate(NULL, bytes, (CFIndex)st.st_size);
            CFPropertyListRef plist = data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
            if (plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
                char key[16];
                snprintf(key, sizeof(key), "%u", (unsigned)uid);
                CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
                CFTypeRef entry = k ? CFDictionaryGetValue((CFDictionaryRef)plist, k) : NULL;
                if (entry && CFGetTypeID(entry) == CFDictionaryGetTypeID()) {
                    CFTypeRef peer = CFDictionaryGetValue((CFDictionaryRef)entry, CFSTR("peerRequired"));
                    result = peer == kCFBooleanTrue;
                }
                if (k) CFRelease(k);
            }
            if (plist) CFRelease(plist);
            if (data) CFRelease(data);
        }
        free(bytes);
    }
    close(fd);
    return result;
}

#endif
