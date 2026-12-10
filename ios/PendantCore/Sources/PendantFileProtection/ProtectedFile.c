#include "PendantFileProtection.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#include <CommonCrypto/CommonDigest.h>

// Hardware-accelerated SHA-256 via libSystem CommonCrypto on iOS.
void pendant_sha256(const void *data, size_t len, unsigned char out[32]) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    if (data != NULL && len > 0) {
        const unsigned char *ptr = (const unsigned char *)data;
        while (len > 0) {
            CC_LONG chunk = len > 0x40000000U ? 0x40000000U : (CC_LONG)len;
            CC_SHA256_Update(&ctx, ptr, chunk);
            ptr += chunk;
            len -= chunk;
        }
    }
    CC_SHA256_Final(out, &ctx);
}

#if !TARGET_OS_SIMULATOR
#include <fcntl.h>
#include <sys/stat.h>

// The Darwin API is variadic, so Swift needs a fixed-arity wrapper.
// The classes are Class B (unless open) and Class C (after first unlock)
// in Apple Platform Security and Darwin's sys/content_protection.h.
int pendant_open_protected_file(const char *path, int unless_open) {
    const int protection_class = unless_open ? 2 : 3;
    return open_dprotected_np(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
                              protection_class, 0, S_IRUSR | S_IWUSR);
}
#endif
#endif
#endif
