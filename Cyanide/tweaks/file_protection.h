//
//  file_protection.h
//  Cyanide
//
//  Keeps a system file's data-protection class when it is replaced by a temp
//  file plus rename. A temp file this app creates gets the app's default class
//  (C: unreadable until first unlock). Files that daemons read at boot, such
//  as the MobileGestalt cache, are class D, so swapping in a class C copy makes
//  them unreadable before first unlock: MobileGestaltHelper then logged
//  "Operation not permitted", threw the cache away and rebuilt it (issue #28).
//

#pragma once

#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/attr.h>

// The data-protection class of `path`, or of its folder when the file doesn't
// exist (a new file would take the folder's class), or -1 if unknown.
static inline int cy_protection_class_of(const char *path)
{
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_DATA_PROTECT_FLAGS;
    struct { u_int32_t length; u_int32_t flags; } __attribute__((aligned(4), packed)) buf = {0};

    if (getattrlist(path, &attrs, &buf, sizeof(buf), FSOPT_NOFOLLOW) == 0)
        return (int)buf.flags;
    if (errno != ENOENT)
        return -1;

    char dir[PATH_MAX];
    strlcpy(dir, path, sizeof(dir));
    char *slash = strrchr(dir, '/');
    if (!slash || slash == dir)
        return -1;
    *slash = '\0';
    if (getattrlist(dir, &attrs, &buf, sizeof(buf), 0) == 0 && buf.flags != 0)
        return (int)buf.flags;
    return -1;
}

// Gives the freshly created (still empty) temp file `fd` the class `cls`.
// Call it right after open, before writing. Returns false only if the class
// is known, differs and couldn't be set: the caller should then not install
// the file, since daemons might fail to read it before first unlock.
static inline bool cy_match_protection_class(int fd, int cls, const char *tag)
{
    if (cls <= 0)
        return true;
    int now = fcntl(fd, F_GETPROTECTIONCLASS);
    if (now == cls)
        return true;
    if (fcntl(fd, F_SETPROTECTIONCLASS, cls) != 0 || fcntl(fd, F_GETPROTECTIONCLASS) != cls) {
        printf("[%s] setting protection class %d (temp has %d) failed errno=%d\n", tag, cls, now, errno);
        return false;
    }
    printf("[%s] temp protection class %d -> %d (matches the original)\n", tag, now, cls);
    return true;
}
