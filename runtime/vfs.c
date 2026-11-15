/* Read-only filesystem view of the code db, at libc level, for Linux and macOS. It catches every
   open/stat/opendir/fopen in Ruby, extensions and OpenSSL, with no Ruby patching: on Linux, a static link
   with --wrap; on macOS, by defining the libc symbols here and finding the real ones with dlsym.
   These run without the GVL, so they use only sqlite and libc.

   WRAP(ret, name, params) { ... } replaces a libc function, with __real_name as the original.
   Windows has its own, in platform/windows/vfs.c. */
#define _GNU_SOURCE
#include <sqlite3.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <zlib.h>
#ifndef __APPLE__
#include <sys/vfs.h>
#include <sys/sysmacros.h>
#endif
#ifdef __APPLE__
#include <dlfcn.h>
#include <sys/attr.h>
#include <sys/vnode.h>
#include <sys/mount.h>
#define REAL(ret, name, params) static ret (*__real_##name) params;
#define WRAP(ret, name, params) REAL(ret, name, params) ret k_##name params __asm__("_" #name); ret k_##name params
/* For what the headers call name$INODE64 on x86-64, where plain name is the old struct layout. The same on arm64. */
#define WRAP_I(ret, name, params) REAL(ret, name, params) ret k_##name params __asm__("_" #name __DARWIN_SUF_64_BIT_INO_T); ret k_##name params
#define SELF(name) k_##name
#else
#define REAL(ret, name, params) ret __real_##name params;
#define WRAP(ret, name, params) REAL(ret, name, params) ret __wrap_##name params
#define WRAP_I WRAP
#define SELF(name) __wrap_##name
#endif
#define KOH_DEV 0x6b6f68   /* st_dev of every packed file */
#define ROOT "/__koh__"
#define KOH_DB_FORMAT 1                                 /* lib/kohakutou/packer.rb writes this */
extern sqlite3 *koh_vfs_db;
extern time_t koh_vfs_mtime;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
/* The virtual cwd, non-empty while cwd is in the db. Lookups copy it under cwdmu, and vcwd_on lets one
   that starts outside the db, or with the cwd outside it, skip the lock. */
static char vcwd[PATH_MAX]; static int vcwd_on;
static pthread_mutex_t cwdmu = PTHREAD_MUTEX_INITIALIZER;
static int cwd_get(char *out) {                         /* 1 and a copy while cwd is virtual */
  if (!__atomic_load_n(&vcwd_on, __ATOMIC_ACQUIRE)) return 0;
  pthread_mutex_lock(&cwdmu);
  int r = vcwd[0] != 0; if (r) strcpy(out, vcwd);
  pthread_mutex_unlock(&cwdmu);
  return r;
}
static void cwd_set(const char *key) {                  /* 0 for a real cwd */
  pthread_mutex_lock(&cwdmu);
  if (key) snprintf(vcwd, sizeof vcwd, key[0] ? ROOT "/%s" : ROOT, key); else vcwd[0] = 0;
  __atomic_store_n(&vcwd_on, key != 0, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&cwdmu);
}
REAL(int, chdir, (const char *))
/* Into the db, the real cwd goes to "/", so a child process or a call this file doesn't wrap sees no
   directory but that, rather than whichever was the cwd before. */
static void vchdir(const char *key) { __real_chdir("/"); cwd_set(key); }
REAL(int, open, (const char *, int, ...))
REAL(int, close, (int))
REAL(int, unlink, (const char *))
REAL(int, fchmod, (int, mode_t))
REAL(int, futimens, (int, const struct timespec *))
/* A directory opened by descriptor is a descriptor of the real "/". The kernel then gets fstat, dup and
   read (EISDIR) right with nothing here involved, and this table says which packed directory each one
   stands for. The device and inode catch an entry left behind by a close that didn't come through here. */
typedef struct { char *key; dev_t dev; ino_t ino; } VF;
static VF *vf; static int vf_cap, vf_live;
static void vf_drop(int fd) {                           /* with mu held */
  free(vf[fd].key); vf[fd].key = 0;
  __atomic_sub_fetch(&vf_live, 1, __ATOMIC_RELEASE);
}
static int vf_add(int fd, const char *key) {
  struct stat s; char *k = strdup(key);
  if (!k || fstat(fd, &s)) { free(k); return -1; }
  pthread_mutex_lock(&mu);
  if (fd >= vf_cap) {
    int n = vf_cap ? vf_cap : 64; while (n <= fd) n *= 2;
    VF *g = realloc(vf, n * sizeof *g);
    if (!g) { pthread_mutex_unlock(&mu); free(k); return -1; }
    memset(g + vf_cap, 0, (n - vf_cap) * sizeof *g); vf = g; vf_cap = n;
  }
  if (vf[fd].key) vf_drop(fd);
  vf[fd].key = k; vf[fd].dev = s.st_dev; vf[fd].ino = s.st_ino;
  __atomic_add_fetch(&vf_live, 1, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&mu);
  return 0;
}
/* 1 if fd stands for a packed directory, and copies its key. With none open, costs no lock. */
static int vf_get(int fd, char *key) {
  int r = 0; struct stat s;
  if (fd < 0 || !__atomic_load_n(&vf_live, __ATOMIC_ACQUIRE)) return 0;
  pthread_mutex_lock(&mu);
  if (fd < vf_cap && vf[fd].key) {
    if (!fstat(fd, &s) && s.st_dev == vf[fd].dev && s.st_ino == vf[fd].ino) { strcpy(key, vf[fd].key); r = 1; }
    else vf_drop(fd);
  }
  pthread_mutex_unlock(&mu);
  return r;
}
static void vf_del(int fd) {
  if (fd < 0 || !__atomic_load_n(&vf_live, __ATOMIC_ACQUIRE)) return;
  pthread_mutex_lock(&mu);
  if (fd < vf_cap && vf[fd].key) vf_drop(fd);
  pthread_mutex_unlock(&mu);
}

