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
#include <sys/uio.h>
#include <sys/socket.h>
#include <unistd.h>
#include <zlib.h>
#ifndef __APPLE__
#include <sys/vfs.h>
#include <sys/sendfile.h>
#include <sys/sysmacros.h>
#endif
#ifdef __APPLE__
#include <copyfile.h>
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
#define KOH_KEY_MAX PATH_MAX
#include "vfs-index.h"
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
REAL(int, fstat, (int, struct stat *))
REAL(off_t, lseek, (int, off_t, int))
REAL(void *, mmap, (void *, size_t, int, int, int, off_t))
REAL(int, fcntl, (int, int, ...))
REAL(int, dup2, (int, int))
REAL(int, utimensat, (int, const char *, const struct timespec *, int))
/* A packed file opened for reading is served from memory. Its descriptor is one of "/" too, so whatever doesn't
   come through here fails (EISDIR, ENODEV) rather than reading something else, and read, pread, readv, lseek and
   mmap are answered from its bytes, loaded at the first of them. What needs the kernel to read it (a dup, which
   shares the position; a FILE; a copy between descriptors; an exec that inherits it) makes it a real file first: a
   read-only copy put in the same descriptor. */
typedef struct { long long size, pos; char *buf; } MF;
typedef struct { char *key; dev_t dev; ino_t ino; MF *m; } VF;
static VF *vf; static int vf_cap, vf_live, mf_live;
/* A child that vfork made runs in this memory until it execs, so it must leave the table as the parent has it.
   One from fork has its own copy, and the atfork handler moves this to it. */
