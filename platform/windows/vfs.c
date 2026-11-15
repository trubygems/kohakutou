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
static volatile LONG vcwd_on;
static SRWLOCK cwdmu = SRWLOCK_INIT;
static int cwd_get(char *out) {
  if (!InterlockedCompareExchange(&vcwd_on, 0, 0)) return 0;
  AcquireSRWLockShared(&cwdmu); int r = vcwd[0] != 0; if (r) strcpy(out, vcwd); ReleaseSRWLockShared(&cwdmu);
  return r;
}
static void cwd_set(const char *key) {
  AcquireSRWLockExclusive(&cwdmu);
  if (key) snprintf(vcwd, sizeof vcwd, "/" ROOT "%s%s", key[0] ? "/" : "", key); else vcwd[0] = 0;
  InterlockedExchange(&vcwd_on, key != 0);
  ReleaseSRWLockExclusive(&cwdmu);
}
static int canon(char *key);
/* The drive a packed current directory is on: whichever the program named, or was on, when it changed to it. */
static wchar_t cwd_drive = L'C';
/* Whether w names __koh__ in any case, as the comparison after it ignores case too. */
static int has_root(const wchar_t *w) {
  for (; (w = wcschr(w, L'_')); w++) if (!_wcsnicmp(w, L"__koh__", 7)) return 1;
  return 0;
}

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
  char u[MAX], a[MAX * 2], n[MAX], c[MAX];
  if (!koh_vfs_db || !w) return 0;
  int cw = cwd_get(c);
  if (!cw && !has_root(w)) return 0;   /* the common case, kept cheap */
  if (!WideCharToMultiByte(CP_UTF8, 0, w, -1, u, sizeof u, 0, 0)) return 0;
  for (char *c = u; *c; c++) if (*c == '\\') *c = '/';
  char *s = u;
  if (!strncmp(s, "//?/", 4)) s += 4;
  if (s[0] == '/' && s[1] == '/') return 0;             /* UNC */
  if (isalpha((unsigned char)s[0]) && s[1] == ':') { if (s[2] != '/') return 0; s += 2; }
  if (s[0] == '/') snprintf(a, sizeof a, "%s", s);
  else if (cw && !reserved(s)) snprintf(a, sizeof a, "%s/%s", c, s);
  else return 0;
  if (!norm(a, n)) return 0;
  if (_strnicmp(n, ROOT, RL) || (n[RL] && n[RL] != '/')) return 0;
  strcpy(key, n[RL] ? n + RL + 1 : "");
  canon(key);
  return 1;
}

/* Immutable index of every file and directory, built once before Ruby starts; lookups take no lock. */
/* Paths compare as NTFS does by default, ignoring ASCII case; a pack holding two spellings keeps the first.
   Each directory links its entries, kid then sib, so a listing touches only them. */