static int norm(const char *in, char *out) {            /* canonical key, no leading slash */
  char t[PATH_MAX * 2]; size_t o = 0;
  if (snprintf(t, sizeof t, "%s", in) >= (int)sizeof t) return 0;
  char *sv, *s = strtok_r(t, "/", &sv);
  out[0] = 0;
  while (s) {
    if (!strcmp(s, "..")) { while (o > 0 && out[--o] != '/'); out[o] = 0; }
    else if (strcmp(s, ".")) {
      if (o + strlen(s) + 2 >= PATH_MAX) return 0;
      if (o) out[o++] = '/';
      strcpy(out + o, s); o += strlen(s);
    }
    s = strtok_r(0, "/", &sv);
  }
  return 1;
}
static int virt(const char *p, char *key) {             /* 1 if p lives in the db; key is db path */
  char a[PATH_MAX * 2], n[PATH_MAX], c[PATH_MAX];
  if (!koh_vfs_db || !p) return 0;
  if (p[0] == '/') {
    if (!strstr(p, ROOT + 1)) return 0;                 /* most paths are real; ".." can't make the name up */
    snprintf(a, sizeof a, "%s", p);
  }
  else if (cwd_get(c)) snprintf(a, sizeof a, "%s/%s", c, p);
  else return 0;
  if (!norm(a, n)) return 0;
  size_t r = sizeof ROOT - 2;                           /* the root without its slash */
  if (strncmp(n, ROOT + 1, r) || (n[r] && n[r] != '/')) return 0;
  strcpy(key, n[r] ? n + r + 1 : "");
  return 1;
}
static int virt_at(int dfd, const char *p, char *key) {
  if (p && p[0] != '/' && dfd >= 0) {                   /* relative to dfd, whatever the cwd is */
    char d[PATH_MAX], a[PATH_MAX * 2];
    if (!vf_get(dfd, d)) return 0;
    snprintf(a, sizeof a, ROOT "/%s/%s", d, p);
    return virt(a, key);
  }
  return virt(p, key);
}
/* Immutable index of every file and directory, built once before Ruby starts; lookups need no SQL or lock. */
typedef struct { char *p; long long size; int k; } E;
static E *tab; static size_t tmask;
static size_t hsh(const char *s) { size_t h = 5381; while (*s) h = h * 33 + (unsigned char)*s++; return h; }
static E *slot(const char *k) { size_t i = hsh(k) & tmask; while (tab[i].p && strcmp(tab[i].p, k)) i = (i + 1) & tmask; return &tab[i]; }
static void oom(void) { fprintf(stderr, "kohakutou: out of memory indexing the packed code\n"); _exit(70); }
static void unreadable(void) { fprintf(stderr, "kohakutou: the packed database is unreadable: %s\n", sqlite3_errmsg(koh_vfs_db)); _exit(70); }
void koh_vfs_index(void) {
  sqlite3_stmt *q; size_t n = 0, cap = 64; int format = -1;
  if (sqlite3_prepare_v2(koh_vfs_db, "pragma user_version", -1, &q, 0) != SQLITE_OK) unreadable();
  if (sqlite3_step(q) == SQLITE_ROW) format = sqlite3_column_int(q, 0);
  sqlite3_finalize(q);
  if (format < 0) unreadable();
  if (format != KOH_DB_FORMAT) { fprintf(stderr, "kohakutou: the packed code is format %d, but this runtime reads format %d. Pack the app again with this version.\n", format, KOH_DB_FORMAT); _exit(70); }
  if (sqlite3_prepare_v2(koh_vfs_db, "select count(*) from files", -1, &q, 0) != SQLITE_OK) unreadable();
  sqlite3_step(q); n = sqlite3_column_int64(q, 0); sqlite3_finalize(q);
  while (cap < n * 4) cap *= 2;
  if (!(tab = calloc(cap, sizeof(E)))) oom();
  tmask = cap - 1;
  if (sqlite3_prepare_v2(koh_vfs_db, "select path, size from files", -1, &q, 0) != SQLITE_OK) unreadable();
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *p = (const char *)sqlite3_column_text(q, 0); E *e = slot(p);
    if (!(e->p = strdup(p))) oom();
    e->k = 1; e->size = sqlite3_column_int64(q, 1);
    char d[PATH_MAX]; snprintf(d, sizeof d, "%s", p);
    for (char *s = strrchr(d, '/'); s; s = strrchr(d, '/')) {
      *s = 0; E *x = slot(d);
      if (x->p) break;
      if (!(x->p = strdup(d))) oom();
      x->k = 2;
    }
  }
  sqlite3_finalize(q);
}
/* 0 none, 1 file, 2 dir */
static int kind(const char *key, long long *size) {
  if (!key[0]) return 2;
  E *e = slot(key);
  if (!e->p) return 0;
  if (size) *size = e->size;
  return e->k;
}
int koh_vfs_has(const char *key) { return kind(key, 0) != 0; }
/* An open packed file is a copy in anonymous memory. A sandbox may refuse memfd_create (seccomp,
   vm.memfd_noexec), so an unlinked temporary file does the same job. */
