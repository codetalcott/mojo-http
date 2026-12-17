/* Two libraries in one file, for test_zstd.mojo's capture test.
 *
 * Built plain, a libzstd in name only: every entry point the binding
 * resolves, where ZSTD_getErrorName calls the exported ZSTD_versionNumber and
 * says whose answer came back. Built with -DCAPTOR, the one function that
 * would answer in its place. -O0 and no -Bsymbolic, so the call goes through
 * the loader as the real library's do. */
#include <stddef.h>

#ifdef CAPTOR
unsigned ZSTD_versionNumber(void) { return 10507; }
#else
unsigned ZSTD_versionNumber(void) { return 19999; }
unsigned ZSTD_isError(size_t code) { return code != 0; }
const char *ZSTD_getErrorName(size_t code) {
    if (code == 7) return NULL;
    return ZSTD_versionNumber() == 19999 ? "its own" : "captured";
}
void *ZSTD_createCCtx(void) { return NULL; }
size_t ZSTD_freeCCtx(void *c) { (void)c; return 0; }
size_t ZSTD_CCtx_setParameter(void *c, int p, int v) { (void)c; (void)p; (void)v; return 0; }
size_t ZSTD_compressStream2(void *c, void *o, void *i, int e) { (void)c; (void)o; (void)i; (void)e; return 0; }
size_t ZSTD_sizeof_CCtx(const void *c) { (void)c; return 0; }
void *ZSTD_createDCtx(void) { return NULL; }
size_t ZSTD_freeDCtx(void *d) { (void)d; return 0; }
size_t ZSTD_DCtx_setParameter(void *d, int p, int v) { (void)d; (void)p; (void)v; return 0; }
size_t ZSTD_decompressStream(void *d, void *o, void *i) { (void)d; (void)o; (void)i; return 0; }
#endif
