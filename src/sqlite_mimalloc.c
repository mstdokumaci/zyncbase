#include <limits.h>
#include <stddef.h>
#include <mimalloc.h>
#include "sqlite3.h"

/*
 * Registers mimalloc as SQLite's allocator on musl targets via SQLITE_CONFIG_MALLOC.
 * SQLite's ephemeral RETURNING B-trees allocate/free ~131 KB chunks per batch,
 * which cross musl mallocng's mmap threshold and trigger mmap/munmap syscalls on
 * every batch. mimalloc caches those medium blocks in user-space segments while
 * leaving MI_OVERRIDE=0 so musl's libc allocator remains untouched elsewhere.
 */

static void *zb_mi_malloc(int n) {
    if (n <= 0) return NULL;
    return mi_malloc((size_t)n);
}

static void zb_mi_free(void *p) {
    mi_free(p);
}

static void *zb_mi_realloc(void *p, int n) {
    if (n <= 0) {
        mi_free(p);
        return NULL;
    }
    return mi_realloc(p, (size_t)n);
}

static int zb_mi_size(void *p) {
    if (!p) return 0;
    size_t sz = mi_usable_size(p);
    return sz > (size_t)INT_MAX ? INT_MAX : (int)sz;
}

static int zb_mi_roundup(int n) {
    if (n <= 0) return 0;
    size_t aligned = ((size_t)n + 7u) & ~(size_t)7u;
    size_t r = mi_good_size(aligned);
    if (r < aligned) r = aligned;
    return r > (size_t)INT_MAX ? INT_MAX : (int)r;
}

static int zb_mi_init(void *app) {
    (void)app;
    return SQLITE_OK;
}

static void zb_mi_shutdown(void *app) {
    (void)app;
}

static sqlite3_mem_methods zb_mi_methods = {
    zb_mi_malloc,
    zb_mi_free,
    zb_mi_realloc,
    zb_mi_size,
    zb_mi_roundup,
    zb_mi_init,
    zb_mi_shutdown,
    NULL,
};

__attribute__((constructor))
static void zb_register_sqlite_mimalloc(void) {
    (void)sqlite3_config(SQLITE_CONFIG_MALLOC, &zb_mi_methods);
}