static void no_anon_fd(const char *dir) {
  static int said; int e = errno;
  if (!said++) dprintf(2, "kohakutou: can't open packed files: %s isn't writable. Set TMPDIR to a directory that is.\n", dir);
  errno = e;
}
static int anon_fd(int cloexec) {
  int fd;
#ifndef __APPLE__
  if ((fd = memfd_create("koh", cloexec ? MFD_CLOEXEC : 0)) >= 0) return fd;
#endif
  char t[PATH_MAX]; const char *d = getenv("TMPDIR"); d = d && *d ? d : "/tmp";
  snprintf(t, sizeof t, "%s/koh.XXXXXX", d);
  if ((fd = mkostemp(t, cloexec ? O_CLOEXEC : 0)) >= 0) __real_unlink(t); else no_anon_fd(d);
  return fd;
}
static void trace(const char *key, int k) {             /* KOH_TRACE: each packed file touched */
  static int tr = -1;
  if (tr < 0) tr = !!getenv("KOH_TRACE");
  if (tr && k == 1) dprintf(2, "VFSOPEN %s\n", key);
}
static int vopen(const char *key, int flags) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = ENOENT; return -1; }
  trace(key, k);
  if ((flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC))) { errno = EROFS; return -1; }
  if (k == 1 && (flags & O_DIRECTORY)) { errno = ENOTDIR; return -1; }
  if (k == 2) {
    int d = __real_open("/", O_RDONLY | O_DIRECTORY | (flags & O_CLOEXEC));
    if (d >= 0 && vf_add(d, key)) { __real_close(d); errno = ENOMEM; return -1; }
    return d;
  }
  int fd = anon_fd(flags & O_CLOEXEC);
  if (fd < 0) return -1;
  /* Only the lookup and a copy of the stored bytes hold the lock; inflating and writing don't. */
  static sqlite3_stmt *q; int err = EIO, ok = 0; char *c = 0; long n = 0;
  pthread_mutex_lock(&mu);
  if (!q) sqlite3_prepare_v2(koh_vfs_db, "select contents from files where path=?", -1, &q, 0);
  sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
  if (sqlite3_step(q) == SQLITE_ROW) {
    n = sqlite3_column_bytes(q, 0);
    if ((c = malloc(n ? n : 1))) { memcpy(c, sqlite3_column_blob(q, 0), n); ok = 1; } else err = ENOMEM;
  }
  sqlite3_reset(q);
  pthread_mutex_unlock(&mu);
  const char *b = c; char *u = 0;
  if (ok && n != sz) {                                  /* stored compressed */
    uLongf ul = sz; u = malloc(sz ? sz : 1);
    if (u && uncompress((Bytef *)u, &ul, (const Bytef *)c, n) == Z_OK && (long long)ul == sz) { b = u; n = sz; }
    else { ok = 0; if (!u) err = ENOMEM; }
  }
  while (ok && n > 0) {
    ssize_t w = write(fd, b, n);
    if (w > 0) { b += w; n -= w; }
    else if (w < 0 && errno == EINTR) continue;
    else { err = w < 0 ? errno : EIO; ok = 0; }
  }
  free(u); free(c);
  if (!ok) { __real_close(fd); errno = err; return -1; }  /* a damaged file must not read as an empty one */
  /* So that fstat through the descriptor agrees with stat of the path. */
  struct timespec ts[2] = { { koh_vfs_mtime, 0 }, { koh_vfs_mtime, 0 } };
  __real_futimens(fd, ts); __real_fchmod(fd, 0444);
  lseek(fd, 0, SEEK_SET);
  return fd;
}
static int vstat(const char *key, struct stat *st) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = ENOENT; return -1; }
  trace(key, k);
  memset(st, 0, sizeof *st);
  st->st_mode = k == 2 ? (S_IFDIR | 0555) : (S_IFREG | 0444);
  st->st_nlink = 1; st->st_size = sz; st->st_blksize = 4096; st->st_blocks = (sz + 511) / 512;
  st->st_mtime = st->st_ctime = st->st_atime = koh_vfs_mtime;
  st->st_uid = getuid(); st->st_gid = getgid();
  st->st_ino = hsh(key); st->st_dev = KOH_DEV;
  return 0;
}
/* A fork while another thread holds mu would leave the child's copy locked forever. */
static void fk_lock(void) { pthread_mutex_lock(&mu); }
static void fk_unlock(void) { pthread_mutex_unlock(&mu); }
__attribute__((constructor)) static void vfs_init(void) { pthread_atfork(fk_lock, fk_unlock, fk_unlock); }
#define K char key[PATH_MAX]
WRAP(int, open, (const char *p, int fl, ...)) {
  va_list a; va_start(a, fl); int m = (fl & O_CREAT) ? va_arg(a, int) : 0; va_end(a);
  K; return virt(p, key) ? vopen(key, fl) : __real_open(p, fl, m);
}
WRAP(int, openat, (int d, const char *p, int fl, ...)) {
  va_list a; va_start(a, fl); int m = (fl & O_CREAT) ? va_arg(a, int) : 0; va_end(a);
  K; return virt_at(d, p, key) ? vopen(key, fl) : __real_openat(d, p, fl, m);
}
WRAP(int, close, (int fd)) { vf_del(fd); return __real_close(fd); }
#if defined(__APPLE__) && defined(__x86_64__)
/* Rust's std closes through this on Intel Macs, so a file it opened would stay in our table. */
static int (*__real_close_nocancel)(int);
int k_close_nocancel(int fd) __asm__("_close$NOCANCEL");
int k_close_nocancel(int fd) { vf_del(fd); return __real_close_nocancel(fd); }
#endif
WRAP_I(int, stat, (const char *p, struct stat *s)) { K; return virt(p, key) ? vstat(key, s) : __real_stat(p, s); }
WRAP_I(int, lstat, (const char *p, struct stat *s)) { K; return virt(p, key) ? vstat(key, s) : __real_lstat(p, s); }
WRAP_I(int, fstatat, (int d, const char *p, struct stat *s, int f)) { K; return virt_at(d, p, key) ? vstat(key, s) : __real_fstatat(d, p, s, f); }
static int vaccess(const char *key, int m) {
  int k = kind(key, 0);
  if (!k) { errno = ENOENT; return -1; }
  if (m & W_OK) { errno = EROFS; return -1; }
  if ((m & X_OK) && k == 1) { errno = EACCES; return -1; }  /* as stat's 0444 says: a packed file can't run */
  return 0;
}
WRAP(int, access, (const char *p, int m)) { K; return virt(p, key) ? vaccess(key, m) : __real_access(p, m); }
WRAP(int, faccessat, (int d, const char *p, int m, int f)) { K; return virt_at(d, p, key) ? vaccess(key, m) : __real_faccessat(d, p, m, f); }
WRAP(FILE *, fopen, (const char *p, const char *m)) {
  K; if (!virt(p, key)) return __real_fopen(p, m);
  if (strpbrk(m, "wa+")) { errno = EROFS; return 0; }
  int fd = vopen(key, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return 0;
  vf_del(fd);                                           /* fclose won't come through our close */
  FILE *f = fdopen(fd, m);
  if (!f) { int e = errno; __real_close(fd); errno = e; }
  return f;
}
#ifdef __APPLE__                                        /* what the headers call realpath there */
REAL(char *, realpath, (const char *, char *))
char *k_realpath(const char *p, char *out) __asm__("_realpath$DARWIN_EXTSN");
char *k_realpath(const char *p, char *out) {
#else
WRAP(char *, realpath, (const char *p, char *out)) {
#endif
  K; if (!virt(p, key)) return __real_realpath(p, out);
  if (!kind(key, 0)) { errno = ENOENT; return 0; }
  if (!out && !(out = malloc(PATH_MAX))) { errno = ENOMEM; return 0; }
  snprintf(out, PATH_MAX, key[0] ? ROOT "/%s" : ROOT, key);
  return out;
}
WRAP(ssize_t, readlink, (const char *p, char *b, size_t n)) {
  K; if (!virt(p, key)) return __real_readlink(p, b, n);
  errno = kind(key, 0) ? EINVAL : ENOENT; return -1;
}
WRAP(int, chdir, (const char *p)) {
  K; if (!virt(p, key)) {
    char a[PATH_MAX * 2], n[PATH_MAX + 1] = "/"; int r;
    char c[PATH_MAX];
    if (p[0] != '/' && cwd_get(c) && snprintf(a, sizeof a, "%s/%s", c, p) < (int)sizeof a && norm(a, n + 1)) r = __real_chdir(n);
    else r = __real_chdir(p);
    if (!r) cwd_set(0);
    return r;
  }
  int k = kind(key, 0);
  if (k != 2) { errno = k ? ENOTDIR : ENOENT; return -1; }
  vchdir(key);
  return 0;
}
WRAP(char *, getcwd, (char *b, size_t n)) {
  char c[PATH_MAX];
  if (!cwd_get(c)) return __real_getcwd(b, n);
  if (!b) return strdup(c);
  if (strlen(c) >= n) { errno = ERANGE; return 0; }
  return strcpy(b, c);
}
/* Directories: a fake DIR*, told from a real one by a magic number at its start. A real DIR starts
   with its fd, so nothing limits how many are open and telling them apart needs no lock or registry. */
#define VD_MAGIC 0x4b4f48564449522aULL
typedef struct { uint64_t magic; char **names; int n, i, fd; char *dir; struct dirent e; } VD;
static int isvd(void *d) { return d && ((VD *)d)->magic == VD_MAGIC; }
/* Each name starts with its d_type, so readdir answers without a stat per entry. */
static int vd_push(VD *v, int *cap, int type, const char *name, size_t l) {
  if (v->n == *cap) {
    char **g = realloc(v->names, (*cap * 2) * sizeof(char *));
    if (!g) return -1;
    v->names = g; *cap *= 2;
  }
  char *e = malloc(l + 2);
  if (!e) return -1;
  e[0] = (char)type; memcpy(e + 1, name, l); e[l + 1] = 0;
  v->names[v->n++] = e;
  return 0;
}
/* The inode stat gives the entry name in directory dir, so the two agree. */
static ino_t ino_in(const char *dir, const char *name) {
  char p[PATH_MAX + NAME_MAX + 2]; const char *s;
  if (!strcmp(name, ".")) return hsh(dir);
  if (!strcmp(name, "..")) { s = strrchr(dir, '/'); snprintf(p, sizeof p, "%.*s", s ? (int)(s - dir) : 0, dir); return hsh(p); }
  snprintf(p, sizeof p, "%s%s%s", dir, dir[0] ? "/" : "", name);
  return hsh(p);
}
static void vd_free(VD *v) {
  for (int i = 0; i < v->n; i++) free(v->names[i]);
  free(v->names); free(v->dir); free(v);
}
static VD *mkvd(const char *key, int fd) {
  VD *v = calloc(1, sizeof *v); int cap = 16, bad = 0; char last[NAME_MAX + 1] = "";
  if (!v || !(v->names = malloc(cap * sizeof(char *))) || !(v->dir = strdup(key))) { if (v) free(v->names); free(v); errno = ENOMEM; return 0; }
  v->magic = VD_MAGIC; v->fd = fd;
  if (vd_push(v, &cap, DT_DIR, ".", 1) || vd_push(v, &cap, DT_DIR, "..", 2)) { vd_free(v); errno = ENOMEM; return 0; }
  char lo[PATH_MAX + 2] = "", hi[PATH_MAX + 2] = "\xff";
  if (key[0]) { snprintf(lo, sizeof lo, "%s/", key); snprintf(hi, sizeof hi, "%s0", key); }
  sqlite3_stmt *q; size_t pl = strlen(lo);
  pthread_mutex_lock(&mu);
  sqlite3_prepare_v2(koh_vfs_db, "select path from files where path>?1 and path<?2 order by path", -1, &q, 0);
  sqlite3_bind_text(q, 1, lo, -1, SQLITE_TRANSIENT); sqlite3_bind_text(q, 2, hi, -1, SQLITE_TRANSIENT);
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *s = (const char *)sqlite3_column_text(q, 0) + pl, *e = strchr(s, '/');
    size_t l = e ? (size_t)(e - s) : strlen(s);
    if (l == 0 || l > NAME_MAX || (strlen(last) == l && !strncmp(last, s, l))) continue;
    memcpy(last, s, l); last[l] = 0;
    if (vd_push(v, &cap, e ? DT_DIR : DT_REG, last, l)) { bad = 1; break; }
  }
  sqlite3_finalize(q);
  pthread_mutex_unlock(&mu);
  if (bad) { vd_free(v); errno = ENOMEM; return 0; }
  return v;
}
WRAP_I(DIR *, opendir, (const char *p)) {
  K; if (!virt(p, key)) return __real_opendir(p);
  int k = kind(key, 0);
  if (k != 2) { errno = k ? ENOTDIR : ENOENT; return 0; }
  int fd = vopen(key, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (fd < 0) return 0;
  VD *v = mkvd(key, fd);
  if (!v) { int e = errno; SELF(close)(fd); errno = e; }
  return (DIR *)v;
}
WRAP_I(DIR *, fdopendir, (int fd)) {
  K; return vf_get(fd, key) ? (DIR *)mkvd(key, fd) : __real_fdopendir(fd);
}
WRAP_I(struct dirent *, readdir, (DIR *d)) {
  if (!isvd(d)) return __real_readdir(d);
  VD *v = (VD *)d;
  if (v->i >= v->n) return 0;
  memset(&v->e, 0, sizeof v->e);
  const char *e = v->names[v->i++];
  v->e.d_ino = ino_in(v->dir, e + 1); v->e.d_type = (unsigned char)e[0];
  int len = snprintf(v->e.d_name, sizeof v->e.d_name, "%s", e + 1);
#ifdef __APPLE__
  v->e.d_namlen = len;
#else
  (void)len;
#endif
  return &v->e;
}
WRAP(int, closedir, (DIR *d)) {
  if (!isvd(d)) return __real_closedir(d);
  VD *v = (VD *)d; v->magic = 0;
  if (v->fd >= 0) SELF(close)(v->fd);
  vd_free(v); return 0;
}
WRAP_I(void, rewinddir, (DIR *d)) { if (isvd(d)) ((VD *)d)->i = 0; else __real_rewinddir(d); }
WRAP_I(long, telldir, (DIR *d)) { if (isvd(d)) return (long)((VD *)d)->i; return __real_telldir(d); }
WRAP_I(void, seekdir, (DIR *d, long loc)) { if (isvd(d)) { VD *v = (VD *)d; if (loc >= 0 && (size_t)loc <= v->n) v->i = (size_t)loc; } else __real_seekdir(d, loc); }
WRAP_I(int, readdir_r, (DIR *d, struct dirent *entry, struct dirent **result)) {
  if (!isvd(d)) return __real_readdir_r(d, entry, result);
  struct dirent *r = SELF(readdir)(d);
  if (!r) { if (result) *result = 0; return 0; }
  if (entry) *entry = *r;
  if (result) *result = entry;
  return 0;
}
WRAP(int, dirfd, (DIR *d)) { return isvd(d) ? ((VD *)d)->fd : __real_dirfd(d); }

#ifndef __APPLE__
WRAP(int, statx, (int d, const char *p, int f, unsigned m, struct statx *x)) {
  K; struct stat s;
  if (!virt_at(d, p, key)) return __real_statx(d, p, f, m, x);
  if (vstat(key, &s)) return -1;
  memset(x, 0, sizeof *x);
  x->stx_mask = STATX_BASIC_STATS; x->stx_mode = s.st_mode; x->stx_nlink = s.st_nlink;
  x->stx_size = s.st_size; x->stx_blksize = s.st_blksize; x->stx_blocks = s.st_blocks;
  x->stx_uid = s.st_uid; x->stx_gid = s.st_gid; x->stx_ino = s.st_ino;
  x->stx_dev_major = major(s.st_dev); x->stx_dev_minor = minor(s.st_dev);
  x->stx_mtime.tv_sec = x->stx_ctime.tv_sec = x->stx_atime.tv_sec = s.st_mtime;
  return 0;
}
WRAP(int, eaccess, (const char *p, int m)) { K; return virt(p, key) ? vaccess(key, m) : __real_eaccess(p, m); }
#endif

/* What a read-only filesystem says to anything that would change it. These have to be refused rather than
   passed on, and not only for the error code: a packed directory's descriptor is really one of "/", so
   fchmod on it would reach the real root. */
static int ro(const char *key) { errno = kind(key, 0) ? EROFS : ENOENT; return -1; }
static int ro_new(const char *key) { errno = kind(key, 0) ? EEXIST : EROFS; return -1; }
static int ro_dest(void) { errno = EROFS; return -1; }

WRAP(int, mkdir, (const char *p, mode_t m)) { K; return virt(p, key) ? ro_new(key) : __real_mkdir(p, m); }
WRAP(int, mkdirat, (int d, const char *p, mode_t m)) { K; return virt_at(d, p, key) ? ro_new(key) : __real_mkdirat(d, p, m); }
WRAP(int, mkfifo, (const char *p, mode_t m)) { K; return virt(p, key) ? ro_new(key) : __real_mkfifo(p, m); }
WRAP(int, rmdir, (const char *p)) { K; return virt(p, key) ? ro(key) : __real_rmdir(p); }
WRAP(int, unlink, (const char *p)) { K; return virt(p, key) ? ro(key) : __real_unlink(p); }
WRAP(int, unlinkat, (int d, const char *p, int f)) { K; return virt_at(d, p, key) ? ro(key) : __real_unlinkat(d, p, f); }
WRAP(int, rename, (const char *a, const char *b)) {
  K; if (virt(a, key)) return ro(key);
  return virt(b, key) ? ro_dest() : __real_rename(a, b);
}
WRAP(int, renameat, (int da, const char *a, int db, const char *b)) {
  K; if (virt_at(da, a, key)) return ro(key);
  return virt_at(db, b, key) ? ro_dest() : __real_renameat(da, a, db, b);
}
WRAP(int, link, (const char *a, const char *b)) {
  K; if (virt(b, key)) return ro_new(key);
  return virt(a, key) ? ro_dest() : __real_link(a, b);
}
WRAP(int, linkat, (int da, const char *a, int db, const char *b, int f)) {
  K; if (virt_at(db, b, key)) return ro_new(key);
  return virt_at(da, a, key) ? ro_dest() : __real_linkat(da, a, db, b, f);
}
WRAP(int, symlink, (const char *t, const char *p)) { K; return virt(p, key) ? ro_new(key) : __real_symlink(t, p); }
WRAP(int, symlinkat, (const char *t, int d, const char *p)) { K; return virt_at(d, p, key) ? ro_new(key) : __real_symlinkat(t, d, p); }
WRAP(int, chmod, (const char *p, mode_t m)) { K; return virt(p, key) ? ro(key) : __real_chmod(p, m); }
WRAP(int, fchmodat, (int d, const char *p, mode_t m, int f)) { K; return virt_at(d, p, key) ? ro(key) : __real_fchmodat(d, p, m, f); }
WRAP(int, chown, (const char *p, uid_t u, gid_t g)) { K; return virt(p, key) ? ro(key) : __real_chown(p, u, g); }
WRAP(int, lchown, (const char *p, uid_t u, gid_t g)) { K; return virt(p, key) ? ro(key) : __real_lchown(p, u, g); }
WRAP(int, fchownat, (int d, const char *p, uid_t u, gid_t g, int f)) { K; return virt_at(d, p, key) ? ro(key) : __real_fchownat(d, p, u, g, f); }
WRAP(int, truncate, (const char *p, off_t n)) { K; return virt(p, key) ? ro(key) : __real_truncate(p, n); }
WRAP(int, utimensat, (int d, const char *p, const struct timespec *t, int f)) {
  K; if (p ? virt_at(d, p, key) : vf_get(d, key)) return ro(key);
  return __real_utimensat(d, p, t, f);
}
/* These take a descriptor, and a packed directory's descriptor is one of the real "/". */
WRAP(int, fchmod, (int fd, mode_t m)) { K; return vf_get(fd, key) ? ro(key) : __real_fchmod(fd, m); }
WRAP(int, fchown, (int fd, uid_t u, gid_t g)) { K; return vf_get(fd, key) ? ro(key) : __real_fchown(fd, u, g); }
WRAP(int, futimens, (int fd, const struct timespec *t)) { K; return vf_get(fd, key) ? ro(key) : __real_futimens(fd, t); }
WRAP(int, fchdir, (int fd)) {
  K; if (vf_get(fd, key)) { vchdir(key); return 0; }
  int r = __real_fchdir(fd);
  if (!r) cwd_set(0);
  return r;
}

/* A packed file has no mode to run with, and stat says so. */
static int noexec(const char *key) { errno = kind(key, 0) ? EACCES : ENOENT; return -1; }
WRAP(int, execve, (const char *p, char *const a[], char *const e[])) { K; return virt(p, key) ? noexec(key) : __real_execve(p, a, e); }
WRAP(int, posix_spawn, (pid_t *pid, const char *p, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at, char *const a[], char *const e[])) {
  K; if (virt(p, key)) { noexec(key); return errno; }
  return __real_posix_spawn(pid, p, fa, at, a, e);
}
WRAP(int, posix_spawnp, (pid_t *pid, const char *p, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at, char *const a[], char *const e[])) {
  K; if (strchr(p, '/') && virt(p, key)) { noexec(key); return errno; }   /* no slash: a PATH search */
  return __real_posix_spawnp(pid, p, fa, at, a, e);
}
WRAP(int, creat, (const char *p, mode_t m)) { K; return virt(p, key) ? ro_dest() : __real_creat(p, m); }
WRAP(int, utimes, (const char *p, const struct timeval *t)) { K; return virt(p, key) ? ro(key) : __real_utimes(p, t); }
WRAP(FILE *, freopen, (const char *p, const char *m, FILE *f)) {
  K; if (!p || !virt(p, key)) return __real_freopen(p, m, f);
  int fd = strpbrk(m, "wa+") ? (errno = EROFS, -1) : vopen(key, O_RDONLY | O_CLOEXEC);
  if (fd < 0) { int e = errno; fclose(f); errno = e; return 0; }   /* freopen closes the stream when it fails */
  vf_del(fd);
  char d[32]; snprintf(d, sizeof d, "/dev/fd/%d", fd);  /* the stream takes a descriptor of its own */
  FILE *r = __real_freopen(d, m, f);
  int e = errno; __real_close(fd); errno = e;
  return r;
}
/* The filesystem itself: read-only, with nothing free. */
static int vstatvfs(const char *key, struct statvfs *v) {
  if (!kind(key, 0)) { errno = ENOENT; return -1; }
  memset(v, 0, sizeof *v);
  v->f_bsize = v->f_frsize = 4096; v->f_flag = ST_RDONLY | ST_NOSUID; v->f_namemax = NAME_MAX; v->f_fsid = 0x6b6f68;
  return 0;
}
WRAP(int, statvfs, (const char *p, struct statvfs *v)) { K; return virt(p, key) ? vstatvfs(key, v) : __real_statvfs(p, v); }
WRAP(int, fstatvfs, (int fd, struct statvfs *v)) { K; return vf_get(fd, key) ? vstatvfs(key, v) : __real_fstatvfs(fd, v); }
static int vstatfs(const char *key, struct statfs *f) {
  if (!kind(key, 0)) { errno = ENOENT; return -1; }
  memset(f, 0, sizeof *f);
  f->f_bsize = 4096;
#ifdef __APPLE__
  f->f_iosize = 4096; f->f_flags = MNT_RDONLY | MNT_NOSUID;
  snprintf(f->f_fstypename, sizeof f->f_fstypename, "kohakutou");
  snprintf(f->f_mntonname, sizeof f->f_mntonname, ROOT); snprintf(f->f_mntfromname, sizeof f->f_mntfromname, "kohakutou");
#else
  f->f_type = 0x6b6f68; f->f_namelen = NAME_MAX; f->f_frsize = 4096; f->f_flags = ST_RDONLY | ST_NOSUID;
#endif
  return 0;
}
WRAP_I(int, statfs, (const char *p, struct statfs *f)) { K; return virt(p, key) ? vstatfs(key, f) : __real_statfs(p, f); }
WRAP_I(int, fstatfs, (int fd, struct statfs *f)) { K; return vf_get(fd, key) ? vstatfs(key, f) : __real_fstatfs(fd, f); }
static long vpathconf(const char *key, int n) {
  int k = kind(key, 0);
  if (!k) { errno = ENOENT; return -1; }
  switch (n) {
  case _PC_NAME_MAX: return NAME_MAX;
  case _PC_PATH_MAX: return PATH_MAX;
  case _PC_LINK_MAX: return 1;
  case _PC_PIPE_BUF: if (k != 2) { errno = EINVAL; return -1; } return PIPE_BUF;
  case _PC_NO_TRUNC: case _PC_CHOWN_RESTRICTED: return 1;
  default: errno = EINVAL; return -1;
  }
}
WRAP(long, pathconf, (const char *p, int n)) { K; return virt(p, key) ? vpathconf(key, n) : __real_pathconf(p, n); }
WRAP(long, fpathconf, (int fd, int n)) { K; return vf_get(fd, key) ? vpathconf(key, n) : __real_fpathconf(fd, n); }

#ifdef __APPLE__
/* The older names of two of these. */
FILE *k_fopen_ext(const char *p, const char *m) __asm__("_fopen$DARWIN_EXTSN");
FILE *k_fopen_ext(const char *p, const char *m) { return k_fopen(p, m); }
char *k_realpath_old(const char *p, char *o) __asm__("_realpath");
char *k_realpath_old(const char *p, char *o) { return k_realpath(p, o); }
/* dir.c asks these before globbing: filesystem type, case sensitivity, and the on-disk name. */
static int vattr(const char *key, struct attrlist *al, void *buf, size_t size) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = ENOENT; return -1; }
  trace(key, k);
  char *out = buf, *p = out + 4;
  if (al->volattr) {
    if (al->volattr != (ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES) || al->commonattr) { errno = ENOTSUP; return -1; }
    vol_capabilities_attr_t *c = (void *)p;
    memset(c, 0, sizeof *c);
    c->valid[VOL_CAPABILITIES_FORMAT] = VOL_CAP_FMT_CASE_SENSITIVE;
    c->capabilities[VOL_CAPABILITIES_FORMAT] = VOL_CAP_FMT_CASE_SENSITIVE;
    p += sizeof *c;
  } else {
    if (al->commonattr & ~(ATTR_CMN_NAME | ATTR_CMN_OBJTAG | ATTR_CMN_OBJTYPE) || al->dirattr || al->fileattr) { errno = ENOTSUP; return -1; }
    attrreference_t *ref = 0;                           /* fields follow in bit order, the name after them */
    if (al->commonattr & ATTR_CMN_NAME) { ref = (void *)p; p += sizeof *ref; }
    if (al->commonattr & ATTR_CMN_OBJTYPE) { *(fsobj_type_t *)p = k == 2 ? VDIR : VREG; p += sizeof(fsobj_type_t); }
    if (al->commonattr & ATTR_CMN_OBJTAG) { *(fsobj_tag_t *)p = VT_OTHER; p += sizeof(fsobj_tag_t); }
    if (ref) {
      const char *slash = strrchr(key, '/'), *name = slash ? slash + 1 : (*key ? key : ROOT + 1);
      size_t n = strlen(name) + 1;
      if ((size_t)(p - out) + n > size) { errno = ERANGE; return -1; }
      ref->attr_dataoffset = (int32_t)(p - (char *)ref); ref->attr_length = (uint32_t)n;
      memcpy(p, name, n); p += n;
    }
  }
  *(uint32_t *)out = (uint32_t)(p - out);
  return 0;
}
WRAP(int, getattrlist, (const char *p, void *al, void *b, size_t n, unsigned int o)) {
  K; return virt(p, key) ? vattr(key, al, b, n) : __real_getattrlist(p, al, b, n, o);
}
WRAP(int, fgetattrlist, (int fd, void *al, void *b, size_t n, unsigned int o)) {
  K; return vf_get(fd, key) ? vattr(key, al, b, n) : __real_fgetattrlist(fd, al, b, n, o);
}
/* libSystem's own scandir would call its own opendir, which this file can't reach, so it's done here over the
   wrapped ones. glob, fts and nftw are kept out of the binary by the MISSED check in platform/macos/build.sh. */
