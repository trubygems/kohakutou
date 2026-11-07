/* Read-only filesystem view of the code db on Windows.
   Everything Ruby and its extensions do to a path ends in a few kernel32 imports, so lld's
   --wrap=__imp_X replaces those imports and nothing above them needs patching. A wrapper for
   __imp_X is a data pointer to the replacement, and __real___imp_X is the real function.

   A file opened to be read becomes a temp file that deletes itself, because the handle then
   works with everything: ReadFile, CreateFileMapping, the CRT. Anything opened only to be
   looked at (stat, directories) gets a made-up handle, so stat costs no syscalls. Those must
   never reach an API that isn't wrapped here, and Ruby's stat and opendir paths don't. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sqlite3.h>
#include <zlib.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#define ROOT "__koh__"
#define RL (sizeof ROOT - 1)
#define KOH_DB_FORMAT 1   /* lib/kohakutou/version.rb writes this as the db's user_version */
#define MAX 4096
extern sqlite3 *koh_vfs_db;

#define WRAP(ret, name, args) \
  extern ret (WINAPI *__real___imp_##name) args; \
  static ret WINAPI my_##name args; \
  ret (WINAPI *__wrap___imp_##name) args = my_##name; \
  static ret WINAPI my_##name args
#define REAL(name) __real___imp_##name

static CRITICAL_SECTION mu;
static FILETIME koh_vfs_ft;
static int trace;
static char vcwd[MAX];   /* "/__koh__/..." while the cwd is virtual */

static int norm(const char *in, char *out) {            /* canonical key, no leading slash */
  size_t o = 0; const char *s = in; out[0] = 0;
  while (*s) {
    while (*s == '/') s++;
    const char *e = s; while (*e && *e != '/') e++;
    size_t l = e - s;
    if (l == 2 && s[0] == '.' && s[1] == '.') { while (o > 0 && out[--o] != '/') {} out[o] = 0; }
    else if (l && !(l == 1 && s[0] == '.')) {
      if (o + l + 2 >= MAX) return 0;
      if (o) out[o++] = '/';
      memcpy(out + o, s, l); o += l; out[o] = 0;
    }
    s = e;
  }
  return 1;
}
static int reserved(const char *s) {
  return !_stricmp(s, "NUL") || !_stricmp(s, "CON") || !_stricmp(s, "CONIN$") || !_stricmp(s, "CONOUT$");
}
/* 1 if p lives in the db; key is its db path. "C:\__koh__\x", "/__koh__/x" and "\\?\C:\__koh__\x" are all the same file. */
static int virt(const wchar_t *w, char *key) {
  char u[MAX], a[MAX * 2], n[MAX];
  if (!koh_vfs_db || !w) return 0;
  if (!vcwd[0] && !wcsstr(w, L"__koh__")) return 0;   /* the common case, kept cheap */
  if (!WideCharToMultiByte(CP_UTF8, 0, w, -1, u, sizeof u, 0, 0)) return 0;
  for (char *c = u; *c; c++) if (*c == '\\') *c = '/';
  char *s = u;
  if (!strncmp(s, "//?/", 4)) s += 4;
  if (s[0] == '/' && s[1] == '/') return 0;             /* UNC */
  if (isalpha((unsigned char)s[0]) && s[1] == ':') { if (s[2] != '/') return 0; s += 2; }
  if (s[0] == '/') snprintf(a, sizeof a, "%s", s);
  else if (vcwd[0] && !reserved(s)) snprintf(a, sizeof a, "%s/%s", vcwd, s);
  else return 0;
  if (!norm(a, n)) return 0;
  if (strncmp(n, ROOT, RL) || (n[RL] && n[RL] != '/')) return 0;
  strcpy(key, n[RL] ? n + RL + 1 : "");
  return 1;
}

/* Immutable index of every file and directory, built once before Ruby starts; lookups take no lock. */
typedef struct { char *p; long long size; int k; } E;
static E *tab; static size_t tmask, tcap;
static size_t hsh(const char *s) { size_t h = 5381; while (*s) h = h * 33 + (unsigned char)*s++; return h; }
static E *slot(const char *k) { size_t i = hsh(k) & tmask; while (tab[i].p && strcmp(tab[i].p, k)) i = (i + 1) & tmask; return &tab[i]; }
static void check_format(void) {
  sqlite3_stmt *q; int ok = 0, have = 0;
  if (sqlite3_prepare_v2(koh_vfs_db, "pragma user_version", -1, &q, 0) == SQLITE_OK) {
    if (sqlite3_step(q) == SQLITE_ROW) { have = sqlite3_column_int(q, 0); ok = 1; }
    sqlite3_finalize(q);
  }
  if (!ok) { fprintf(stderr, "kohakutou: the packed database is unreadable\n"); _exit(70); }
  if (have != KOH_DB_FORMAT) {
    fprintf(stderr, "kohakutou: the packed code is format %d, but this runtime reads format %d. Pack the app again with this version.\n", have, KOH_DB_FORMAT);
    _exit(70);
  }
}
void koh_vfs_index(void) {
  sqlite3_stmt *q; size_t n = 0, cap = 64; wchar_t exe[MAX]; WIN32_FILE_ATTRIBUTE_DATA d0;
  InitializeCriticalSection(&mu);
  trace = !!getenv("KOH_TRACE");
  if (GetModuleFileNameW(0, exe, MAX) && GetFileAttributesExW(exe, GetFileExInfoStandard, &d0)) koh_vfs_ft = d0.ftLastWriteTime;
  check_format();
  sqlite3_prepare_v2(koh_vfs_db, "select count(*) from files", -1, &q, 0); sqlite3_step(q); n = sqlite3_column_int64(q, 0); sqlite3_finalize(q);
  while (cap < n * 4) cap *= 2;
  tab = calloc(cap, sizeof(E)); tmask = cap - 1; tcap = cap;
  sqlite3_prepare_v2(koh_vfs_db, "select path, size from files", -1, &q, 0);
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *p = (const char *)sqlite3_column_text(q, 0); E *e = slot(p);
    e->p = strdup(p); e->k = 1; e->size = sqlite3_column_int64(q, 1);
    char d[MAX]; snprintf(d, sizeof d, "%s", p);
    for (char *s = strrchr(d, '/'); s; s = strrchr(d, '/')) {
      *s = 0; E *x = slot(d);
      if (x->p) break;
      x->p = strdup(d); x->k = 2;
    }
  }
  sqlite3_finalize(q);
}
/* 0 none, 1 file, 2 dir */
static int kind(const char *key, long long *size) {
  if (!key[0]) { if (size) *size = 0; return 2; }
  E *e = slot(key);
  if (!e->p) return 0;
  if (size) *size = e->size;
  return e->k;
}
static DWORD attrs(int k) { return k == 2 ? (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY) : FILE_ATTRIBUTE_READONLY; }

/* Made-up handles: stat handles and directory listings. */
#define FAKE_BASE 0x4B480000u
#define FAKE_MAX 4096
typedef struct { char *key; long long size; int k; char **names; int count, at; char *dir; } F;
static F fake[FAKE_MAX];
static F *fake_of(HANDLE h) {
  uintptr_t v = (uintptr_t)h;
  if (v < FAKE_BASE || v >= FAKE_BASE + FAKE_MAX * 4u || (v & 3)) return 0;
  F *f = &fake[(v - FAKE_BASE) >> 2];
  return f->key ? f : 0;
}
static HANDLE fake_new(const char *key, int k, long long size) {
  EnterCriticalSection(&mu);
  for (int i = 0; i < FAKE_MAX; i++) if (!fake[i].key) {
    memset(&fake[i], 0, sizeof(F)); fake[i].key = strdup(key); fake[i].k = k; fake[i].size = size;
    LeaveCriticalSection(&mu);
    return (HANDLE)(uintptr_t)(FAKE_BASE + ((unsigned)i << 2));
  }
  LeaveCriticalSection(&mu);
  SetLastError(ERROR_TOO_MANY_OPEN_FILES);
  return INVALID_HANDLE_VALUE;
}
static void fake_free(F *f) {
  EnterCriticalSection(&mu);
  for (int i = 0; i < f->count; i++) free(f->names[i]);
  free(f->names); free(f->dir); free(f->key);
  memset(f, 0, sizeof(F));
  LeaveCriticalSection(&mu);
}

extern HANDLE (WINAPI *__real___imp_CreateFileW)(LPCWSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
/* Copies a db file to a temp file that vanishes when the last handle closes. */
static HANDLE extract(const char *key, long long sz) {
  static LONG seq; static sqlite3_stmt *q; wchar_t dir[MAX], path[MAX];
  if (trace) fprintf(stderr, "VFSOPEN %s\n", key);
  DWORD n = GetTempPathW(MAX, dir);
  if (!n) return INVALID_HANDLE_VALUE;
  swprintf(path, MAX, L"%lskoh-%lu-%ld.tmp", dir, GetCurrentProcessId(), InterlockedIncrement(&seq));
  HANDLE h = REAL(CreateFileW)(path, GENERIC_READ | GENERIC_WRITE | DELETE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               0, CREATE_NEW, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, 0);
  if (h == INVALID_HANDLE_VALUE) return h;
  SetFileTime(h, &koh_vfs_ft, &koh_vfs_ft, &koh_vfs_ft);
  EnterCriticalSection(&mu);
  if (!q) sqlite3_prepare_v2(koh_vfs_db, "select contents from files where path=?", -1, &q, 0);
  sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
  int ok = 0;
  if (sqlite3_step(q) == SQLITE_ROW) {
    const char *b = sqlite3_column_blob(q, 0); long long m = sqlite3_column_bytes(q, 0); char *u = 0;
    ok = 1;
    if (m != sz) {
      uLongf ul = (uLongf)sz; u = malloc(sz ? sz : 1);
      if (uncompress((Bytef *)u, &ul, (const Bytef *)b, (uLong)m) == Z_OK) { b = u; m = sz; } else ok = 0;
    }
    while (ok && m > 0) { DWORD w; if (!WriteFile(h, b, (DWORD)m, &w, 0) || !w) ok = 0; else { b += w; m -= w; } }
    free(u);
  }
  sqlite3_reset(q);
  LeaveCriticalSection(&mu);
  if (!ok) { CloseHandle(h); SetLastError(ERROR_READ_FAULT); return INVALID_HANDLE_VALUE; }
  SetFilePointer(h, 0, 0, FILE_BEGIN);
  return h;
}

#define WRITES (GENERIC_WRITE | GENERIC_ALL | FILE_WRITE_DATA | FILE_APPEND_DATA | DELETE | WRITE_DAC | WRITE_OWNER)
#define READS (GENERIC_READ | GENERIC_EXECUTE | FILE_READ_DATA | FILE_EXECUTE)
WRAP(HANDLE, CreateFileW, (LPCWSTR p, DWORD acc, DWORD sh, LPSECURITY_ATTRIBUTES sa, DWORD cr, DWORD fl, HANDLE t)) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return REAL(CreateFileW)(p, acc, sh, sa, cr, fl, t);
  int k = kind(key, &sz);
  if ((acc & WRITES) || cr == CREATE_NEW || cr == CREATE_ALWAYS || cr == TRUNCATE_EXISTING) { SetLastError(ERROR_ACCESS_DENIED); return INVALID_HANDLE_VALUE; }
  if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
  if (k == 2) {
    return fake_new(key, 2, 0);
  }
  return (acc & READS) ? extract(key, sz) : fake_new(key, 1, sz);
}
WRAP(BOOL, CloseHandle, (HANDLE h)) {
  F *f = fake_of(h);
  if (f) { fake_free(f); return TRUE; }
  return REAL(CloseHandle)(h);
}
WRAP(DWORD, GetFileType, (HANDLE h)) {
  if (fake_of(h)) { SetLastError(NO_ERROR); return FILE_TYPE_DISK; }
  return REAL(GetFileType)(h);
}
WRAP(BOOL, GetFileInformationByHandle, (HANDLE h, LPBY_HANDLE_FILE_INFORMATION i)) {
  F *f = fake_of(h);
  if (!f) return REAL(GetFileInformationByHandle)(h, i);
  size_t x = hsh(f->key);
  memset(i, 0, sizeof *i);
  i->dwFileAttributes = attrs(f->k);
  i->ftCreationTime = i->ftLastAccessTime = i->ftLastWriteTime = koh_vfs_ft;
  i->dwVolumeSerialNumber = 0xC7A7E;
  i->nFileSizeHigh = (DWORD)(f->size >> 32); i->nFileSizeLow = (DWORD)f->size;
  i->nNumberOfLinks = 1;
  i->nFileIndexHigh = (DWORD)((unsigned long long)x >> 32); i->nFileIndexLow = (DWORD)x;
  return TRUE;
}
WRAP(BOOL, GetFileInformationByHandleEx, (HANDLE h, FILE_INFO_BY_HANDLE_CLASS c, LPVOID b, DWORD n)) {
  F *f = fake_of(h);
  if (!f) return REAL(GetFileInformationByHandleEx)(h, c, b, n);
  if (c == FileAttributeTagInfo && n >= sizeof(FILE_ATTRIBUTE_TAG_INFO)) {
    FILE_ATTRIBUTE_TAG_INFO *t = b; t->FileAttributes = attrs(f->k); t->ReparseTag = 0;
    return TRUE;
  }
  SetLastError(ERROR_NOT_SUPPORTED);
  return FALSE;
}
/* Ruby turns a directory handle back into a path before listing it. */
WRAP(DWORD, GetFinalPathNameByHandleW, (HANDLE h, LPWSTR out, DWORD cch, DWORD fl)) {
  F *f = fake_of(h);
  if (!f) return REAL(GetFinalPathNameByHandleW)(h, out, cch, fl);
  wchar_t w[MAX]; char u[MAX];
  snprintf(u, sizeof u, "\\\\?\\C:\\" ROOT "%s%s", f->key[0] ? "\\" : "", f->key);
  for (char *c = u; *c; c++) if (*c == '/') *c = '\\';
  DWORD l = MultiByteToWideChar(CP_UTF8, 0, u, -1, w, MAX);
  if (!l) return 0;
  if (cch < l) return l;
  memcpy(out, w, l * sizeof(wchar_t));
  return l - 1;
}
WRAP(BOOL, DeviceIoControl, (HANDLE h, DWORD code, LPVOID in, DWORD inl, LPVOID out, DWORD outl, LPDWORD ret, LPOVERLAPPED o)) {
  if (fake_of(h)) { SetLastError(ERROR_NOT_A_REPARSE_POINT); return FALSE; }
  return REAL(DeviceIoControl)(h, code, in, inl, out, outl, ret, o);
}
WRAP(DWORD, GetFileAttributesW, (LPCWSTR p)) {
  char key[MAX];
  if (!virt(p, key)) return REAL(GetFileAttributesW)(p);
  int k = kind(key, 0);
  if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_FILE_ATTRIBUTES; }
  return attrs(k);
}
WRAP(BOOL, GetFileAttributesExW, (LPCWSTR p, GET_FILEEX_INFO_LEVELS l, LPVOID out)) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return REAL(GetFileAttributesExW)(p, l, out);
  int k = kind(key, &sz);
  if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return FALSE; }
  WIN32_FILE_ATTRIBUTE_DATA *d = out;
  d->dwFileAttributes = attrs(k);
  d->ftCreationTime = d->ftLastAccessTime = d->ftLastWriteTime = koh_vfs_ft;
  d->nFileSizeHigh = (DWORD)(sz >> 32); d->nFileSizeLow = (DWORD)sz;
  return TRUE;
}
WRAP(BOOL, CreateDirectoryW, (LPCWSTR p, LPSECURITY_ATTRIBUTES sa)) {
  char key[MAX];
  if (!virt(p, key)) return REAL(CreateDirectoryW)(p, sa);
  SetLastError(ERROR_ALREADY_EXISTS);
  return FALSE;
}
static void fill_find(WIN32_FIND_DATAW *fd, const char *name, int k, long long sz) {
  memset(fd, 0, sizeof *fd);
  fd->dwFileAttributes = attrs(k);
  fd->ftCreationTime = fd->ftLastAccessTime = fd->ftLastWriteTime = koh_vfs_ft;
  fd->nFileSizeHigh = (DWORD)(sz >> 32); fd->nFileSizeLow = (DWORD)sz;
  MultiByteToWideChar(CP_UTF8, 0, name, -1, fd->cFileName, MAX_PATH);
}
static BOOL find_next(F *f, WIN32_FIND_DATAW *fd) {
  if (f->at >= f->count) { SetLastError(ERROR_NO_MORE_FILES); return FALSE; }
  const char *nm = f->names[f->at++]; char full[MAX]; long long sz = 0; int k = 2;
  if (strcmp(nm, ".") && strcmp(nm, "..")) {
    if (f->dir) { snprintf(full, sizeof full, "%s%s%s", f->dir, f->dir[0] ? "/" : "", nm); k = kind(full, &sz); }
    else { k = f->k; sz = f->size; }
  }
  fill_find(fd, nm, k, sz);
  return TRUE;
}
WRAP(HANDLE, FindFirstFileW, (LPCWSTR p, LPWIN32_FIND_DATAW fd)) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return REAL(FindFirstFileW)(p, fd);
  char *sl = strrchr(key, '/'), *base = sl ? sl + 1 : key;
  HANDLE h;
  if (strpbrk(base, "*?")) {
    int all = !strcmp(base, "*") || !strcmp(base, "*.*");
    if (sl) *sl = 0; else key[0] = 0;
    if (kind(key, 0) != 2) { SetLastError(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if (!all) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if ((h = fake_new(key, 2, 0)) == INVALID_HANDLE_VALUE) return h;
    F *f = fake_of(h); size_t dl = strlen(key); int cap = 16;
    f->dir = strdup(key); f->names = malloc(cap * sizeof(char *));
    f->names[f->count++] = strdup("."); f->names[f->count++] = strdup("..");
    for (size_t i = 0; i < tcap; i++) {
      const char *q = tab[i].p;
      if (!q) continue;
      if (dl) { if (strncmp(q, key, dl) || q[dl] != '/') continue; q += dl + 1; }
      if (strchr(q, '/')) continue;
      if (f->count == cap) f->names = realloc(f->names, (cap *= 2) * sizeof(char *));
      f->names[f->count++] = strdup(q);
    }
  } else {
    int k = kind(key, &sz);
    if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if ((h = fake_new(key, k, sz)) == INVALID_HANDLE_VALUE) return h;
    F *f = fake_of(h);
    f->names = malloc(sizeof(char *)); f->names[f->count++] = strdup(base[0] ? base : ROOT);
  }
  find_next(fake_of(h), fd);
  return h;
}
WRAP(BOOL, FindNextFileW, (HANDLE h, LPWIN32_FIND_DATAW fd)) {
  F *f = fake_of(h);
  return f ? find_next(f, fd) : REAL(FindNextFileW)(h, fd);
}
WRAP(BOOL, FindClose, (HANDLE h)) {
  F *f = fake_of(h);
  if (f) { fake_free(f); return TRUE; }
  return REAL(FindClose)(h);
}
/* The kernel can't resolve a path against a directory it has never heard of. */
static int absolute(const wchar_t *p, wchar_t *out, size_t n) {
  if (!vcwd[0] || !p || p[0] == L'/' || p[0] == L'\\' || (p[0] && p[1] == L':')) return 0;
  wchar_t w[MAX]; MultiByteToWideChar(CP_UTF8, 0, vcwd, -1, w, MAX);
  swprintf(out, n, L"C:%ls\\%ls", w, p);
  return 1;
}
WRAP(DWORD, GetFullPathNameW, (LPCWSTR p, DWORD n, LPWSTR b, LPWSTR *fp)) {
  wchar_t a[MAX * 2];
  return REAL(GetFullPathNameW)(absolute(p, a, MAX * 2) ? a : p, n, b, fp);
}
WRAP(DWORD, GetCurrentDirectoryW, (DWORD n, LPWSTR b)) {
  if (!vcwd[0]) return REAL(GetCurrentDirectoryW)(n, b);
  wchar_t w[MAX]; char u[MAX + 2];
  snprintf(u, sizeof u, "C:%s", vcwd);
  for (char *c = u; *c; c++) if (*c == '/') *c = '\\';
  DWORD l = MultiByteToWideChar(CP_UTF8, 0, u, -1, w, MAX);
  if (n < l) return l;
  memcpy(b, w, l * sizeof(wchar_t));
  return l - 1;
}
/* Ruby's chdir and text-mode open go through the CRT, so those wrap at the CRT. Both spellings,
   the import and the thunk, because which one a caller uses depends on how it was compiled. */
static int do_chdir(const wchar_t *p, int (*real)(const wchar_t *)) {
  char key[MAX];
  if (!virt(p, key)) { int r = real(p); if (!r) vcwd[0] = 0; return r; }
  if (kind(key, 0) != 2) { errno = ENOENT; return -1; }
  snprintf(vcwd, sizeof vcwd, "/" ROOT "%s%s", key[0] ? "/" : "", key);
  return 0;
}
extern int (*__real___imp__wchdir)(const wchar_t *);
static int my_wchdir(const wchar_t *p) { return do_chdir(p, __real___imp__wchdir); }
int (*__wrap___imp__wchdir)(const wchar_t *) = my_wchdir;
int __wrap__wchdir(const wchar_t *p) { return my_wchdir(p); }
static int do_wopen(const wchar_t *p, int fl, int pm, int (*real)(const wchar_t *, int, ...)) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return real(p, fl, pm);
  int k = kind(key, &sz);
  if (fl & (_O_WRONLY | _O_RDWR | _O_CREAT | _O_TRUNC)) { errno = EACCES; return -1; }
  if (!k) { errno = ENOENT; return -1; }
  if (k == 2) { errno = EACCES; return -1; }
  HANDLE h = extract(key, sz);
  if (h == INVALID_HANDLE_VALUE) { errno = EIO; return -1; }
  int fd = _open_osfhandle((intptr_t)h, fl & (_O_TEXT | _O_RDONLY | _O_APPEND));
  if (fd == -1) REAL(CloseHandle)(h);
  return fd;
}
extern int (*__real___imp__wopen)(const wchar_t *, int, ...);
static int my_wopen(const wchar_t *p, int fl, ...) {
  va_list a; va_start(a, fl); int pm = va_arg(a, int); va_end(a);
  return do_wopen(p, fl, pm, __real___imp__wopen);
}
int (*__wrap___imp__wopen)(const wchar_t *, int, ...) = my_wopen;
int __wrap__wopen(const wchar_t *p, int fl, ...) {
  va_list a; va_start(a, fl); int pm = va_arg(a, int); va_end(a);
  return do_wopen(p, fl, pm, __real___imp__wopen);
}
/* OpenSSL reads the CA bundle with this, and the CRT calling CreateFileW inside its DLL is out of reach. */
extern FILE *(*__real___imp__wfopen)(const wchar_t *, const wchar_t *);
static FILE *my_wfopen(const wchar_t *p, const wchar_t *m) {
  char key[MAX];
  if (!virt(p, key)) return __real___imp__wfopen(p, m);
  int fd = do_wopen(p, wcspbrk(m, L"wa+") ? _O_WRONLY : _O_RDONLY | _O_BINARY, 0, __real___imp__wopen);
  return fd < 0 ? NULL : _wfdopen(fd, m);
}
FILE *(*__wrap___imp__wfopen)(const wchar_t *, const wchar_t *) = my_wfopen;
