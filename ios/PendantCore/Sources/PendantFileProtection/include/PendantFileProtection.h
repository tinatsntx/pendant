#ifndef PENDANT_FILE_PROTECTION_H
#define PENDANT_FILE_PROTECTION_H

#include <stddef.h>

int pendant_open_protected_file(const char *path, int unless_open);
void pendant_sha256(const void *data, size_t len, unsigned char out[32]);

#endif
