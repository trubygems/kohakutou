/* The part of the VFS that doesn't depend on the platform, included by runtime/vfs.c and platform/windows/vfs.c:
   normalising a path to a key, checking the archive, indexing every packed file and directory, and reading a file's
   bytes. The includer defines KOH_KEY_MAX, the longest key, and KOH_NOCASE where keys compare ignoring ASCII case, as
   NTFS does by default. Its stub calls koh_vfs_use with the archive before anything is looked up. */
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <zlib.h>
#define ZSTD_STATIC_LINKING_ONLY   /* for ZSTD_createDDict_byReference: the runtime links zstd statically */
#include <zstd.h>

#define KOH_DB_FORMAT 2   /* lib/kohakutou/version.rb writes this into the archive's header */

/* The archive lib/kohakutou/archive.rb writes, where the binary has it mapped, and how long it is. 0 until
   koh_vfs_use has checked it. */
static const unsigned char *arc; static unsigned long long arc_n; static unsigned arc_codec;
static ZSTD_DDict *ddict;
static unsigned long long le(const unsigned char *p, int n) { unsigned long long v = 0; while (n--) v = v << 8 | p[n]; return v; }

/* A path's canonical key: no leading slash, no . or empty parts, each .. taking the part before it away. */
static int norm(const char *in, char *out) {
  size_t o = 0; const char *s = in; out[0] = 0;
  while (*s) {
    while (*s == '/') s++;
    const char *e = s; while (*e && *e != '/') e++;
    size_t l = e - s;
    if (l == 2 && s[0] == '.' && s[1] == '.') { while (o > 0 && out[--o] != '/') {} out[o] = 0; }
    else if (l && !(l == 1 && s[0] == '.')) {
      if (o + l + 2 >= KOH_KEY_MAX) return 0;
      if (o) out[o++] = '/';
      memcpy(out + o, s, l); o += l; out[o] = 0;
    }
    s = e;
  }
  return 1;
}

/* Immutable index of every file and directory, built once before Ruby starts, so lookups need no SQL or lock. A
   pack holding two spellings of one path, where case is ignored, keeps the first. Each directory links its entries,
   kid then sib, so a listing touches only them. */
typedef struct { char *p; long long size; int k; long kid, sib; const unsigned char *data; long long stored; } E;
static E *tab; static size_t tmask, tcap; static long root_kid = -1;
#ifdef KOH_NOCASE
#define KOH_FOLD(c) tolower(c)
#define KOH_CMP strcasecmp
#else
#define KOH_FOLD(c) (c)
#define KOH_CMP strcmp
#endif
static size_t hsh(const char *s) { size_t h = 5381; while (*s) h = h * 33 + (unsigned char)KOH_FOLD((unsigned char)*s++); return h; }
static E *slot(const char *k) { size_t i = hsh(k) & tmask; while (tab[i].p && KOH_CMP(tab[i].p, k)) i = (i + 1) & tmask; return &tab[i]; }
#ifdef KOH_NOCASE
/* Respells key as the pack does, which is what the db is queried with. */
static int canon(char *key) { if (!key[0]) return 1; E *e = slot(key); if (!e->p) return 0; strcpy(key, e->p); return 1; }
#endif

static void oom(void) { fprintf(stderr, "kohakutou: out of memory indexing the packed code\n"); _exit(70); }
static void unreadable(const char *why) { fprintf(stderr, "kohakutou: the packed code is unreadable: %s\n", why); _exit(70); }
static void wrong_format(unsigned have) {
  fprintf(stderr, "kohakutou: the packed code is format %u, but this runtime reads format %d. Pack the app again with this version.\n", have, KOH_DB_FORMAT);
  _exit(70);
}
static void link_kid(E *e, const char *p) {
  const char *s = strrchr(p, '/'); long *head = &root_kid;
  if (s) { char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - p), p); head = &slot(d)->kid; }
  e->sib = *head; *head = (long)(e - tab);
}
/* Indexes the archive's files, and the directories their paths imply, checking that each lies inside it. */
static void build_index(void) {
  unsigned long long n = le(arc + 16, 4), index = le(arc + 24, 8), names = le(arc + 32, 8), names_end = le(arc + 40, 8);
  size_t cap = 64;
  if (index < 64 || index > arc_n || n > (arc_n - index) / 32 || names < index + n * 32 || names > names_end || names_end > arc_n)
    unreadable("its index doesn't fit it");
  while (cap < n * 4) cap *= 2;
  if (!(tab = calloc(cap, sizeof(E)))) oom();
  tmask = cap - 1; tcap = cap;
  for (unsigned long long i = 0; i < n; i++) {
    const unsigned char *x = arc + index + i * 32;
    unsigned long long off = le(x, 8), stored = le(x + 8, 8), size = le(x + 16, 8), name = names + le(x + 24, 4);
    if (off > arc_n || stored > arc_n - off || name >= names_end || !memchr(arc + name, 0, names_end - name) ||
        (stored != size && !arc_codec) || size > (unsigned long long)LLONG_MAX)
      unreadable("a file's entry doesn't fit it");
    const char *p = (const char *)arc + name;
    if (strlen(p) + 1 >= KOH_KEY_MAX) continue;
    E *e = slot(p);
    if (e->p) continue;
    e->p = (char *)p;   /* never freed or written: the index lasts as long as the process */
    e->k = 1; e->size = (long long)size; e->kid = -1; e->data = arc + off; e->stored = (long long)stored;
    char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%s", p);
    for (char *s = strrchr(d, '/'); s; s = strrchr(d, '/')) {
      *s = 0; E *x = slot(d);
      if (x->p) break;
      if (!(x->p = strdup(d))) oom();
      x->k = 2; x->kid = -1;
    }
  }
  /* Linked once every directory exists. A path below a file is ignored, as it can't be reached. */
  for (size_t i = 0; i < tcap; i++) if (tab[i].p) {
    const char *s = strrchr(tab[i].p, '/');
    if (s) { char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - tab[i].p), tab[i].p); if (slot(d)->k != 2) continue; }
    link_kid(&tab[i], tab[i].p);
  }
}
/* Checks the archive at m, n bytes long, which may run on past its end, and indexes it. verify 0 skips the CRC,
   where a signature checked at launch covers the same bytes. */