typedef struct { char *p; long long size; int k; long kid, sib; } E;
static E *tab; static size_t tmask, tcap; static long root_kid = -1;
static size_t hsh(const char *s) { size_t h = 5381; while (*s) h = h * 33 + (unsigned char)tolower((unsigned char)*s++); return h; }
static E *slot(const char *k) { size_t i = hsh(k) & tmask; while (tab[i].p && _stricmp(tab[i].p, k)) i = (i + 1) & tmask; return &tab[i]; }
/* Respells key as the pack does, which is what the db is queried with. */
static int canon(char *key) { if (!key[0]) return 1; E *e = slot(key); if (!e->p) return 0; strcpy(key, e->p); return 1; }
static void link_kid(E *e, const char *p) {
  const char *s = strrchr(p, '/'); long *head = &root_kid;
  if (s) { char d[MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - p), p); head = &slot(d)->kid; }
  e->sib = *head; *head = (long)(e - tab);
}
static void unreadable(void) { fprintf(stderr, "kohakutou: the packed database is unreadable: %s\n", sqlite3_errmsg(koh_vfs_db)); _exit(70); }
static void oom(void) { fprintf(stderr, "kohakutou: out of memory indexing the packed code\n"); _exit(70); }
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
static void cache_init(void);
void koh_vfs_index(void) {
  sqlite3_stmt *q; size_t n = 0, cap = 64; wchar_t exe[MAX]; WIN32_FILE_ATTRIBUTE_DATA d0;
  InitializeCriticalSection(&mu);
  trace = !!getenv("KOH_TRACE");
  if (GetModuleFileNameW(0, exe, MAX) && GetFileAttributesExW(exe, GetFileExInfoStandard, &d0)) koh_vfs_ft = d0.ftLastWriteTime;
  check_format();
  if (sqlite3_prepare_v2(koh_vfs_db, "select count(*) from files", -1, &q, 0) != SQLITE_OK) unreadable();
  sqlite3_step(q); n = sqlite3_column_int64(q, 0); sqlite3_finalize(q);
  while (cap < n * 4) cap *= 2;
  if (!(tab = calloc(cap, sizeof(E)))) oom();
  tmask = cap - 1; tcap = cap;
  if (sqlite3_prepare_v2(koh_vfs_db, "select path, size from files", -1, &q, 0) != SQLITE_OK) unreadable();
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *p = (const char *)sqlite3_column_text(q, 0); E *e = slot(p);
    if (e->p) continue;
    if (!(e->p = strdup(p))) oom();
    e->k = 1; e->size = sqlite3_column_int64(q, 1); e->kid = -1;
    char d[MAX]; snprintf(d, sizeof d, "%s", p);
    for (char *s = strrchr(d, '/'); s; s = strrchr(d, '/')) {
      *s = 0; E *x = slot(d);
      if (x->p) break;
      if (!(x->p = strdup(d))) oom();
      x->k = 2; x->kid = -1;
    }
  }
  sqlite3_finalize(q);
  cache_init();
  /* Linked once every directory exists. A path below a file is ignored, as it can't be reached. */
  for (size_t i = 0; i < tcap; i++) if (tab[i].p) {
    const char *s = strrchr(tab[i].p, '/');
    if (s) { char d[MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - tab[i].p), tab[i].p); if (slot(d)->k != 2) continue; }
    link_kid(&tab[i], tab[i].p);
  }
}
/* 0 none, 1 file, 2 dir */
static int kind(const char *key, long long *size) {
  if (!key[0]) { if (size) *size = 0; return 2; }
  E *e = slot(key);
  if (!e->p) return 0;
  if (size) *size = e->size;
  return e->k;
}
int koh_vfs_has(const char *key) { return kind(key, 0) != 0; }
static DWORD attrs(int k) { return k == 2 ? (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY) : FILE_ATTRIBUTE_READONLY; }

