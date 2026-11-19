/* Read-only filesystem view of the code db on Windows.
   Everything Ruby and its extensions do to a path ends in a few kernel32 imports, so lld's
   --wrap=__imp_X replaces those imports and nothing above them needs patching. A wrapper for
   __imp_X is a data pointer to the replacement, and __real___imp_X is the real function.

   A file opened to be read is served from memory through a placeholder handle (see mem_open), and becomes a temp
   file that deletes itself only where the kernel or the CRT's DLL must read it: a mapping, _wfopen, CopyFile.
   Anything opened only to be looked at (stat, directories) gets a made-up handle, so stat costs no syscalls.
   Those must never reach an API that isn't wrapped here, and Ruby's stat and opendir paths don't. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <zlib.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#define ROOT "__koh__"
#define RL (sizeof ROOT - 1)
#define MAX 4096
#define KOH_KEY_MAX MAX
#define KOH_NOCASE
#include "../../runtime/vfs-index.h"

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
/* The drive a packed current directory is on: whichever the program named, or was on, when it changed to it. */
static wchar_t cwd_drive = L'C';
/* Whether w names __koh__ in any case, as the comparison after it ignores case too. */
static int has_root(const wchar_t *w) {
  for (; (w = wcschr(w, L'_')); w++) if (!_wcsnicmp(w, L"__koh__", 7)) return 1;
  return 0;
}

