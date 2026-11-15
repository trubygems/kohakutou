/* dlopen and dlsym for libraries linked into the binary. A static binary has no dynamic loader, and a
   library packed in the db isn't a file a loader could read anyway. So a gem's shared library is
   replaced by its static build, and these answer from the table dltable.rb generates. The gem's own
   code doesn't change: it still asks for .../libpact_ffi.so by path. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#endif

struct koh_sym { const char *name; void *addr; };
extern const char *const koh_dl_libs[];
extern const struct koh_sym koh_dl_syms[];
extern const unsigned koh_dl_nsyms;

/* True for .../libNAME.so, NAME.dll, libNAME.dylib or plain NAME. */
int koh_dl_has_lib(const char *path) {
  const char *b = path, *p;
  for (p = path; *p; p++) if (*p == '/' || *p == '\\') b = p + 1;
  if (!strncmp(b, "lib", 3)) b += 3;
  size_t n = strcspn(b, ".");
  for (int i = 0; koh_dl_libs[i]; i++)
    if (strlen(koh_dl_libs[i]) == n && !strncmp(b, koh_dl_libs[i], n)) return 1;
  return 0;
}
static int cmp(const void *k, const void *e) { return strcmp(k, ((const struct koh_sym *)e)->name); }
void *koh_dl_sym(const char *name) {
  const struct koh_sym *s = bsearch(name, koh_dl_syms, koh_dl_nsyms, sizeof *koh_dl_syms, cmp);
  return s ? s->addr : 0;
}

/* The linker points the callers at these. On Linux that is --wrap. On macOS, ld64 has no --wrap and
   the VFS needs the real dlsym, so build.sh merges these with the gems and hides them from the rest. */
#if defined(__linux__)
#define KOH_DL(name) __wrap_##name
#elif defined(__APPLE__)
#define KOH_DL(name) name
#endif

#ifdef KOH_DL
/* Non-null, and only ever handed back to the functions below. */
static char handle;
static _Thread_local char err[512]; static _Thread_local int have_err;   /* per thread, as dlerror is */
static void set_err(const char *what, const char *name) {
  snprintf(err, sizeof err, "%s: %s", name, what); have_err = 1;
}
void *KOH_DL(dlopen)(const char *path, int flags) {
  (void)flags;
  if (!path || koh_dl_has_lib(path)) return &handle;
  set_err("not linked into this binary, see koh.static", path);
  return 0;
}
void *KOH_DL(dlsym)(void *h, const char *name) {
  (void)h;
  void *p = koh_dl_sym(name);
  if (!p) set_err("symbol not in the table", name);
  return p;
}
char *KOH_DL(dlerror)(void) { if (!have_err) return 0; have_err = 0; return err; }
int KOH_DL(dlclose)(void *h) { (void)h; return 0; }
#endif

#ifdef _WIN32
/* As in windows/cvfs.c: --wrap=__imp_X replaces the import. Rust and the CRT look up system functions
   with these too, so anything but our own handle goes to the real one. */
static char win_handle;
extern HMODULE (WINAPI *__real___imp_LoadLibraryExA)(LPCSTR, HANDLE, DWORD);
extern FARPROC (WINAPI *__real___imp_GetProcAddress)(HMODULE, LPCSTR);
extern BOOL (WINAPI *__real___imp_FreeLibrary)(HMODULE);
static HMODULE WINAPI my_LoadLibraryExA(LPCSTR n, HANDLE f, DWORD fl) {
  return n && koh_dl_has_lib(n) ? (HMODULE)&win_handle : __real___imp_LoadLibraryExA(n, f, fl);
}
static FARPROC WINAPI my_GetProcAddress(HMODULE h, LPCSTR n) {
  if (h != (HMODULE)&win_handle) return __real___imp_GetProcAddress(h, n);
  FARPROC p = (FARPROC)koh_dl_sym(n);
  if (!p) SetLastError(ERROR_PROC_NOT_FOUND);
  return p;
}
static BOOL WINAPI my_FreeLibrary(HMODULE h) { return h == (HMODULE)&win_handle ? TRUE : __real___imp_FreeLibrary(h); }
HMODULE (WINAPI *__wrap___imp_LoadLibraryExA)(LPCSTR, HANDLE, DWORD) = my_LoadLibraryExA;
FARPROC (WINAPI *__wrap___imp_GetProcAddress)(HMODULE, LPCSTR) = my_GetProcAddress;
BOOL (WINAPI *__wrap___imp_FreeLibrary)(HMODULE) = my_FreeLibrary;
#endif