/* Made-up handles: stat handles and directory listings. */
#define FAKE_BASE 0x4B480000u
/* Allocated in chunks that are never moved or freed, so fake_of reads them without the lock. */
#define FAKE_CHUNK 1024
#define FAKE_CHUNKS 256   /* up to 262144 at once, which fits below the next 0x4B48 block of handle values */
typedef struct { char *key; long long size; int k; char **names; int count, at; char *dir; } F;
static F *fakes[FAKE_CHUNKS]; static int fake_n;
static F *fake_of(HANDLE h) {
  uintptr_t v = (uintptr_t)h;
  if (v < FAKE_BASE || v >= FAKE_BASE + FAKE_CHUNK * FAKE_CHUNKS * 4u || (v & 3)) return 0;
  size_t i = (v - FAKE_BASE) >> 2; F *c = __atomic_load_n(&fakes[i / FAKE_CHUNK], __ATOMIC_ACQUIRE);
  if (!c) return 0;
  F *f = &c[i % FAKE_CHUNK];
  return f->key ? f : 0;
}
static HANDLE fake_new(const char *key, int k, long long size) {
  char *dup = strdup(key);
  EnterCriticalSection(&mu);
  for (int i = 0; dup && i < FAKE_CHUNK * FAKE_CHUNKS; i++) {
    if (i / FAKE_CHUNK >= fake_n) {
      F *c = calloc(FAKE_CHUNK, sizeof(F));
      if (!c) break;
      __atomic_store_n(&fakes[fake_n++], c, __ATOMIC_RELEASE);
    }
    F *f = &fakes[i / FAKE_CHUNK][i % FAKE_CHUNK];
    if (f->key) continue;
    memset(f, 0, sizeof(F)); f->k = k; f->size = size; f->key = dup;
    LeaveCriticalSection(&mu);
    return (HANDLE)(uintptr_t)(FAKE_BASE + ((unsigned)i << 2));
  }
  LeaveCriticalSection(&mu);
  free(dup);
  SetLastError(dup ? ERROR_TOO_MANY_OPEN_FILES : ERROR_NOT_ENOUGH_MEMORY);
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
/* Writes a db file's bytes to h. Only the lookup and a copy of the stored bytes hold the lock; inflating and
   writing don't. */
static int fill(HANDLE h, const char *key, long long sz) {
  static sqlite3_stmt *q;
  int ok = 0; char *c = 0, *u = 0; long long m = 0;
  EnterCriticalSection(&mu);
  if (!q) sqlite3_prepare_v2(koh_vfs_db, "select contents from files where path=?", -1, &q, 0);
  sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
  if (sqlite3_step(q) == SQLITE_ROW) {
    m = sqlite3_column_bytes(q, 0);
    if ((c = malloc(m ? m : 1))) { memcpy(c, sqlite3_column_blob(q, 0), m); ok = 1; }
  }
  sqlite3_reset(q);
  LeaveCriticalSection(&mu);
  const char *b = c;
  if (ok && m != sz) {
    uLongf ul = (uLongf)sz; u = malloc(sz ? sz : 1);
    if (u && uncompress((Bytef *)u, &ul, (const Bytef *)c, (uLong)m) == Z_OK && ul == (uLongf)sz) { b = u; m = sz; } else ok = 0;
  }
  while (ok && m > 0) { DWORD w; if (!WriteFile(h, b, (DWORD)m, &w, 0) || !w) ok = 0; else { b += w; m -= w; } }
  free(u); free(c);
  SetFileTime(h, &koh_vfs_ft, &koh_vfs_ft, &koh_vfs_ft);
  return ok;
}

/* KOH_CACHE names a directory to extract into once, rather than to a temp file on every open: each db gets its
   own directory below it, named by the CRC and size its packer stored, and a file is written there under a temp
   name and renamed into place, so readers in other processes see all of it or none. Opt in, as it leaves the
   packed code on disk. */
static wchar_t cache[MAX]; static size_t cache_n;
static void cache_init(void) {
  const wchar_t *c = _wgetenv(L"KOH_CACHE"); sqlite3_int64 n = 0;
  const unsigned char *d = c && *c ? sqlite3_serialize(koh_vfs_db, "main", &n, SQLITE_SERIALIZE_NOCOPY) : 0;
  if (!d || n < 72) return;
  unsigned long crc = (unsigned long)d[68] << 24 | (unsigned long)d[69] << 16 | (unsigned long)d[70] << 8 | d[71];
  int w = swprintf(cache, MAX, L"%ls\\koh-%08lx-%llx\\", c, crc, (unsigned long long)n);
  cache_n = w > 0 && w < MAX - 1024 ? (size_t)w : 0;
  for (wchar_t *s = cache; *s; s++) if (*s == L'/') *s = L'\\';
}
/* Each directory of p, failures left for creating the file to report. */
static void mkdirs(wchar_t *p) {
  for (wchar_t *s = p + 1; *s; s++) if (*s == L'\\') { *s = 0; CreateDirectoryW(p, 0); *s = L'\\'; }
}
static HANDLE cached(const char *key, long long sz) {
  static LONG seq; wchar_t path[MAX], tmp[MAX]; DWORD sh = FILE_SHARE_READ | FILE_SHARE_DELETE;
  wcscpy(path, cache);
  if (!MultiByteToWideChar(CP_UTF8, 0, key, -1, path + cache_n, (int)(MAX - cache_n))) return INVALID_HANDLE_VALUE;
  for (wchar_t *s = path + cache_n; *s; s++) if (*s == L'/') *s = L'\\';
  HANDLE h = REAL(CreateFileW)(path, GENERIC_READ, sh, 0, OPEN_EXISTING, 0, 0);
  LARGE_INTEGER have;
  if (h != INVALID_HANDLE_VALUE && GetFileSizeEx(h, &have) && have.QuadPart == sz) return h;
  if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
  mkdirs(path);
  swprintf(tmp, MAX, L"%ls.%lu-%ld.tmp", path, GetCurrentProcessId(), InterlockedIncrement(&seq));
  HANDLE t = REAL(CreateFileW)(tmp, GENERIC_WRITE | DELETE, 0, 0, CREATE_NEW, 0, 0);
  if (t == INVALID_HANDLE_VALUE) return t;
  int ok = fill(t, key, sz);
  CloseHandle(t);
  /* Another process may have put it there first, or have it open; either way it's whole, so use theirs. */
  if (!ok || !MoveFileExW(tmp, path, MOVEFILE_REPLACE_EXISTING)) DeleteFileW(tmp);
  if (!ok) { SetLastError(ERROR_READ_FAULT); return INVALID_HANDLE_VALUE; }
  return REAL(CreateFileW)(path, GENERIC_READ, sh, 0, OPEN_EXISTING, 0, 0);
}

/* Copies a db file to a temp file that vanishes when the last handle closes, or opens its KOH_CACHE copy. */
static HANDLE extract(const char *key, long long sz) {
  static LONG seq; wchar_t dir[MAX], path[MAX];
  if (trace) fprintf(stderr, "VFSOPEN %s\n", key);
  if (cache_n) { HANDLE h = cached(key, sz); if (h != INVALID_HANDLE_VALUE) return h; }
  DWORD n = GetTempPathW(MAX, dir);
  if (!n) return INVALID_HANDLE_VALUE;
  swprintf(path, MAX, L"%lskoh-%lu-%ld.tmp", dir, GetCurrentProcessId(), InterlockedIncrement(&seq));
  HANDLE h = REAL(CreateFileW)(path, GENERIC_READ | GENERIC_WRITE | DELETE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               0, CREATE_NEW, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, 0);
  if (h == INVALID_HANDLE_VALUE) return h;
  if (!fill(h, key, sz)) { CloseHandle(h); SetLastError(ERROR_READ_FAULT); return INVALID_HANDLE_VALUE; }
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
/* The drive a packed path is named on: a packed cwd's, or else the real cwd's, as Ruby names a rooted path with it. */
extern DWORD (WINAPI *__real___imp_GetCurrentDirectoryW)(DWORD, LPWSTR);
static wchar_t drive(void) {
  char c[MAX]; wchar_t cur[MAX];
  if (cwd_get(c)) return cwd_drive;
  if (REAL(GetCurrentDirectoryW)(MAX, cur) && iswalpha(cur[0]) && cur[1] == L':') return cur[0];
  return L'C';
}
/* Ruby turns a directory handle back into a path before listing it. */
WRAP(DWORD, GetFinalPathNameByHandleW, (HANDLE h, LPWSTR out, DWORD cch, DWORD fl)) {
  F *f = fake_of(h);
  if (!f) return REAL(GetFinalPathNameByHandleW)(h, out, cch, fl);
  wchar_t w[MAX]; char u[MAX];
  snprintf(u, sizeof u, "\\\\?\\%c:\\" ROOT "%s%s", (char)drive(), f->key[0] ? "\\" : "", f->key);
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
/* Changing anything packed fails as it would on a read-only volume. */
static BOOL refuse(void) { SetLastError(ERROR_ACCESS_DENIED); return FALSE; }
WRAP(BOOL, DeleteFileW, (LPCWSTR p)) { char key[MAX]; return virt(p, key) ? refuse() : REAL(DeleteFileW)(p); }
WRAP(BOOL, RemoveDirectoryW, (LPCWSTR p)) { char key[MAX]; return virt(p, key) ? refuse() : REAL(RemoveDirectoryW)(p); }
WRAP(BOOL, SetFileAttributesW, (LPCWSTR p, DWORD a)) { char key[MAX]; return virt(p, key) ? refuse() : REAL(SetFileAttributesW)(p, a); }
WRAP(BOOL, MoveFileExW, (LPCWSTR a, LPCWSTR b, DWORD fl)) { char key[MAX]; return virt(a, key) || virt(b, key) ? refuse() : REAL(MoveFileExW)(a, b, fl); }
WRAP(BOOL, MoveFileW, (LPCWSTR a, LPCWSTR b)) { char key[MAX]; return virt(a, key) || virt(b, key) ? refuse() : REAL(MoveFileW)(a, b); }
WRAP(BOOL, CreateHardLinkW, (LPCWSTR a, LPCWSTR b, LPSECURITY_ATTRIBUTES sa)) { char key[MAX]; return virt(a, key) || virt(b, key) ? refuse() : REAL(CreateHardLinkW)(a, b, sa); }
WRAP(BOOLEAN, CreateSymbolicLinkW, (LPCWSTR a, LPCWSTR b, DWORD fl)) { char key[MAX]; return virt(a, key) ? refuse() : REAL(CreateSymbolicLinkW)(a, b, fl); }
/* Copying out of the pack is a read, so it's done here; copying into it is refused. */
static BOOL copy_out(const char *key, LPCWSTR to, BOOL fail_if_exists) {
  long long sz = 0; int k = kind(key, &sz);
  if (k != 1) { SetLastError(k ? ERROR_ACCESS_DENIED : ERROR_FILE_NOT_FOUND); return FALSE; }
  HANDLE in = extract(key, sz);
  if (in == INVALID_HANDLE_VALUE) return FALSE;
  HANDLE out = REAL(CreateFileW)(to, GENERIC_WRITE, 0, 0, fail_if_exists ? CREATE_NEW : CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  BOOL ok = out != INVALID_HANDLE_VALUE; char buf[65536]; DWORD r, w;
  while (ok && ReadFile(in, buf, sizeof buf, &r, 0) && r) ok = WriteFile(out, buf, r, &w, 0) && w == r;
  DWORD e = GetLastError();
  if (out != INVALID_HANDLE_VALUE) { if (ok) SetFileTime(out, &koh_vfs_ft, &koh_vfs_ft, &koh_vfs_ft); REAL(CloseHandle)(out); if (!ok) REAL(DeleteFileW)(to); }
  REAL(CloseHandle)(in);
  if (!ok) SetLastError(e);
  return ok;
}
WRAP(BOOL, CopyFileW, (LPCWSTR a, LPCWSTR b, BOOL x)) {
  char key[MAX], k2[MAX];
  if (virt(b, k2)) return refuse();
  return virt(a, key) ? copy_out(key, b, x) : REAL(CopyFileW)(a, b, x);
}
WRAP(HRESULT, CopyFile2, (PCWSTR a, PCWSTR b, COPYFILE2_EXTENDED_PARAMETERS *x)) {
  char key[MAX], k2[MAX];
  if (virt(b, k2)) return HRESULT_FROM_WIN32(ERROR_ACCESS_DENIED);
  if (!virt(a, key)) return REAL(CopyFile2)(a, b, x);
  return copy_out(key, b, x && (x->dwCopyFlags & COPY_FILE_FAIL_IF_EXISTS)) ? S_OK : HRESULT_FROM_WIN32(GetLastError());
}
/* A DLL has to be a real file for the loader, and packed ones aren't extracted. */
WRAP(HMODULE, LoadLibraryW, (LPCWSTR p)) { char key[MAX]; if (virt(p, key)) { SetLastError(ERROR_MOD_NOT_FOUND); return 0; } return REAL(LoadLibraryW)(p); }
WRAP(HMODULE, LoadLibraryExW, (LPCWSTR p, HANDLE f, DWORD fl)) { char key[MAX]; if (virt(p, key)) { SetLastError(ERROR_MOD_NOT_FOUND); return 0; } return REAL(LoadLibraryExW)(p, f, fl); }
static void fill_find(WIN32_FIND_DATAW *fd, const char *name, int k, long long sz) {
  memset(fd, 0, sizeof *fd);
  fd->dwFileAttributes = attrs(k);
  fd->ftCreationTime = fd->ftLastAccessTime = fd->ftLastWriteTime = koh_vfs_ft;
  fd->nFileSizeHigh = (DWORD)(sz >> 32); fd->nFileSizeLow = (DWORD)sz;
  MultiByteToWideChar(CP_UTF8, 0, name, -1, fd->cFileName, MAX_PATH);
}
/* FindFirstFile's matching: * and ? ignoring case, plus the DOS forms the CRT never sends but cmd does:
   < and > for * and ? before a dot, " for a dot or the end. "*.*" matches a name without a dot. */
static int wild(const char *p, const char *s) {
  if (!strcmp(p, "*.*")) p = "*";
  for (; *p; p++, s++) {
    if (*p == '*' || *p == '<') {
      for (const char *t = s; ; t++) { if (wild(p + 1, t)) return 1; if (!*t || (*p == '<' && *t == '.' && !strchr(t + 1, '.'))) return 0; }
    }
    if (*p == '"') { if (*s == '.') continue; if (!*s) { s--; continue; } return 0; }
    if (*p == '?' || *p == '>') { if (!*s) { if (*p == '>') { s--; continue; } return 0; } if (*p == '>' && *s == '.') { s--; continue; } continue; }
    if (tolower((unsigned char)*p) != tolower((unsigned char)*s)) return 0;
  }
  return !*s;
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
  if (strpbrk(base, "*?<>\"")) {
    char pat[MAX]; snprintf(pat, sizeof pat, "%s", base);
    if (sl) *sl = 0; else key[0] = 0;
    canon(key);
    if (kind(key, 0) != 2) { SetLastError(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if ((h = fake_new(key, 2, 0)) == INVALID_HANDLE_VALUE) return h;
    F *f = fake_of(h); int cap = 16, ok = 1;
    f->dir = strdup(key); f->names = malloc(cap * sizeof(char *)); ok = f->dir && f->names;
    if (ok && wild(pat, ".")) f->names[f->count++] = strdup(".");
    if (ok && wild(pat, "..")) f->names[f->count++] = strdup("..");
    for (long i = key[0] ? slot(key)->kid : root_kid; ok && i >= 0; i = tab[i].sib) {
      const char *sep = strrchr(tab[i].p, '/'), *q = sep ? sep + 1 : tab[i].p;
      if (!wild(pat, q)) continue;
      if (f->count == cap) { char **g = realloc(f->names, (cap *= 2) * sizeof(char *)); if (!g) { ok = 0; break; } f->names = g; }
      if (!(f->names[f->count] = strdup(q))) ok = 0; else f->count++;
    }
    for (int i = 0; ok && i < f->count; i++) if (!f->names[i]) ok = 0;
    if (!ok) { fake_free(f); SetLastError(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE_VALUE; }
    if (!f->count) { fake_free(f); SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
  } else {
    int k = kind(key, &sz);
    if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if ((h = fake_new(key, k, sz)) == INVALID_HANDLE_VALUE) return h;
    F *f = fake_of(h);
    const char *sep = strrchr(key, '/');   /* key is now spelled as packed */
    if (!(f->names = malloc(sizeof(char *))) || !(f->names[0] = strdup(key[0] ? (sep ? sep + 1 : key) : ROOT))) {
      fake_free(f); SetLastError(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE_VALUE;
    }
    f->count = 1;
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
  char c[MAX];
  if (!p || p[0] == L'/' || p[0] == L'\\' || (p[0] && p[1] == L':') || !cwd_get(c)) return 0;
  wchar_t w[MAX]; MultiByteToWideChar(CP_UTF8, 0, c, -1, w, MAX);
  swprintf(out, n, L"%lc:%ls\\%ls", cwd_drive, w, p);
  return 1;
}
WRAP(DWORD, GetFullPathNameW, (LPCWSTR p, DWORD n, LPWSTR b, LPWSTR *fp)) {
  wchar_t a[MAX * 2];
  return REAL(GetFullPathNameW)(absolute(p, a, MAX * 2) ? a : p, n, b, fp);
}
WRAP(DWORD, GetCurrentDirectoryW, (DWORD n, LPWSTR b)) {
  char c[MAX];
  if (!cwd_get(c)) return REAL(GetCurrentDirectoryW)(n, b);
  wchar_t w[MAX]; char u[MAX + 2];
  snprintf(u, sizeof u, "%c:%s", (char)cwd_drive, c);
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
  if (!virt(p, key)) { int r = real(p); if (!r) cwd_set(0); return r; }
  if (kind(key, 0) != 2) { errno = ENOENT; return -1; }
  /* A relative or rooted path from a packed directory stays on its drive; from a real one, on that one's. */
  wchar_t cur[MAX]; char was[MAX];
  if (iswalpha(p[0]) && p[1] == L':') cwd_drive = p[0];
  else if (!cwd_get(was) && REAL(GetCurrentDirectoryW)(MAX, cur) && iswalpha(cur[0]) && cur[1] == L':') cwd_drive = cur[0];
  /* The process's own cwd moves somewhere real, so a child or a call this file doesn't see isn't left
     in a directory the program has already left. */
  wchar_t sys[MAX]; if (GetSystemDirectoryW(sys, MAX)) SetCurrentDirectoryW(sys);
  cwd_set(key);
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