static int reserved(const char *s) {
  return !_stricmp(s, "NUL") || !_stricmp(s, "CON") || !_stricmp(s, "CONIN$") || !_stricmp(s, "CONOUT$");
}
/* 1 if p lives in the db; key is its db path. "C:\__koh__\x", "/__koh__/x" and "\\?\C:\__koh__\x" are all the same file. */
static int virt(const wchar_t *w, char *key) {
  char u[MAX], a[MAX * 2], n[MAX], c[MAX];
  if (!arc || !w) return 0;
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

static void cache_init(void);
static void mem_init(void);
void koh_vfs_index(void) {
  wchar_t exe[MAX]; WIN32_FILE_ATTRIBUTE_DATA d0;
  InitializeCriticalSection(&mu);
  trace = !!getenv("KOH_TRACE");
  if (GetModuleFileNameW(0, exe, MAX) && GetFileAttributesExW(exe, GetFileExInfoStandard, &d0)) koh_vfs_ft = d0.ftLastWriteTime;
  cache_init();
  mem_init();
}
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
/* Writes a packed file's bytes to h: straight from the archive when it's stored as it is, else through a copy.
   Needs no lock, as the archive doesn't change. */
static int fill(HANDLE h, const char *key, long long sz) {
  E *e = slot(key); char *u = 0; const char *b; long long m = sz;
  int ok = e->p && e->k == 1 && e->size == sz;
  if (ok && e->stored == sz) b = (const char *)e->data;
  else if (ok && (u = malloc(sz ? sz : 1)) && !unpack(e, u)) b = u;
  else ok = 0;
  while (ok && m > 0) { DWORD w, c = m > 1 << 30 ? 1 << 30 : (DWORD)m; if (!WriteFile(h, b, c, &w, 0) || !w) ok = 0; else { b += w; m -= w; } }
  free(u);
  SetFileTime(h, &koh_vfs_ft, &koh_vfs_ft, &koh_vfs_ft);
  return ok;
}

/* KOH_CACHE names a directory to extract into once, rather than to a temp file on every open: each db gets its
   own directory below it, named by the CRC and size its packer stored, and a file is written there under a temp
   name and renamed into place, so readers in other processes see all of it or none. Opt in, as it leaves the
   packed code on disk. */
static wchar_t cache[MAX]; static size_t cache_n;
static void cache_init(void) {
  const wchar_t *c = _wgetenv(L"KOH_CACHE");
  if (!c || !*c || !arc) return;
  unsigned long crc = (unsigned long)le(arc + 12, 4);
  int w = swprintf(cache, MAX, L"%ls\\koh-%08lx-%llx\\", c, crc, arc_n);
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

/* The last few temp files, each held open by a handle of its own so that opening it again, as Ruby does a file it
   requires (once to check it, once to read it), opens the same file rather than writing another. One that drops
   out goes once its other handles close. */
#define KEEP 16
static struct { char *key; HANDLE h; wchar_t *path; } keep[KEEP];
static int keep_at; static SRWLOCK keepmu = SRWLOCK_INIT;
extern BOOL (WINAPI *__real___imp_CloseHandle)(HANDLE);
#define SHARE_ALL (FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
static HANDLE kept(const char *key) {
  HANDLE h = INVALID_HANDLE_VALUE;
  AcquireSRWLockShared(&keepmu);
  for (int i = 0; i < KEEP; i++)
    if (keep[i].key && !strcmp(keep[i].key, key)) { h = REAL(CreateFileW)(keep[i].path, GENERIC_READ, SHARE_ALL, 0, OPEN_EXISTING, 0, 0); break; }
  ReleaseSRWLockShared(&keepmu);
  return h;
}
static void keep_add(const char *key, const wchar_t *path, HANDLE h) {
  HANDLE k; char *kc = strdup(key); wchar_t *pc = _wcsdup(path);
  if (!kc || !pc || !DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &k, 0, FALSE, DUPLICATE_SAME_ACCESS)) { free(kc); free(pc); return; }
  AcquireSRWLockExclusive(&keepmu);
  int i = keep_at; keep_at = (keep_at + 1) % KEEP;
  HANDLE old = keep[i].h; char *ok = keep[i].key; wchar_t *op = keep[i].path;
  keep[i].key = kc; keep[i].path = pc; keep[i].h = k;
  ReleaseSRWLockExclusive(&keepmu);
  if (ok) { REAL(CloseHandle)(old); free(ok); free(op); }
}

/* Copies a db file to a temp file that vanishes when the last handle closes, or opens its KOH_CACHE copy. */
static HANDLE extract(const char *key, long long sz) {
  static LONG seq; wchar_t dir[MAX], path[MAX];
  if (trace) fprintf(stderr, "VFSOPEN %s\n", key);
  if (cache_n) { HANDLE h = cached(key, sz); if (h != INVALID_HANDLE_VALUE) return h; }
  HANDLE h = kept(key);
  if (h != INVALID_HANDLE_VALUE) return h;
  DWORD n = GetTempPathW(MAX, dir);
  if (!n) return INVALID_HANDLE_VALUE;
  swprintf(path, MAX, L"%lskoh-%lu-%ld.tmp", dir, GetCurrentProcessId(), InterlockedIncrement(&seq));
  h = REAL(CreateFileW)(path, GENERIC_READ | GENERIC_WRITE | DELETE, SHARE_ALL, 0, CREATE_NEW, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, 0);
  if (h == INVALID_HANDLE_VALUE) return h;
  if (!fill(h, key, sz)) { CloseHandle(h); SetLastError(ERROR_READ_FAULT); return INVALID_HANDLE_VALUE; }
  SetFilePointer(h, 0, 0, FILE_BEGIN);
  keep_add(key, path, h);
  return h;
}

/* A packed file opened to be read is served from memory. Its handle is a placeholder, the executable opened only to
   read its attributes, so whatever isn't wrapped here fails rather than reading the wrong bytes: ReadFile through
   the CRT's own copy in its DLL is refused for want of read access. Ruby's reads, seeks, stat and close all reach
   these wrappers. A mapping of one is made from a temp file, as the kernel must read that itself. Handles that
   share a file object (DuplicateHandle, dup) share the state, and so the file position, as on a real file. */
typedef struct { char *key; long long size; const char *data; char *own; long long pos; LONG refs; HANDLE priv; SRWLOCK mu; } M;
typedef struct { HANDLE h; M *m; } MH;
static MH *mems; static size_t mem_cap; static volatile LONG mem_n;
static SRWLOCK memmu = SRWLOCK_INIT;
static wchar_t self_exe[MAX];
static BOOL (WINAPI *same_object)(HANDLE, HANDLE);
static size_t mem_hash(HANDLE h) { return (size_t)(((uintptr_t)h >> 2) * 0x9E3779B97F4A7C15ull); }
static void mem_unref(M *m) {
  if (InterlockedDecrement(&m->refs)) return;
  REAL(CloseHandle)(m->priv); free(m->own); free(m->key); free(m);
}
/* Removes h, returning what it held, with its reference. */
static M *mem_take(HANDLE h) {
  if (!InterlockedCompareExchange(&mem_n, 0, 0) || h == INVALID_HANDLE_VALUE || !h) return 0;
  M *m = 0;
  AcquireSRWLockExclusive(&memmu);
  size_t i = mem_hash(h) & (mem_cap - 1);
  for (; mems[i].h; i = (i + 1) & (mem_cap - 1)) if (mems[i].h == h) break;
  if (mems[i].h) {
    m = mems[i].m; mems[i].h = 0; mems[i].m = 0; InterlockedDecrement(&mem_n);
    /* Linear probing: move up whatever followed, so lookups never stop at the gap. */
    for (size_t j = (i + 1) & (mem_cap - 1); mems[j].h; j = (j + 1) & (mem_cap - 1)) {
      size_t want = mem_hash(mems[j].h) & (mem_cap - 1);
      if ((j > i && (want <= i || want > j)) || (j < i && want <= i && want > j)) { mems[i] = mems[j]; mems[j].h = 0; mems[j].m = 0; i = j; }
    }
  }
  ReleaseSRWLockExclusive(&memmu);
  return m;
}
/* Adds h for m, taking a reference. */
static int mem_put(HANDLE h, M *m) {
  M *stale = mem_take(h);
  if (stale) mem_unref(stale);
  AcquireSRWLockExclusive(&memmu);
  if ((size_t)(mem_n + 1) * 2 > mem_cap) {
    size_t nc = mem_cap ? mem_cap * 2 : 64; MH *g = calloc(nc, sizeof *g), *old = mems; size_t oc = mem_cap;
    if (!g) { ReleaseSRWLockExclusive(&memmu); return 0; }
    mems = g; mem_cap = nc;
    for (size_t i = 0; i < oc; i++) if (old[i].h) {
      size_t j = mem_hash(old[i].h) & (nc - 1);
      while (mems[j].h) j = (j + 1) & (nc - 1);
      mems[j] = old[i];
    }
    free(old);
  }
  size_t i = mem_hash(h) & (mem_cap - 1);
  while (mems[i].h) i = (i + 1) & (mem_cap - 1);
  mems[i].h = h; mems[i].m = m; InterlockedIncrement(&m->refs); InterlockedIncrement(&mem_n);
  ReleaseSRWLockExclusive(&memmu);
  return 1;
}
static M *mem_of(HANDLE h) {
  if (!InterlockedCompareExchange(&mem_n, 0, 0) || h == INVALID_HANDLE_VALUE || !h) return 0;
  M *m = 0;
  AcquireSRWLockShared(&memmu);
  for (size_t i = mem_hash(h) & (mem_cap - 1); mems[i].h; i = (i + 1) & (mem_cap - 1)) if (mems[i].h == h) { m = mems[i].m; break; }
  ReleaseSRWLockShared(&memmu);
  /* A handle closed where this file can't see, inside the CRT's DLL, leaves its entry behind, and the value can come
     back as another handle: that one isn't the placeholder's file object. */
  if (m && same_object && !same_object(h, m->priv)) { M *s = mem_take(h); if (s) mem_unref(s); return 0; }
  return m;
}
/* KOH_EXTRACT=1 extracts every read as before, to compare or to rule this out. */
static void mem_init(void) {
  const char *x = getenv("KOH_EXTRACT");
  if ((x && *x && strcmp(x, "0")) || !GetModuleFileNameW(0, self_exe, MAX)) self_exe[0] = 0;
  HMODULE kb = GetModuleHandleW(L"kernelbase.dll");
  if (kb) same_object = (BOOL (WINAPI *)(HANDLE, HANDLE))(void (*)(void))GetProcAddress(kb, "CompareObjectHandles");
}
/* A placeholder handle for key, or INVALID_HANDLE_VALUE to extract it instead. */
static HANDLE mem_open(const char *key, long long sz, BOOL inherit) {
  if (!self_exe[0]) return INVALID_HANDLE_VALUE;
  E *e = slot(key);
  if (!e->p || e->k != 1 || e->size != sz) return INVALID_HANDLE_VALUE;
  M *m = calloc(1, sizeof *m);
  if (!m || !(m->key = strdup(key))) { free(m); return INVALID_HANDLE_VALUE; }
  m->size = sz; InitializeSRWLock(&m->mu);
  if (e->stored == sz) m->data = (const char *)e->data;
  else if (!(m->own = malloc(sz ? sz : 1)) || unpack(e, m->own)) { free(m->own); free(m->key); free(m); return INVALID_HANDLE_VALUE; }
  else m->data = m->own;
  SECURITY_ATTRIBUTES sa = { sizeof sa, 0, inherit };
  HANDLE h = REAL(CreateFileW)(self_exe, FILE_READ_ATTRIBUTES, SHARE_ALL, &sa, OPEN_EXISTING, 0, 0);
  if (h != INVALID_HANDLE_VALUE && !DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &m->priv, 0, FALSE, DUPLICATE_SAME_ACCESS)) m->priv = 0;
  if (h == INVALID_HANDLE_VALUE || !m->priv || !mem_put(h, m)) {
    if (h != INVALID_HANDLE_VALUE) REAL(CloseHandle)(h);
    if (m->priv) REAL(CloseHandle)(m->priv);
    free(m->own); free(m->key); free(m);
    return INVALID_HANDLE_VALUE;
  }
  if (trace) fprintf(stderr, "VFSOPEN %s (memory)\n", key);
  return h;
}
/* Up to n bytes from off, or the position when off is null, which then moves on past them. */
static DWORD mem_read(M *m, void *buf, DWORD n, const long long *off) {
  AcquireSRWLockExclusive(&m->mu);
  long long at = off ? *off : m->pos, c = at < m->size ? m->size - at : 0;
  if (c > n) c = n;
  if (c > 0) memcpy(buf, m->data + at, (size_t)c);
  if (c >= 0) m->pos = at + c;
  ReleaseSRWLockExclusive(&m->mu);
  return (DWORD)c;
}
static int mem_seek(M *m, long long d, DWORD how, long long *out) {
  AcquireSRWLockExclusive(&m->mu);
  long long np = (how == FILE_BEGIN ? 0 : how == FILE_CURRENT ? m->pos : m->size) + d;
  if (how > FILE_END) np = -2;
  if (np >= 0) m->pos = np;
  ReleaseSRWLockExclusive(&m->mu);
  if (np == -2) { SetLastError(ERROR_INVALID_PARAMETER); return 0; }
  if (np < 0) { SetLastError(ERROR_NEGATIVE_SEEK); return 0; }
  *out = np;
  return 1;
}
WRAP(BOOL, ReadFile, (HANDLE h, LPVOID buf, DWORD n, LPDWORD got, LPOVERLAPPED ol)) {
  M *m = mem_of(h);
  if (!m) return REAL(ReadFile)(h, buf, n, got, ol);
  if (!ol) { DWORD c = mem_read(m, buf, n, 0); if (got) *got = c; SetLastError(NO_ERROR); return TRUE; }
  /* An offset given on a handle opened for synchronous reads: at or past the end that's ERROR_HANDLE_EOF. */
  long long off = ((long long)ol->OffsetHigh << 32) | ol->Offset;
  DWORD c = off < m->size ? mem_read(m, buf, n, &off) : 0;
  if (got) *got = c;
  ol->InternalHigh = c; ol->Internal = (n && !c) ? (ULONG_PTR)0xC0000011L : 0;   /* STATUS_END_OF_FILE */
  if (ol->hEvent) SetEvent(ol->hEvent);
  if (n && !c) { SetLastError(ERROR_HANDLE_EOF); return FALSE; }
  SetLastError(NO_ERROR);
  return TRUE;
}
WRAP(BOOL, GetOverlappedResult, (HANDLE h, LPOVERLAPPED ol, LPDWORD got, BOOL wait)) {
  if (!mem_of(h)) return REAL(GetOverlappedResult)(h, ol, got, wait);
  *got = (DWORD)ol->InternalHigh;
  if (ol->Internal) { SetLastError(ERROR_HANDLE_EOF); return FALSE; }
  return TRUE;
}
WRAP(DWORD, SetFilePointer, (HANDLE h, LONG lo, PLONG hi, DWORD how)) {
  M *m = mem_of(h); long long np;
  if (!m) return REAL(SetFilePointer)(h, lo, hi, how);
  if (!mem_seek(m, hi ? (long long)(((unsigned long long)(DWORD)*hi << 32) | (DWORD)lo) : lo, how, &np)) return INVALID_SET_FILE_POINTER;
  if (hi) *hi = (LONG)(np >> 32);
  else if (np >> 32) { SetLastError(ERROR_INVALID_PARAMETER); return INVALID_SET_FILE_POINTER; }
  SetLastError(NO_ERROR);
  return (DWORD)np;
}
WRAP(BOOL, SetFilePointerEx, (HANDLE h, LARGE_INTEGER d, PLARGE_INTEGER out, DWORD how)) {
  M *m = mem_of(h); long long np;
  if (!m) return REAL(SetFilePointerEx)(h, d, out, how);
  if (!mem_seek(m, d.QuadPart, how, &np)) return FALSE;
  if (out) out->QuadPart = np;
  return TRUE;
}
WRAP(DWORD, GetFileSize, (HANDLE h, LPDWORD hi)) {
  M *m = mem_of(h);
  if (!m) return REAL(GetFileSize)(h, hi);
  if (hi) *hi = (DWORD)(m->size >> 32);
  SetLastError(NO_ERROR);
  return (DWORD)m->size;
}
WRAP(BOOL, GetFileSizeEx, (HANDLE h, PLARGE_INTEGER sz)) {
  M *m = mem_of(h);
  if (!m) return REAL(GetFileSizeEx)(h, sz);
  sz->QuadPart = m->size;
  return TRUE;
}
/* Nothing else can write a packed file, so a lock always succeeds. */
WRAP(BOOL, LockFileEx, (HANDLE h, DWORD fl, DWORD r, DWORD lo, DWORD hi, LPOVERLAPPED ol)) {
  if (!mem_of(h)) return REAL(LockFileEx)(h, fl, r, lo, hi, ol);
  if (ol) { ol->Internal = 0; ol->InternalHigh = 0; if (ol->hEvent) SetEvent(ol->hEvent); }
  return TRUE;
}
WRAP(BOOL, UnlockFileEx, (HANDLE h, DWORD r, DWORD lo, DWORD hi, LPOVERLAPPED ol)) {
  if (!mem_of(h)) return REAL(UnlockFileEx)(h, r, lo, hi, ol);
  if (ol) { ol->Internal = 0; ol->InternalHigh = 0; if (ol->hEvent) SetEvent(ol->hEvent); }
  return TRUE;
}
WRAP(BOOL, UnlockFile, (HANDLE h, DWORD ol, DWORD oh, DWORD lo, DWORD hi)) {
  return mem_of(h) ? TRUE : REAL(UnlockFile)(h, ol, oh, lo, hi);
}
/* Same-process copies share the state; one for another process is the bare placeholder, and its reads fail. */
WRAP(BOOL, DuplicateHandle, (HANDLE sp, HANDLE s, HANDLE tp, LPHANDLE t, DWORD acc, BOOL inh, DWORD opt)) {
  M *m = GetProcessId(sp) == GetCurrentProcessId() ? mem_of(s) : 0;
  if (!m) return REAL(DuplicateHandle)(sp, s, tp, t, acc, inh, opt);
  InterlockedIncrement(&m->refs);
  if (opt & DUPLICATE_CLOSE_SOURCE) { M *was = mem_take(s); if (was) mem_unref(was); }
  BOOL r = REAL(DuplicateHandle)(sp, s, tp, t, acc, inh, opt);
  if (r && t && GetProcessId(tp) == GetCurrentProcessId()) mem_put(*t, m);
  mem_unref(m);
  return r;
}
/* The kernel reads a mapping itself, so it's made from a real copy, which the mapping keeps until it's unmapped. */
#define MAP(name, str) \
  WRAP(HANDLE, name, (HANDLE h, LPSECURITY_ATTRIBUTES sa, DWORD prot, DWORD hi, DWORD lo, str n)) { \
    M *m = mem_of(h); \
    if (!m) return REAL(name)(h, sa, prot, hi, lo, n); \
    HANDLE t = extract(m->key, m->size); \
    if (t == INVALID_HANDLE_VALUE) return 0; \
    HANDLE r = REAL(name)(t, sa, prot, hi, lo, n); DWORD e = GetLastError(); \
    REAL(CloseHandle)(t); SetLastError(e); \
    return r; \
  }
