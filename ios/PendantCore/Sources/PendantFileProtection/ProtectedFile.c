#include "PendantFileProtection.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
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