WRAP_I(int, scandir, (const char *p, struct dirent ***out, int (*sel)(const struct dirent *), int (*cmp)(const struct dirent **, const struct dirent **))) {
  K; if (!virt(p, key)) return __real_scandir(p, out, sel, cmp);
  DIR *d = k_opendir(p); if (!d) return -1;
  struct dirent *e, **l = 0; size_t n = 0, cap = 0;
  while ((e = k_readdir(d))) {
    if (sel && !sel(e)) continue;
    if (n == cap) { struct dirent **g = realloc(l, (cap = cap ? cap * 2 : 16) * sizeof *l); if (!g) goto oom; l = g; }
    if (!(l[n] = malloc(sizeof *e))) goto oom;
    memcpy(l[n++], e, sizeof *e);
  }
  k_closedir(d);
  if (cmp && n > 1) qsort(l, n, sizeof *l, (int (*)(const void *, const void *))cmp);
  *out = l; return (int)n;
oom:
  while (n) free(l[--n]);
  free(l); k_closedir(d); errno = ENOMEM; return -1;
}
__attribute__((constructor(101))) static void vfs_resolve(void) {
#define X(n) *(void **)&__real_##n = dlsym(RTLD_NEXT, #n);
#define XI(n) *(void **)&__real_##n = dlsym(RTLD_NEXT, #n __DARWIN_SUF_64_BIT_INO_T);
  XI(stat) XI(lstat) XI(fstatat) XI(opendir) XI(fdopendir) XI(readdir) XI(rewinddir) XI(telldir) XI(seekdir) XI(readdir_r) XI(statfs) XI(fstatfs) XI(scandir)
#undef XI
  X(open) X(openat) X(close) X(access) X(faccessat) X(fopen) X(readlink) X(chdir) X(getcwd)
  X(closedir) X(dirfd) X(getattrlist) X(fgetattrlist)
  X(mkdir) X(mkdirat) X(mkfifo) X(rmdir) X(unlink) X(unlinkat) X(rename) X(renameat) X(link) X(linkat) X(symlink) X(symlinkat)
  X(chmod) X(fchmodat) X(chown) X(lchown) X(fchownat) X(truncate) X(utimensat) X(fchmod) X(fchown) X(futimens) X(fchdir)
  X(execve) X(posix_spawn) X(posix_spawnp) X(creat) X(utimes) X(freopen) X(statvfs) X(fstatvfs) X(pathconf) X(fpathconf)
#undef X
  *(void **)&__real_realpath = dlsym(RTLD_NEXT, "realpath$DARWIN_EXTSN");
#ifdef __x86_64__
  *(void **)&__real_close_nocancel = dlsym(RTLD_NEXT, "close$NOCANCEL");
#endif
}
#endif
