/* What a library built by MSVC expects of vcruntime and mingw-w64 doesn't define. The published static
   libraries are MSVC builds, and everything else they need, panics included, ucrtbase exports. arm64 and x64. */
#include <stdlib.h>
#include <windows.h>

int _fltused = 0x9875;
void __report_rangecheckfailure(void) { abort(); }

/* Rust's panic type descriptors point at this. Matching a catch compares their names, not the table. */
const void *koh_type_info_vftable[2] __asm__("??_7type_info@@6B@") = { 0, 0 };

/* /GS stack cookies, unchecked here: the C code in such a library runs without that hardening. The unwind
   data of the callers counts a 16 byte slot, so the stack has to move as it does with the real ones. */
EXCEPTION_DISPOSITION __GSHandlerCheck(void *rec, void *frame, void *ctx, void *dc) {
  (void)rec; (void)frame; (void)ctx; (void)dc;
  return ExceptionContinueSearch;
}
#if defined(__aarch64__)
__asm__(".globl __security_push_cookie\n__security_push_cookie:\n  sub sp, sp, #16\n  ret\n"
        ".globl __security_pop_cookie\n__security_pop_cookie:\n  add sp, sp, #16\n  ret\n"
        ".globl _setjmpex\n_setjmpex:\n  b __intrinsic_setjmpex\n");
#elif defined(__x86_64__)
/* x64 keeps the cookie in a frame slot the caller allocates itself, so only the check is needed. MSVC's
   __chkstk probes without moving rsp, which is what compiler-rt's ___chkstk_ms does. */
/* MSVC code imports ldexp from ucrtbase. On x64 mingwex defines ldexp too, so the import library's member, which also
   defines it, would clash with mingwex's. Pointing the import at mingwex's copy keeps that member out. */
#include <math.h>
double (*koh_imp_ldexp)(double, int) __asm__("__imp_ldexp") = ldexp;
uintptr_t __security_cookie = 0x2B992DDFA232;
void __security_check_cookie(uintptr_t c) { (void)c; }
__asm__(".globl __chkstk\n__chkstk:\n  jmp ___chkstk_ms\n");
#endif