void koh_vfs_use(const unsigned char *m, unsigned long long n, int verify) {
  if (n >= 16 && !memcmp(m, "SQLite format 3", 16)) wrong_format(1);
  if (n < 64 || memcmp(m, "KOHFLAT", 8)) unreadable("there is no archive");
  if (le(m + 8, 4) != KOH_DB_FORMAT) wrong_format((unsigned)le(m + 8, 4));
  unsigned long long total = le(m + 56, 8), dict = le(m + 40, 8), dict_n = le(m + 48, 8);
  if (total < 64 || total > n) unreadable("it's shorter than its header says, so truncated");
  if (verify && crc32_z(0, m + 16, (z_size_t)(total - 16)) != le(m + 12, 4)) {
    fprintf(stderr, "kohakutou: the packed database is damaged: its checksum doesn't match\n"); _exit(70);
  }
  arc_codec = (unsigned)le(m + 20, 4);
  if (arc_codec > 2) unreadable("it's compressed in a way this runtime doesn't know");
  if (dict > total || dict_n > total - dict) unreadable("its dictionary doesn't fit it");
  if (dict_n && !(ddict = ZSTD_createDDict_byReference(m + dict, dict_n))) unreadable("its dictionary is damaged");
  arc = m; arc_n = total;
  build_index();
}
/* e's bytes, e->size of them, into dst: 0, or the errno. A damaged file must not read as an empty one. Needs no lock:
   the archive doesn't change, and each thread takes its own zstd context, one spare kept for the next. */
static ZSTD_DCtx *spare_dctx;
static int unpack(const E *e, char *dst) {
  if (e->stored == e->size) { if (e->size) memcpy(dst, e->data, (size_t)e->size); return 0; }
  if (arc_codec == 1) {
    uLongf ul = (uLongf)e->size;
    return uncompress((Bytef *)dst, &ul, e->data, (uLong)e->stored) == Z_OK && (long long)ul == e->size ? 0 : EIO;
  }
  ZSTD_DCtx *c = __atomic_exchange_n(&spare_dctx, (ZSTD_DCtx *)0, __ATOMIC_ACQ_REL);
  if (!c && !(c = ZSTD_createDCtx())) return ENOMEM;
  size_t r = ddict ? ZSTD_decompress_usingDDict(c, dst, (size_t)e->size, e->data, (size_t)e->stored, ddict)
                   : ZSTD_decompressDCtx(c, dst, (size_t)e->size, e->data, (size_t)e->stored);
  if ((c = __atomic_exchange_n(&spare_dctx, c, __ATOMIC_ACQ_REL))) ZSTD_freeDCtx(c);
  return !ZSTD_isError(r) && r == (size_t)e->size ? 0 : EIO;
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
#ifndef KOH_NOCASE
#include <errno.h>
/* Why key, which isn't packed, can't be found: ENOTDIR when a part before its last names a file, as the kernel
   says, else ENOENT. */
#define KOH_BAD '\001'   /* a key that is KOH_BAD then an errno: the path can't be walked */
static int missing(const char *key) {
  if (key[0] == KOH_BAD) return (unsigned char)key[1];
  char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%s", key);
  for (char *s = strchr(d, '/'); s; s = strchr(s + 1, '/')) {
    *s = 0; int k = kind(d, 0); *s = '/';
    if (k == 1) return ENOTDIR;
    if (!k) break;
  }
  return ENOENT;
}
#endif
