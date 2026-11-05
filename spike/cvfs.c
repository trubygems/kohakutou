/* Read-only filesystem view of the code db, at libc level. The static link means --wrap
   catches every open/stat/opendir/fopen in Ruby, extensions and OpenSSL, with no Ruby patching.
   These run without the GVL, so they use only sqlite and libc. */
#define _GNU_SOURCE
#include <sqlite3.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#define ROOT "/__crate__"
#define RL 10
extern sqlite3 *crate_db;
extern time_t crate_mtime;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
#define MAXFD 4096
static char *vfd_key[MAXFD];
static char vcwd[PATH_MAX];   /* non-empty while cwd is virtual */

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
  char a[PATH_MAX * 2], n[PATH_MAX];
  if (!crate_db || !p) return 0;
  if (p[0] == '/') snprintf(a, sizeof a, "%s", p);
  else if (vcwd[0]) snprintf(a, sizeof a, "%s/%s", vcwd, p);
  else return 0;
  if (!norm(a, n)) return 0;
  size_t r = RL - 1;                                    /* "__crate__" */
  if (strncmp(n, ROOT + 1, r) || (n[r] && n[r] != '/')) return 0;
  strcpy(key, n[r] ? n + r + 1 : "");
  return 1;
}
static int virt_at(int dfd, const char *p, char *key) {
  if (p && p[0] != '/' && dfd >= 0 && dfd < MAXFD && vfd_key[dfd]) {
    char a[PATH_MAX * 2];
    snprintf(a, sizeof a, ROOT "/%s/%s", vfd_key[dfd], p);
    return virt(a, key);
  }
  return virt(p, key);
}
/* Immutable index of every file and directory, built once before Ruby starts; lookups need no SQL or lock. */
typedef struct { char *p; long long size; int k; } E;
static E *tab; static size_t tmask;
static size_t hsh(const char *s) { size_t h = 5381; while (*s) h = h * 33 + (unsigned char)*s++; return h; }
static E *slot(const char *k) { size_t i = hsh(k) & tmask; while (tab[i].p && strcmp(tab[i].p, k)) i = (i + 1) & tmask; return &tab[i]; }
void crate_vfs_index(void) {
  sqlite3_stmt *q; size_t n = 0, cap = 64;
  sqlite3_prepare_v2(crate_db, "select count(*) from files", -1, &q, 0); sqlite3_step(q); n = sqlite3_column_int64(q, 0); sqlite3_finalize(q);
  while (cap < n * 4) cap *= 2;
  tab = calloc(cap, sizeof(E)); tmask = cap - 1;
  sqlite3_prepare_v2(crate_db, "select path, size from files", -1, &q, 0);
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *p = (const char *)sqlite3_column_text(q, 0); E *e = slot(p);
    e->p = strdup(p); e->k = 1; e->size = sqlite3_column_int64(q, 1);
    char d[PATH_MAX]; snprintf(d, sizeof d, "%s", p);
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
  if (!key[0]) return 2;
  E *e = slot(key);
  if (!e->p) return 0;
  if (size) *size = e->size;
  return e->k;
}
static int vopen(const char *key, int flags) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = ENOENT; return -1; }
  static int tr = -1; if (tr < 0) tr = !!getenv("KOH_TRACE"); if (tr && k == 1) dprintf(2, "VFSOPEN %s\n", key);
  if ((flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC))) { errno = EROFS; return -1; }
  if (k == 1 && (flags & O_DIRECTORY)) { errno = ENOTDIR; return -1; }
  int fd = memfd_create("crate", (flags & O_CLOEXEC) ? MFD_CLOEXEC : 0);
  if (fd < 0) return -1;
  if (k == 2) { if (fd < MAXFD) vfd_key[fd] = strdup(key); return fd; }
  static sqlite3_stmt *q;
  pthread_mutex_lock(&mu);
  if (!q) sqlite3_prepare_v2(crate_db, "select contents from files where path=?", -1, &q, 0);
  sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
  if (sqlite3_step(q) == SQLITE_ROW) {
    const char *b = sqlite3_column_blob(q, 0); long n = sqlite3_column_bytes(q, 0); char *u = 0;
    if (n != sz) { uLongf ul = sz; u = malloc(sz); if (uncompress((Bytef *)u, &ul, (const Bytef *)b, n) != Z_OK) { free(u); u = 0; n = 0; } else { b = u; n = sz; } }
    while (n > 0) { ssize_t w = write(fd, b, n); if (w <= 0) break; b += w; n -= w; }
    free(u);
  }
  sqlite3_reset(q);
  pthread_mutex_unlock(&mu);
  lseek(fd, 0, SEEK_SET);
  return fd;
}
static int vstat(const char *key, struct stat *st) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = ENOENT; return -1; }
  memset(st, 0, sizeof *st);
  st->st_mode = k == 2 ? (S_IFDIR | 0555) : (S_IFREG | 0444);
  st->st_nlink = 1; st->st_size = sz; st->st_blksize = 4096; st->st_blocks = (sz + 511) / 512;
  st->st_mtime = st->st_ctime = st->st_atime = crate_mtime;
  st->st_uid = getuid(); st->st_gid = getgid();
  unsigned long h = 5381; for (const char *c = key; *c; c++) h = h * 33 + (unsigned char)*c;
  st->st_ino = h; st->st_dev = 0xc7a7e;
  return 0;
}
/* A fork while another thread holds mu would leave the child's copy locked forever. */
static void fk_lock(void) { pthread_mutex_lock(&mu); }
static void fk_unlock(void) { pthread_mutex_unlock(&mu); }
__attribute__((constructor)) static void vfs_init(void) { pthread_atfork(fk_lock, fk_unlock, fk_unlock); }
#define K char key[PATH_MAX]
int __real_open(const char *, int, ...);
int __wrap_open(const char *p, int fl, ...) {
  va_list a; va_start(a, fl); mode_t m = (fl & O_CREAT) ? va_arg(a, mode_t) : 0; va_end(a);
  K; return virt(p, key) ? vopen(key, fl) : __real_open(p, fl, m);
}
int __real_openat(int, const char *, int, ...);
int __wrap_openat(int d, const char *p, int fl, ...) {
  va_list a; va_start(a, fl); mode_t m = (fl & O_CREAT) ? va_arg(a, mode_t) : 0; va_end(a);
  K; return virt_at(d, p, key) ? vopen(key, fl) : __real_openat(d, p, fl, m);
}
int __real_close(int);
int __wrap_close(int fd) {
  if (fd >= 0 && fd < MAXFD && vfd_key[fd]) { free(vfd_key[fd]); vfd_key[fd] = 0; }
  return __real_close(fd);
}
int __real_stat(const char *, struct stat *);
int __wrap_stat(const char *p, struct stat *s) { K; return virt(p, key) ? vstat(key, s) : __real_stat(p, s); }
int __real_lstat(const char *, struct stat *);
int __wrap_lstat(const char *p, struct stat *s) { K; return virt(p, key) ? vstat(key, s) : __real_lstat(p, s); }
int __real_fstatat(int, const char *, struct stat *, int);
int __wrap_fstatat(int d, const char *p, struct stat *s, int f) { K; return virt_at(d, p, key) ? vstat(key, s) : __real_fstatat(d, p, s, f); }
int __real_statx(int, const char *, int, unsigned, struct statx *);
int __wrap_statx(int d, const char *p, int f, unsigned m, struct statx *x) {
  K; struct stat s;
  if (!virt_at(d, p, key)) return __real_statx(d, p, f, m, x);
  if (vstat(key, &s)) return -1;
  memset(x, 0, sizeof *x);
  x->stx_mask = STATX_BASIC_STATS; x->stx_mode = s.st_mode; x->stx_nlink = s.st_nlink;
  x->stx_size = s.st_size; x->stx_blksize = s.st_blksize; x->stx_blocks = s.st_blocks;
  x->stx_uid = s.st_uid; x->stx_gid = s.st_gid; x->stx_ino = s.st_ino;
  x->stx_mtime.tv_sec = x->stx_ctime.tv_sec = x->stx_atime.tv_sec = s.st_mtime;
  return 0;
}
static int vaccess(const char *key, int m) {
  if (!kind(key, 0)) { errno = ENOENT; return -1; }
  if (m & W_OK) { errno = EROFS; return -1; }
  return 0;
}
int __real_access(const char *, int);
int __wrap_access(const char *p, int m) { K; return virt(p, key) ? vaccess(key, m) : __real_access(p, m); }
int __real_eaccess(const char *, int);
int __wrap_eaccess(const char *p, int m) { K; return virt(p, key) ? vaccess(key, m) : __real_eaccess(p, m); }
int __real_faccessat(int, const char *, int, int);
int __wrap_faccessat(int d, const char *p, int m, int f) { K; return virt_at(d, p, key) ? vaccess(key, m) : __real_faccessat(d, p, m, f); }
FILE *__real_fopen(const char *, const char *);
FILE *__wrap_fopen(const char *p, const char *m) {
  K; if (!virt(p, key)) return __real_fopen(p, m);
  if (strpbrk(m, "wa+")) { errno = EROFS; return 0; }
  int fd = vopen(key, O_RDONLY | O_CLOEXEC);
  return fd < 0 ? 0 : fdopen(fd, m);
}
char *__real_realpath(const char *, char *);
char *__wrap_realpath(const char *p, char *out) {
  K; if (!virt(p, key)) return __real_realpath(p, out);
  if (!kind(key, 0)) { errno = ENOENT; return 0; }
  if (!out) out = malloc(PATH_MAX);
  snprintf(out, PATH_MAX, key[0] ? ROOT "/%s" : ROOT, key);
  return out;
}
ssize_t __real_readlink(const char *, char *, size_t);
ssize_t __wrap_readlink(const char *p, char *b, size_t n) {
  K; if (!virt(p, key)) return __real_readlink(p, b, n);
  errno = kind(key, 0) ? EINVAL : ENOENT; return -1;
}
int __real_chdir(const char *);
int __wrap_chdir(const char *p) {
  K; if (!virt(p, key)) { int r = __real_chdir(p); if (!r) vcwd[0] = 0; return r; }
  if (kind(key, 0) != 2) { errno = ENOENT; return -1; }
  snprintf(vcwd, sizeof vcwd, key[0] ? ROOT "/%s" : ROOT, key);
  return 0;
}
char *__real_getcwd(char *, size_t);
char *__wrap_getcwd(char *b, size_t n) {
  if (!vcwd[0]) return __real_getcwd(b, n);
  if (!b) return strdup(vcwd);
  if (strlen(vcwd) >= n) { errno = ERANGE; return 0; }
  return strcpy(b, vcwd);
}
/* Directories: a fake DIR*, told apart from real ones by a registry. */
typedef struct { char **names; int n, i, fd; struct dirent e; } VD;
#define MAXD 256
static VD *vds[MAXD];
static int isvd(void *d) { for (int i = 0; i < MAXD; i++) if (vds[i] == d) return i + 1; return 0; }
static VD *mkvd(const char *key, int fd) {
  VD *v = calloc(1, sizeof *v); int cap = 16; char last[NAME_MAX + 1] = "";
  v->fd = fd; v->names = malloc(cap * sizeof(char *));
  v->names[v->n++] = strdup("."); v->names[v->n++] = strdup("..");
  char lo[PATH_MAX + 2] = "", hi[PATH_MAX + 2] = "\xff";
  if (key[0]) { snprintf(lo, sizeof lo, "%s/", key); snprintf(hi, sizeof hi, "%s0", key); }
  sqlite3_stmt *q; size_t pl = strlen(lo);
  pthread_mutex_lock(&mu);
  sqlite3_prepare_v2(crate_db, "select path from files where path>?1 and path<?2 order by path", -1, &q, 0);
  sqlite3_bind_text(q, 1, lo, -1, SQLITE_TRANSIENT); sqlite3_bind_text(q, 2, hi, -1, SQLITE_TRANSIENT);
  while (sqlite3_step(q) == SQLITE_ROW) {
    const char *s = (const char *)sqlite3_column_text(q, 0) + pl, *e = strchr(s, '/');
    size_t l = e ? (size_t)(e - s) : strlen(s);
    if (l == 0 || l > NAME_MAX || (strlen(last) == l && !strncmp(last, s, l))) continue;
    memcpy(last, s, l); last[l] = 0;
    if (v->n == cap) v->names = realloc(v->names, (cap *= 2) * sizeof(char *));
    v->names[v->n++] = strdup(last);
  }
  sqlite3_finalize(q);
  for (int i = 0; i < MAXD; i++) if (!vds[i]) { vds[i] = v; break; }
  pthread_mutex_unlock(&mu);
  return v;
}
DIR *__real_opendir(const char *);
DIR *__wrap_opendir(const char *p) {
  K; if (!virt(p, key)) return __real_opendir(p);
  int k = kind(key, 0);
  if (k != 2) { errno = k ? ENOTDIR : ENOENT; return 0; }
  return (DIR *)mkvd(key, -1);
}
DIR *__real_fdopendir(int);
DIR *__wrap_fdopendir(int fd) {
  if (fd >= 0 && fd < MAXFD && vfd_key[fd]) return (DIR *)mkvd(vfd_key[fd], fd);
  return __real_fdopendir(fd);
}
struct dirent *__real_readdir(DIR *);
struct dirent *__wrap_readdir(DIR *d) {
  if (!isvd(d)) return __real_readdir(d);
  VD *v = (VD *)d;
  if (v->i >= v->n) return 0;
  memset(&v->e, 0, sizeof v->e);
  v->e.d_ino = 1; v->e.d_type = DT_UNKNOWN;
  snprintf(v->e.d_name, sizeof v->e.d_name, "%s", v->names[v->i++]);
  return &v->e;
}
int __real_closedir(DIR *);
int __wrap_closedir(DIR *d) {
  int s = isvd(d); if (!s) return __real_closedir(d);
  VD *v = (VD *)d; vds[s - 1] = 0;
  if (v->fd >= 0) __wrap_close(v->fd);
  for (int i = 0; i < v->n; i++) free(v->names[i]);
  free(v->names); free(v); return 0;
}
void __real_rewinddir(DIR *);
void __wrap_rewinddir(DIR *d) { if (isvd(d)) ((VD *)d)->i = 0; else __real_rewinddir(d); }
int __real_dirfd(DIR *);
int __wrap_dirfd(DIR *d) { return isvd(d) ? ((VD *)d)->fd : __real_dirfd(d); }