MAP(CreateFileMappingA, LPCSTR)
MAP(CreateFileMappingW, LPCWSTR)

/* A trailing separator asks for a directory, which NTFS refuses to open a file as. */
static int dir_only(const wchar_t *p) { size_t l = wcslen(p); return l && (p[l - 1] == L'\\' || p[l - 1] == L'/'); }
#define WRITES (GENERIC_WRITE | GENERIC_ALL | FILE_WRITE_DATA | FILE_APPEND_DATA | DELETE | WRITE_DAC | WRITE_OWNER)
#define READS (GENERIC_READ | GENERIC_EXECUTE | FILE_READ_DATA | FILE_EXECUTE)
WRAP(HANDLE, CreateFileW, (LPCWSTR p, DWORD acc, DWORD sh, LPSECURITY_ATTRIBUTES sa, DWORD cr, DWORD fl, HANDLE t)) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return REAL(CreateFileW)(p, acc, sh, sa, cr, fl, t);
  int k = kind(key, &sz);
  if ((acc & WRITES) || cr == CREATE_NEW || cr == CREATE_ALWAYS || cr == TRUNCATE_EXISTING) { SetLastError(ERROR_ACCESS_DENIED); return INVALID_HANDLE_VALUE; }
  if (!k) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
  if (k == 1 && dir_only(p)) { SetLastError(ERROR_DIRECTORY); return INVALID_HANDLE_VALUE; }
  /* A directory opens only with FILE_FLAG_BACKUP_SEMANTICS, as on NTFS; Ruby's open of one then reports EISDIR. */
  if (k == 2) {
    if (!(fl & FILE_FLAG_BACKUP_SEMANTICS)) { SetLastError(ERROR_ACCESS_DENIED); return INVALID_HANDLE_VALUE; }
    return fake_new(key, 2, 0);
  }
  if (!(acc & READS)) return fake_new(key, 1, sz);
  HANDLE h = mem_open(key, sz, sa && sa->bInheritHandle);
  return h != INVALID_HANDLE_VALUE ? h : extract(key, sz);
}
WRAP(BOOL, CloseHandle, (HANDLE h)) {
  F *f = fake_of(h);
  if (f) { fake_free(f); return TRUE; }
  M *m = mem_take(h);
  if (m) mem_unref(m);
  return REAL(CloseHandle)(h);
}
/* What a made-up or memory handle names: its key, kind and size. */
static int about(HANDLE h, const char **key, int *k, long long *size) {
  F *f = fake_of(h); M *m;
  if (f) { *key = f->key; *k = f->k; *size = f->size; return 1; }
  if ((m = mem_of(h))) { *key = m->key; *k = 1; *size = m->size; return 1; }
  return 0;
}
WRAP(DWORD, GetFileType, (HANDLE h)) {
  if (fake_of(h)) { SetLastError(NO_ERROR); return FILE_TYPE_DISK; }
  return REAL(GetFileType)(h);
}
WRAP(BOOL, GetFileInformationByHandle, (HANDLE h, LPBY_HANDLE_FILE_INFORMATION i)) {
  const char *key; int k; long long size;
  if (!about(h, &key, &k, &size)) return REAL(GetFileInformationByHandle)(h, i);
  size_t x = hsh(key);
  memset(i, 0, sizeof *i);
  i->dwFileAttributes = attrs(k);
  i->ftCreationTime = i->ftLastAccessTime = i->ftLastWriteTime = koh_vfs_ft;
  i->dwVolumeSerialNumber = 0xC7A7E;
  i->nFileSizeHigh = (DWORD)(size >> 32); i->nFileSizeLow = (DWORD)size;
  i->nNumberOfLinks = 1;
  i->nFileIndexHigh = (DWORD)((unsigned long long)x >> 32); i->nFileIndexLow = (DWORD)x;
  return TRUE;
}
WRAP(BOOL, GetFileInformationByHandleEx, (HANDLE h, FILE_INFO_BY_HANDLE_CLASS c, LPVOID b, DWORD n)) {
  const char *key; int k; long long size;
  if (!about(h, &key, &k, &size)) return REAL(GetFileInformationByHandleEx)(h, c, b, n);
  if (c == FileAttributeTagInfo && n >= sizeof(FILE_ATTRIBUTE_TAG_INFO)) {
    FILE_ATTRIBUTE_TAG_INFO *t = b; t->FileAttributes = attrs(k); t->ReparseTag = 0;
    return TRUE;
  }
  /* Ruby's File.identical? and stat's inode, the same as GetFileInformationByHandle's. */
  if (c == FileIdInfo && n >= sizeof(FILE_ID_INFO)) {
    FILE_ID_INFO *t = b; unsigned long long x = hsh(key);
    memset(t, 0, sizeof *t); t->VolumeSerialNumber = 0xC7A7E; memcpy(&t->FileId, &x, sizeof x);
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
  const char *key; int k; long long size;
  if (!about(h, &key, &k, &size)) return REAL(GetFinalPathNameByHandleW)(h, out, cch, fl);
  wchar_t w[MAX]; char u[MAX];
  snprintf(u, sizeof u, "\\\\?\\%c:\\" ROOT "%s%s", (char)drive(), key[0] ? "\\" : "", key);
  for (char *c = u; *c; c++) if (*c == '/') *c = '\\';
  DWORD l = MultiByteToWideChar(CP_UTF8, 0, u, -1, w, MAX);
  if (!l) return 0;
  if (cch < l) return l;
  memcpy(out, w, l * sizeof(wchar_t));
  return l - 1;
}
WRAP(BOOL, DeviceIoControl, (HANDLE h, DWORD code, LPVOID in, DWORD inl, LPVOID out, DWORD outl, LPDWORD ret, LPOVERLAPPED o)) {
  const char *key; int k; long long size;
  if (about(h, &key, &k, &size)) { SetLastError(ERROR_NOT_A_REPARSE_POINT); return FALSE; }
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
static int do_wopen(const wchar_t *p, int fl, int pm, int (*real)(const wchar_t *, int, ...), int mem) {
  char key[MAX]; long long sz = 0;
  if (!virt(p, key)) return real(p, fl, pm);
  int k = kind(key, &sz);
  if (fl & (_O_WRONLY | _O_RDWR | _O_CREAT | _O_TRUNC)) { errno = EACCES; return -1; }
  if (!k) { errno = ENOENT; return -1; }
  if (k == 2) { errno = EACCES; return -1; }
  if (dir_only(p)) { SetLastError(ERROR_DIRECTORY); errno = ENOTDIR; return -1; }
  HANDLE h = mem ? mem_open(key, sz, !(fl & _O_NOINHERIT)) : INVALID_HANDLE_VALUE;
  if (h == INVALID_HANDLE_VALUE) h = extract(key, sz);
  if (h == INVALID_HANDLE_VALUE) { errno = EIO; return -1; }
  int fd = _open_osfhandle((intptr_t)h, fl & (_O_TEXT | _O_RDONLY | _O_APPEND));
  if (fd == -1) CloseHandle(h);
  return fd;
}
extern int (*__real___imp__wopen)(const wchar_t *, int, ...);
static int my_wopen(const wchar_t *p, int fl, ...) {
  va_list a; va_start(a, fl); int pm = va_arg(a, int); va_end(a);
  return do_wopen(p, fl, pm, __real___imp__wopen, 1);
}
int (*__wrap___imp__wopen)(const wchar_t *, int, ...) = my_wopen;
int __wrap__wopen(const wchar_t *p, int fl, ...) {
  va_list a; va_start(a, fl); int pm = va_arg(a, int); va_end(a);
  return do_wopen(p, fl, pm, __real___imp__wopen, 1);
}
/* OpenSSL reads the CA bundle with this, and the CRT calling CreateFileW inside its DLL is out of reach. Its
   FILE reads happen in the CRT's DLL too, so this one gets a real file. */
extern FILE *(*__real___imp__wfopen)(const wchar_t *, const wchar_t *);
static FILE *my_wfopen(const wchar_t *p, const wchar_t *m) {
  char key[MAX];
  if (!virt(p, key)) return __real___imp__wfopen(p, m);
  int fd = do_wopen(p, wcspbrk(m, L"wa+") ? _O_WRONLY : _O_RDONLY | _O_BINARY, 0, __real___imp__wopen, 0);
  return fd < 0 ? NULL : _wfdopen(fd, m);
}
FILE *(*__wrap___imp__wfopen)(const wchar_t *, const wchar_t *) = my_wfopen;

/* The CRT calls on a descriptor that reach the handle inside its DLL, where the wraps above can't see them. Each
   wraps both spellings where the thunk's import is wrapped too, calling the real import so as not to come back. */
#define CRT(ret, name, args, call) \
  extern ret (*__real___imp_##name) args; \
  static ret my_##name args; \
  ret (*__wrap___imp_##name) args = my_##name; \
  ret __wrap_##name args { return my_##name call; } \
  static ret my_##name args
static M *mem_fd(int fd) { return mem_of((HANDLE)_get_osfhandle(fd)); }
/* Before the CRT closes the handle itself, so its value can't come back while it's still listed. */
CRT(int, _close, (int fd), (fd)) {
  M *m = mem_take((HANDLE)_get_osfhandle(fd));
  if (m) mem_unref(m);
  return __real___imp__close(fd);
}
CRT(long long, _lseeki64, (int fd, long long off, int how), (fd, off, how)) {
  M *m = mem_fd(fd); long long np;
  if (!m) return __real___imp__lseeki64(fd, off, how);
  if (how < 0 || how > 2) { errno = EINVAL; return -1; }
  if (!mem_seek(m, off, (DWORD)how, &np)) { errno = EINVAL; return -1; }
  return np;
}
/* Text mode as the CRT does it: CR LF reads as LF, and ^Z ends the file. */
CRT(int, _read, (int fd, void *buf, unsigned n), (fd, buf, n)) {
  M *m = mem_fd(fd);
  if (!m) return __real___imp__read(fd, buf, n);
  if ((int)n < 0) { errno = EINVAL; return -1; }
  int was = _setmode(fd, _O_BINARY);
  if (was != -1 && was != _O_BINARY) _setmode(fd, was);
  if (was == -1 || was == _O_BINARY) return (int)mem_read(m, buf, n, 0);
  char *o = buf; unsigned got = 0;
  AcquireSRWLockExclusive(&m->mu);
  while (got < n && m->pos < m->size) {
    char c = m->data[m->pos];
    if (c == 0x1A) break;
    if (c == '\r' && m->pos + 1 < m->size && m->data[m->pos + 1] == '\n') { o[got++] = '\n'; m->pos += 2; continue; }
    o[got++] = c; m->pos++;
  }
  ReleaseSRWLockExclusive(&m->mu);
  return (int)got;
}
static __time64_t unix_of(FILETIME f) { return (__time64_t)((((unsigned long long)f.dwHighDateTime << 32 | f.dwLowDateTime) - 116444736000000000ull) / 10000000); }
/* The CRT's fstat asks the placeholder, the executable, so its answer becomes the packed file's. */
extern int __real_fstat64(int, struct _stat64 *);
int __wrap_fstat64(int fd, struct _stat64 *st) {
  int r = __real_fstat64(fd, st); M *m;
  if (r || !(m = mem_fd(fd))) return r;
  st->st_size = m->size;
  st->st_mode = _S_IFREG | _S_IREAD | (_S_IREAD >> 3) | (_S_IREAD >> 6);
  st->st_nlink = 1;
  st->st_atime = st->st_mtime = st->st_ctime = unix_of(koh_vfs_ft);
  return 0;
}
extern int __real_eof(int);
int __wrap_eof(int fd) {
  M *m = mem_fd(fd);
  if (!m) return __real_eof(fd);
  AcquireSRWLockShared(&m->mu); int r = m->pos >= m->size; ReleaseSRWLockShared(&m->mu);
  return r;
}
/* The CRT duplicates the handle inside its DLL, so the copy is listed here after. */
extern int __real_dup(int);
int __wrap_dup(int fd) {
  M *m = mem_fd(fd); int r = __real_dup(fd);
  if (r >= 0 && m) mem_put((HANDLE)_get_osfhandle(r), m);
  return r;
}
extern int __real_dup2(int, int);
int __wrap_dup2(int a, int b) {
  M *m = mem_fd(a), *old = a == b ? 0 : mem_take((HANDLE)_get_osfhandle(b));
  HANDLE was = old ? (HANDLE)_get_osfhandle(b) : 0;
  int r = __real_dup2(a, b);
  if (r < 0 && old) mem_put(was, old);
  if (old) mem_unref(old);
  if (r >= 0 && m && a != b) mem_put((HANDLE)_get_osfhandle(b), m);
  return r;
}