static pid_t koh_pid;
static int vforked(void) { return getpid() != koh_pid; }
static void mf_free(int fd) {                           /* with mu held */
  if (!vf[fd].m) return;
  free(vf[fd].m->buf); free(vf[fd].m); vf[fd].m = 0;
  __atomic_sub_fetch(&mf_live, 1, __ATOMIC_RELEASE);
}
static void vf_drop(int fd) {                           /* with mu held */
  if (vforked()) return;
  mf_free(fd); free(vf[fd].key); vf[fd].key = 0;
  __atomic_sub_fetch(&vf_live, 1, __ATOMIC_RELEASE);
}
static int vf_add(int fd, const char *key, MF *m) {
  struct stat s; char *k = strdup(key);
  if (!k || __real_fstat(fd, &s)) { free(k); return -1; }
  pthread_mutex_lock(&mu);
  if (fd >= vf_cap) {
    int n = vf_cap ? vf_cap : 64; while (n <= fd) n *= 2;
    VF *g = realloc(vf, n * sizeof *g);
    if (!g) { pthread_mutex_unlock(&mu); free(k); return -1; }
    memset(g + vf_cap, 0, (n - vf_cap) * sizeof *g); vf = g; vf_cap = n;
  }
  if (vf[fd].key) vf_drop(fd);
  vf[fd].key = k; vf[fd].dev = s.st_dev; vf[fd].ino = s.st_ino; vf[fd].m = m;
  __atomic_add_fetch(&vf_live, 1, __ATOMIC_RELEASE);
  if (m) __atomic_add_fetch(&mf_live, 1, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&mu);
  return 0;
}
/* 1 if fd stands for a packed file or directory, and copies its key. With none open, costs no lock. */
static int vf_get(int fd, char *key) {
  int r = 0; struct stat s;
  if (fd < 0 || !__atomic_load_n(&vf_live, __ATOMIC_ACQUIRE)) return 0;
  pthread_mutex_lock(&mu);
  if (fd < vf_cap && vf[fd].key) {
    if (!__real_fstat(fd, &s) && s.st_dev == vf[fd].dev && s.st_ino == vf[fd].ino) { strcpy(key, vf[fd].key); r = 1; }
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

/* The kernel walks a path part by part, so a part followed by another, "." and ".." included, or by a trailing
   slash, must be a directory, which norm's lexical answer doesn't check. 0, or the errno the walk stops with. */
static int walk(const char *a) {
  size_t al = strlen(a);
  if (!strstr(a, "/.") && a[al - 1] != '/') return 0;   /* nothing norm would hide */
  char o[PATH_MAX]; size_t r = sizeof ROOT - 2; const char *s = a;
  o[0] = 0;
  while (*s) {
    while (*s == '/') s++;
    if (!*s) break;
    const char *e = s; while (*e && *e != '/') e++;
    size_t l = e - s, ol = strlen(o);
    if (l == 2 && s[0] == '.' && s[1] == '.') { while (ol > 0 && o[--ol] != '/') {} o[ol] = 0; }
    else if (!(l == 1 && s[0] == '.')) {
      if (ol + l + 2 >= sizeof o) return 0;
      if (ol) o[ol++] = '/';
      memcpy(o + ol, s, l); o[ol + l] = 0;
    }
    if (*e && !strncmp(o, ROOT + 1, r) && (!o[r] || o[r] == '/')) {   /* something follows, in the db */
      int k = kind(o[r] ? o + r + 1 : "", 0);
      if (k != 2) return k ? ENOTDIR : ENOENT;
    }
    s = e;
  }
  return 0;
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
  int e = walk(a);
  if (e) { key[0] = KOH_BAD; key[1] = (char)e; key[2] = 0; }
  return 1;
}
static int virt_at(int dfd, const char *p, char *key) {
  if (p && !p[0] && dfd >= 0) return vf_get(dfd, key);  /* AT_EMPTY_PATH */
  if (p && p[0] != '/' && dfd >= 0) {                   /* relative to dfd, whatever the cwd is */
    char d[PATH_MAX], a[PATH_MAX * 2];
    if (!vf_get(dfd, d)) return 0;
    snprintf(a, sizeof a, ROOT "/%s/%s", d, p);
    return virt(a, key);
  }
  return virt(p, key);
}
void koh_vfs_index(void) { build_index(); }
/* An open packed file is a read-only copy in anonymous memory, so a write through one opener can't show
   through to the next, which may be handed the same copy. A sandbox may refuse memfd_create (seccomp,
   vm.memfd_noexec), so an unlinked temporary file, opened again read-only before it goes, does the same job. */
static void no_anon_fd(const char *dir) {
  static int said; int e = errno;
  if (!said++) dprintf(2, "kohakutou: can't open packed files: %s isn't writable. Set TMPDIR to a directory that is.\n", dir);
  errno = e;
}
static int write_all(int fd, const char *b, long n) {   /* 0, or the errno */
  while (n > 0) {
    ssize_t w = write(fd, b, n);
    if (w > 0) { b += w; n -= w; }
    else if (w < 0 && errno == EINTR) continue;
    else return w < 0 ? errno : EIO;
  }
  return 0;
}
/* So that fstat through the descriptor agrees with stat of the path. */
/* Called with mu held, from making a descriptor real, so it mustn't come back through a wrap: musl's futimens is
   a call of utimensat, which with --wrap is ours, and takes mu. */
static void stamp(int fd) {
  struct timespec ts[2] = { { koh_vfs_mtime, 0 }, { koh_vfs_mtime, 0 } };
#ifdef __APPLE__
  __real_futimens(fd, ts);
#else
  __real_utimensat(fd, 0, ts, 0);
#endif
  __real_fchmod(fd, 0444);
}
static int ro_copy(const char *b, long n, int cloexec) {
  int fd, e;
#ifndef __APPLE__
  if ((fd = memfd_create("koh", MFD_ALLOW_SEALING | (cloexec ? MFD_CLOEXEC : 0))) >= 0) {
    if ((e = write_all(fd, b, n))) { __real_close(fd); errno = e; return -1; }
    stamp(fd);
    __real_fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL);
    __real_lseek(fd, 0, SEEK_SET);
    return fd;
  }
#endif
  char t[PATH_MAX]; const char *d = getenv("TMPDIR"); d = d && *d ? d : "/tmp";
  snprintf(t, sizeof t, "%s/koh.XXXXXX", d);
  int w = mkostemp(t, O_CLOEXEC);
  if (w < 0) { no_anon_fd(d); return -1; }
  fd = __real_open(t, O_RDONLY | (cloexec ? O_CLOEXEC : 0));
  e = fd < 0 ? errno : 0;
  __real_unlink(t);
  if (!e) e = write_all(w, b, n);
  if (!e) stamp(w);
  __real_close(w);
  if (e) { if (fd >= 0) __real_close(fd); errno = e; return -1; }
  return fd;
}
/* With mu held: the stored bytes of key, size of them once inflated, into dst. 0, or the errno; a damaged file
   must not read as an empty one. */
static int load(const char *key, long long size, char *dst) {
  static sqlite3_stmt *q; int e = EIO;
  if (!q) sqlite3_prepare_v2(koh_vfs_db, "select contents from files where path=?", -1, &q, 0);
  sqlite3_bind_text(q, 1, key, -1, SQLITE_STATIC);
  if (sqlite3_step(q) == SQLITE_ROW) {
    const void *c = sqlite3_column_blob(q, 0); long long n = sqlite3_column_bytes(q, 0); uLongf ul = size;
    if (n == size) { if (n) memcpy(dst, c, n); e = 0; }
    else if (uncompress((Bytef *)dst, &ul, (const Bytef *)c, n) == Z_OK && (long long)ul == size) e = 0;
  }
  sqlite3_reset(q);
  return e;
}
/* With mu held: fd's memory, if it's a packed file served from it. The device and inode catch a descriptor closed
   behind this file's back, though another placeholder would pass; one of those goes through vf_add, which
   replaces the entry. */
static MF *mf_at(int fd) {
  struct stat s;
  if (fd < 0 || fd >= vf_cap || !vf[fd].m) return 0;
  if (__real_fstat(fd, &s) || s.st_dev != vf[fd].dev || s.st_ino != vf[fd].ino) { vf_drop(fd); return 0; }
  return vf[fd].m;
}
static int mf_any(void) { return __atomic_load_n(&mf_live, __ATOMIC_ACQUIRE) != 0; }
/* With mu held: fd's bytes, loaded if they aren't yet. 0 and errno if they can't be. */
static char *mf_bytes(int fd) {
  MF *m = vf[fd].m; char *b; int e;
  if (m->buf) return m->buf;
  if (!(b = malloc(m->size ? m->size : 1))) { errno = ENOMEM; return 0; }
  if ((e = load(vf[fd].key, m->size, b))) { free(b); errno = e; return 0; }
  return m->buf = b;
}
static void trace(const char *key, int k) {             /* KOH_TRACE: each packed file touched */
  static int tr = -1;
  if (tr < 0) tr = !!getenv("KOH_TRACE");
  if (tr && k == 1) dprintf(2, "VFSOPEN %s\n", key);
}
/* real asks for a real copy rather than memory, for a FILE, whose reads the C library makes itself. */
static int vopen(const char *key, int flags, int real) {
  long long sz = 0; int k = kind(key, &sz), fd, e = 0;
  if (!k) { errno = missing(key); return -1; }
  trace(key, k);
  if ((flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC))) { errno = EROFS; return -1; }
  if (k == 1 && (flags & O_DIRECTORY)) { errno = ENOTDIR; return -1; }
  if (k == 2 || !real) {
    MF *m = 0;
    if (k == 1 && !(m = calloc(1, sizeof *m))) { errno = ENOMEM; return -1; }
    if (m) m->size = sz;
    fd = __real_open("/", O_RDONLY | O_DIRECTORY | (flags & O_CLOEXEC));
    if (fd < 0) { free(m); return -1; }
    if (vf_add(fd, key, m)) { free(m); __real_close(fd); errno = ENOMEM; return -1; }
    return fd;
  }
  char *b = malloc(sz ? sz : 1);
  if (!b) { errno = ENOMEM; return -1; }
  pthread_mutex_lock(&mu); e = load(key, sz, b); pthread_mutex_unlock(&mu);
  fd = e ? -1 : ro_copy(b, sz, flags & O_CLOEXEC);
  if (fd < 0 && !e) e = errno;
  free(b);
  if (fd < 0) { errno = e; return -1; }
  if (vf_add(fd, key, 0)) { __real_close(fd); errno = ENOMEM; return -1; }   /* so fstat says what stat does */
  return fd;
}
static int vstat(const char *key, struct stat *st) {
  long long sz = 0; int k = kind(key, &sz);
  if (!k) { errno = missing(key); return -1; }
  trace(key, k);
  if (k == 2) sz = 4096;                                /* as ext4 says, as a real directory is never empty */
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
static void fk_child(void) { koh_pid = getpid(); pthread_mutex_unlock(&mu); }
__attribute__((constructor)) static void vfs_init(void) { koh_pid = getpid(); pthread_atfork(fk_lock, fk_unlock, fk_child); }
#define K char key[PATH_MAX]
WRAP(int, open, (const char *p, int fl, ...)) {
  va_list a; va_start(a, fl); int m = (fl & O_CREAT) ? va_arg(a, int) : 0; va_end(a);
  K; return virt(p, key) ? vopen(key, fl, 0) : __real_open(p, fl, m);
}
WRAP(int, openat, (int d, const char *p, int fl, ...)) {
  va_list a; va_start(a, fl); int m = (fl & O_CREAT) ? va_arg(a, int) : 0; va_end(a);
  K; return virt_at(d, p, key) ? vopen(key, fl, 0) : __real_openat(d, p, fl, m);
}
WRAP(int, close, (int fd)) { vf_del(fd); return __real_close(fd); }
#if defined(__APPLE__) && defined(__x86_64__)
/* Rust's std closes through this on Intel Macs, so a file it opened would stay in our table. */
static int (*__real_close_nocancel)(int);
int k_close_nocancel(int fd) __asm__("_close$NOCANCEL");
int k_close_nocancel(int fd) { vf_del(fd); return __real_close_nocancel(fd); }
#endif
/* Reads from memory. NOT_OURS sends a call on to the real one. */
#define NOT_OURS (-2)
static ssize_t mf_read(int fd, void *b, size_t n, long long at) {   /* with mu held; at < 0 reads at the position */
  MF *m = mf_at(fd); char *d;
  if (!m) return NOT_OURS;
  if (!(d = mf_bytes(fd))) return -1;
  long long p = at < 0 ? m->pos : at;
  if (p >= m->size) return 0;
  if ((long long)n > m->size - p) n = m->size - p;
  memcpy(b, d + p, n);
  if (at < 0) m->pos = p + n;
  return (ssize_t)n;
}
WRAP(ssize_t, read, (int fd, void *b, size_t n)) {
  if (fd >= 0 && mf_any()) {
    pthread_mutex_lock(&mu); ssize_t r = mf_read(fd, b, n, -1); pthread_mutex_unlock(&mu);
    if (r != NOT_OURS) return r;
  }
  return __real_read(fd, b, n);
}
WRAP(ssize_t, pread, (int fd, void *b, size_t n, off_t at)) {
  if (fd >= 0 && mf_any()) {
    pthread_mutex_lock(&mu); ssize_t r = at < 0 ? (mf_at(fd) ? (errno = EINVAL, -1) : NOT_OURS) : mf_read(fd, b, n, at); pthread_mutex_unlock(&mu);
    if (r != NOT_OURS) return r;
  }
  return __real_pread(fd, b, n, at);
}
WRAP(ssize_t, readv, (int fd, const struct iovec *v, int c)) {
  if (fd >= 0 && mf_any()) {
    ssize_t t = 0, r = NOT_OURS;
    pthread_mutex_lock(&mu);
    if (mf_at(fd)) {
      if (c < 0 || c > IOV_MAX) { errno = EINVAL; r = -1; }
      else for (int i = 0; i < c; i++) {
        if ((r = mf_read(fd, v[i].iov_base, v[i].iov_len, -1)) < 0) break;
        t += r;
        if ((size_t)r < v[i].iov_len) break;
      }
    }
    pthread_mutex_unlock(&mu);
    if (r != NOT_OURS) return r < 0 && !t ? -1 : t;
  }
  return __real_readv(fd, v, c);
}
WRAP(off_t, lseek, (int fd, off_t o, int w)) {
  if (fd >= 0 && mf_any()) {
    off_t r = -1; int e = 0;
    pthread_mutex_lock(&mu);
    MF *m = mf_at(fd);
    if (m) {
      long long b = w == SEEK_SET ? 0 : w == SEEK_CUR ? m->pos : w == SEEK_END ? m->size : -1;
#ifdef SEEK_DATA
      if (w == SEEK_DATA || w == SEEK_HOLE) {           /* no holes: data up to the end, then one */
        if (o < 0 || o >= m->size) e = ENXIO; else r = m->pos = w == SEEK_DATA ? o : m->size;
      } else
#endif
      if (b < 0 || b + o < 0) e = EINVAL; else r = m->pos = b + o;
    }
    pthread_mutex_unlock(&mu);
    if (m) { if (e) errno = e; return r; }
  }
  return __real_lseek(fd, o, w);
}
/* A private copy in anonymous memory, as a read-only file mapped privately can't be told from one. A shared,
   writable mapping is refused as it would be for a descriptor opened read-only. */
static void *mf_map(int fd, void *a, size_t len, int prot, int fl, off_t off) {   /* with mu held */
  MF *m = vf[fd].m; int e;
  if ((fl & MAP_SHARED) && (prot & PROT_WRITE)) { errno = EACCES; return MAP_FAILED; }
  if (off < 0 || off % getpagesize()) { errno = EINVAL; return MAP_FAILED; }
  char *p = __real_mmap(a, len, PROT_READ | PROT_WRITE, (fl & ~(MAP_SHARED | MAP_PRIVATE)) | MAP_PRIVATE | MAP_ANON, -1, 0);
  if (p == MAP_FAILED) return p;
  long long n = off < m->size ? m->size - off : 0;
  if ((size_t)n > len) n = len;
  if (n) {
    /* All of it, as Ruby maps a file it loads: straight in, without keeping a copy. */
    if (!m->buf && !off && n == m->size) { if ((e = load(vf[fd].key, m->size, p))) goto fail; }
    else { char *d = mf_bytes(fd); if (!d) { e = errno; goto fail; } memcpy(p, d + off, n); }
  }
  if (mprotect(p, len, prot)) { e = errno; goto fail; }
  return p;
fail:
  munmap(p, len); errno = e; return MAP_FAILED;
}
WRAP(void *, mmap, (void *a, size_t len, int prot, int fl, int fd, off_t off)) {
  if (fd >= 0 && mf_any()) {
    pthread_mutex_lock(&mu);
    void *r = mf_at(fd) ? mf_map(fd, a, len, prot, fl, off) : 0;
    pthread_mutex_unlock(&mu);
    if (r) return r;                                    /* MAP_FAILED isn't 0 */
  }
  return __real_mmap(a, len, prot, fl, fd, off);
}
/* With mu held: a real copy of fd's bytes, at its position. */
static int mf_copy(int fd, int cloexec) {
  char *b = mf_bytes(fd); int c;
  if (!b || (c = ro_copy(b, vf[fd].m->size, cloexec)) < 0) return -1;
  __real_lseek(c, vf[fd].m->pos, SEEK_SET);
  return c;
}
/* With mu held: fd, served from memory, made a real file in the same descriptor. A child of vfork has its own
   descriptors but the parent's memory, so it changes the descriptor and leaves the table alone. 0, or the errno. */
static int mf_real(int fd) {
  int fl = __real_fcntl(fd, F_GETFD), c = mf_copy(fd, 1), e = 0; struct stat s;
  if (c < 0) return errno;
  if (__real_dup2(c, fd) < 0 || __real_fstat(fd, &s)) e = errno;
  else {
    __real_fcntl(fd, F_SETFD, fl);
    if (!vforked()) { vf[fd].dev = s.st_dev; vf[fd].ino = s.st_ino; mf_free(fd); }
  }
  __real_close(c);
  return e;
}
/* For what needs the kernel to read fd. 0, or -1 and errno. */
static int realfd(int fd) {
  int e = 0;
  if (fd < 0 || !mf_any()) return 0;
  pthread_mutex_lock(&mu);
  if (mf_at(fd)) e = mf_real(fd);
  pthread_mutex_unlock(&mu);
  if (e) { errno = e; return -1; }
  return 0;
}
/* Before an exec, or a spawn, whose program inherits each descriptor without close-on-exec and can read only
   what the kernel holds. */
static void mf_inherit(void) {
  if (!mf_any()) return;
  pthread_mutex_lock(&mu);
  for (int fd = 0; fd < vf_cap; fd++)
    if (vf[fd].m && !(__real_fcntl(fd, F_GETFD) & FD_CLOEXEC) && mf_at(fd)) mf_real(fd);
  pthread_mutex_unlock(&mu);
}
WRAP(int, dup, (int fd)) { return realfd(fd) ? -1 : __real_dup(fd); }
WRAP(int, dup2, (int fd, int to)) {
  if (realfd(fd)) return -1;
  int r = __real_dup2(fd, to);
  if (r >= 0 && fd != to) vf_del(to);                   /* closed by dup2, which doesn't come through close */
  return r;
}
#ifndef __APPLE__
WRAP(int, dup3, (int fd, int to, int fl)) {
  if (realfd(fd)) return -1;
  int r = __real_dup3(fd, to, fl);
  if (r >= 0) vf_del(to);
  return r;
}
#endif
/* Asking about a descriptor or setting its flags leaves it in memory, as an exec makes one real that it would
   inherit; anything else, a lock or a dup, needs it real now. */
WRAP(int, fcntl, (int fd, int cmd, ...)) {
  va_list a; va_start(a, cmd); void *arg = va_arg(a, void *); va_end(a);
  if (!(cmd == F_GETFD || cmd == F_SETFD || cmd == F_GETFL || cmd == F_SETFL) && realfd(fd)) return -1;
  return __real_fcntl(fd, cmd, arg);
}
WRAP(FILE *, fdopen, (int fd, const char *m)) { return realfd(fd) ? 0 : __real_fdopen(fd, m); }
#ifdef __APPLE__
static FILE *(*__real_fdopen_ext)(int, const char *);
FILE *k_fdopen_ext(int fd, const char *m) __asm__("_fdopen$DARWIN_EXTSN");
FILE *k_fdopen_ext(int fd, const char *m) { return realfd(fd) ? 0 : __real_fdopen_ext(fd, m); }
/* IO.copy_stream's ways from one descriptor to another, which the kernel reads. */
WRAP(int, sendfile, (int fd, int s, off_t o, off_t *n, struct sf_hdtr *h, int fl)) {
  return realfd(fd) ? -1 : __real_sendfile(fd, s, o, n, h, fl);
}
WRAP(int, fcopyfile, (int from, int to, copyfile_state_t st, copyfile_flags_t fl)) {
  return realfd(from) ? -1 : __real_fcopyfile(from, to, st, fl);
}
#else
WRAP(ssize_t, sendfile, (int out, int in, off_t *o, size_t n)) {
  return realfd(in) ? -1 : __real_sendfile(out, in, o, n);
}
WRAP(ssize_t, copy_file_range, (int in, off_t *io, int out, off_t *oo, size_t n, unsigned fl)) {
  return realfd(in) ? -1 : __real_copy_file_range(in, io, out, oo, n, fl);
}
#endif
WRAP_I(int, stat, (const char *p, struct stat *s)) { K; return virt(p, key) ? vstat(key, s) : __real_stat(p, s); }
WRAP_I(int, lstat, (const char *p, struct stat *s)) { K; return virt(p, key) ? vstat(key, s) : __real_lstat(p, s); }
WRAP_I(int, fstat, (int fd, struct stat *s)) { K; return vf_get(fd, key) ? vstat(key, s) : __real_fstat(fd, s); }
WRAP_I(int, fstatat, (int d, const char *p, struct stat *s, int f)) { K; return virt_at(d, p, key) ? vstat(key, s) : __real_fstatat(d, p, s, f); }
static int vaccess(const char *key, int m) {
  int k = kind(key, 0);
  if (!k) { errno = missing(key); return -1; }
  if (m & W_OK) { errno = EROFS; return -1; }
  if ((m & X_OK) && k == 1) { errno = EACCES; return -1; }  /* as stat's 0444 says: a packed file can't run */
  return 0;
}
WRAP(int, access, (const char *p, int m)) { K; return virt(p, key) ? vaccess(key, m) : __real_access(p, m); }
WRAP(int, faccessat, (int d, const char *p, int m, int f)) { K; return virt_at(d, p, key) ? vaccess(key, m) : __real_faccessat(d, p, m, f); }
WRAP(FILE *, fopen, (const char *p, const char *m)) {
  K; if (!virt(p, key)) return __real_fopen(p, m);
  if (strpbrk(m, "wa+")) { errno = EROFS; return 0; }
  int fd = vopen(key, O_RDONLY | O_CLOEXEC, 1);
  if (fd < 0) return 0;
  vf_del(fd);                                           /* fclose won't come through our close */
  FILE *f = __real_fdopen(fd, m);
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
  if (!kind(key, 0)) { errno = missing(key); return 0; }
  if (!out && !(out = malloc(PATH_MAX))) { errno = ENOMEM; return 0; }
  snprintf(out, PATH_MAX, key[0] ? ROOT "/%s" : ROOT, key);
  return out;
}
WRAP(ssize_t, readlink, (const char *p, char *b, size_t n)) {
  K; if (!virt(p, key)) return __real_readlink(p, b, n);
  errno = kind(key, 0) ? EINVAL : missing(key); return -1;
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
  if (k != 2) { errno = k ? ENOTDIR : missing(key); return -1; }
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
  VD *v = calloc(1, sizeof *v); int cap = 16, bad = 0;
  if (!v || !(v->names = malloc(cap * sizeof(char *))) || !(v->dir = strdup(key))) { if (v) free(v->names); free(v); errno = ENOMEM; return 0; }
  v->magic = VD_MAGIC; v->fd = fd;
  if (vd_push(v, &cap, DT_DIR, ".", 1) || vd_push(v, &cap, DT_DIR, "..", 2)) { vd_free(v); errno = ENOMEM; return 0; }
  /* The index links each directory's entries, so a listing needs no SQL or lock. */
  for (long i = key[0] ? slot(key)->kid : root_kid; i >= 0; i = tab[i].sib) {
    const char *s = strrchr(tab[i].p, '/'); s = s ? s + 1 : tab[i].p;
    size_t l = strlen(s);
    if (l > NAME_MAX) continue;
    if (vd_push(v, &cap, tab[i].k == 2 ? DT_DIR : DT_REG, s, l)) { bad = 1; break; }
  }
  if (bad) { vd_free(v); errno = ENOMEM; return 0; }
  return v;
}
WRAP_I(DIR *, opendir, (const char *p)) {
  K; if (!virt(p, key)) return __real_opendir(p);
  int k = kind(key, 0);
  if (k != 2) { errno = k ? ENOTDIR : missing(key); return 0; }
  int fd = vopen(key, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
  if (fd < 0) return 0;
  VD *v = mkvd(key, fd);
  if (!v) { int e = errno; SELF(close)(fd); errno = e; }
  return (DIR *)v;
}
WRAP_I(DIR *, fdopendir, (int fd)) {
  K; if (!vf_get(fd, key)) return __real_fdopendir(fd);
  if (kind(key, 0) != 2) { errno = ENOTDIR; return 0; }
  return (DIR *)mkvd(key, fd);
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
static int ro(const char *key) { errno = kind(key, 0) ? EROFS : missing(key); return -1; }
static int ro_new(const char *key) { errno = key[0] == KOH_BAD ? missing(key) : kind(key, 0) ? EEXIST : EROFS; return -1; }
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
  K; if (vf_get(fd, key)) {
    if (kind(key, 0) != 2) { errno = ENOTDIR; return -1; }
    vchdir(key); return 0;
  }
  int r = __real_fchdir(fd);
  if (!r) cwd_set(0);
  return r;
}

/* A packed file has no mode to run with, and stat says so. */
static int noexec(const char *key) { errno = kind(key, 0) ? EACCES : missing(key); return -1; }
WRAP(int, execve, (const char *p, char *const a[], char *const e[])) { K; if (virt(p, key)) return noexec(key); mf_inherit(); return __real_execve(p, a, e); }
/* Ruby's exec without an environment. libSystem's execv doesn't come back through execve. */
WRAP(int, execv, (const char *p, char *const a[])) { K; if (virt(p, key)) return noexec(key); mf_inherit(); return __real_execv(p, a); }
WRAP(int, posix_spawn, (pid_t *pid, const char *p, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at, char *const a[], char *const e[])) {
  K; if (virt(p, key)) { noexec(key); return errno; }
  mf_inherit();
  return __real_posix_spawn(pid, p, fa, at, a, e);
}
WRAP(int, posix_spawnp, (pid_t *pid, const char *p, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at, char *const a[], char *const e[])) {
  K; if (strchr(p, '/') && virt(p, key)) { noexec(key); return errno; }   /* no slash: a PATH search */
  mf_inherit();
  return __real_posix_spawnp(pid, p, fa, at, a, e);
}
WRAP(int, creat, (const char *p, mode_t m)) { K; return virt(p, key) ? ro_dest() : __real_creat(p, m); }
WRAP(int, utimes, (const char *p, const struct timeval *t)) { K; return virt(p, key) ? ro(key) : __real_utimes(p, t); }
WRAP(FILE *, freopen, (const char *p, const char *m, FILE *f)) {
  K; if (!p || !virt(p, key)) return __real_freopen(p, m, f);
  int fd = strpbrk(m, "wa+") ? (errno = EROFS, -1) : vopen(key, O_RDONLY | O_CLOEXEC, 1);
  if (fd < 0) { int e = errno; fclose(f); errno = e; return 0; }   /* freopen closes the stream when it fails */
  vf_del(fd);
  char d[32]; snprintf(d, sizeof d, "/dev/fd/%d", fd);  /* the stream takes a descriptor of its own */
  FILE *r = __real_freopen(d, m, f);
  int e = errno; __real_close(fd); errno = e;
  return r;
}
/* The filesystem itself: read-only, with nothing free. */
static int vstatvfs(const char *key, struct statvfs *v) {
  if (!kind(key, 0)) { errno = missing(key); return -1; }
  memset(v, 0, sizeof *v);
  v->f_bsize = v->f_frsize = 4096; v->f_flag = ST_RDONLY | ST_NOSUID; v->f_namemax = NAME_MAX; v->f_fsid = 0x6b6f68;
  return 0;
}
WRAP(int, statvfs, (const char *p, struct statvfs *v)) { K; return virt(p, key) ? vstatvfs(key, v) : __real_statvfs(p, v); }
WRAP(int, fstatvfs, (int fd, struct statvfs *v)) { K; return vf_get(fd, key) ? vstatvfs(key, v) : __real_fstatvfs(fd, v); }
static int vstatfs(const char *key, struct statfs *f) {
  if (!kind(key, 0)) { errno = missing(key); return -1; }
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
  if (!k) { errno = missing(key); return -1; }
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
  if (!k) { errno = missing(key); return -1; }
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
  XI(stat) XI(lstat) XI(fstat) XI(fstatat) XI(opendir) XI(fdopendir) XI(readdir) XI(rewinddir) XI(telldir) XI(seekdir) XI(readdir_r) XI(statfs) XI(fstatfs) XI(scandir)
#undef XI
  X(open) X(openat) X(close) X(access) X(faccessat) X(fopen) X(readlink) X(chdir) X(getcwd)
  X(closedir) X(dirfd) X(getattrlist) X(fgetattrlist)
  X(mkdir) X(mkdirat) X(mkfifo) X(rmdir) X(unlink) X(unlinkat) X(rename) X(renameat) X(link) X(linkat) X(symlink) X(symlinkat)
  X(chmod) X(fchmodat) X(chown) X(lchown) X(fchownat) X(truncate) X(utimensat) X(fchmod) X(fchown) X(futimens) X(fchdir)
  X(execve) X(execv) X(posix_spawn) X(posix_spawnp) X(creat) X(utimes) X(freopen) X(statvfs) X(fstatvfs) X(pathconf) X(fpathconf)
  X(read) X(pread) X(readv) X(lseek) X(mmap) X(dup) X(dup2) X(fcntl) X(fdopen) X(sendfile) X(fcopyfile)
#undef X
  *(void **)&__real_fdopen_ext = dlsym(RTLD_NEXT, "fdopen$DARWIN_EXTSN");
  *(void **)&__real_realpath = dlsym(RTLD_NEXT, "realpath$DARWIN_EXTSN");
#ifdef __x86_64__
  *(void **)&__real_close_nocancel = dlsym(RTLD_NEXT, "close$NOCANCEL");
#endif
}
#endif
