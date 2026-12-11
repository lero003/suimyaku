// Xcode 16's Darwin module omits this public macOS header.
#include <stddef.h>
#include <removefile.h>

static inline int SuimyakuRemoveTreeAt(int directory, const char *name) {
    return removefileat(directory, name, NULL, REMOVEFILE_RECURSIVE);
}
