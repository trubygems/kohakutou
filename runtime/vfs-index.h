/* The part of the VFS that doesn't depend on the platform, included by runtime/vfs.c and platform/windows/vfs.c:
   normalising a path to a db key, checking the db's format, and the index of every packed file and directory.
   The includer defines KOH_KEY_MAX, the longest key, and KOH_NOCASE where keys compare ignoring ASCII case, as NTFS
   does by default. It provides koh_vfs_db, and calls build_index from its koh_vfs_index. */
#include <ctype.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#define KOH_DB_FORMAT 1   /* lib/kohakutou/version.rb writes this as the db's user_version */

extern sqlite3 *koh_vfs_db;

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
typedef struct { char *p; long long size; int k; long kid, sib; } E;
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
static void unreadable(void) { fprintf(stderr, "kohakutou: the packed database is unreadable: %s\n", sqlite3_errmsg(koh_vfs_db)); _exit(70); }
static void check_format(void) {
  sqlite3_stmt *q; int have = -1;
  if (sqlite3_prepare_v2(koh_vfs_db, "pragma user_version", -1, &q, 0) != SQLITE_OK) unreadable();
  if (sqlite3_step(q) == SQLITE_ROW) have = sqlite3_column_int(q, 0);
  sqlite3_finalize(q);
  if (have < 0) unreadable();
  if (have != KOH_DB_FORMAT) {
    fprintf(stderr, "kohakutou: the packed code is format %d, but this runtime reads format %d. Pack the app again with this version.\n", have, KOH_DB_FORMAT);
    _exit(70);
  }
}
static void link_kid(E *e, const char *p) {
  const char *s = strrchr(p, '/'); long *head = &root_kid;
  if (s) { char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - p), p); head = &slot(d)->kid; }
  e->sib = *head; *head = (long)(e - tab);
}
static void build_index(void) {
  sqlite3_stmt *q; size_t n = 0, cap = 64;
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
    char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%s", p);
    for (char *s = strrchr(d, '/'); s; s = strrchr(d, '/')) {
      *s = 0; E *x = slot(d);
      if (x->p) break;
      if (!(x->p = strdup(d))) oom();
      x->k = 2; x->kid = -1;
    }
  }
  sqlite3_finalize(q);
  /* Linked once every directory exists. A path below a file is ignored, as it can't be reached. */
  for (size_t i = 0; i < tcap; i++) if (tab[i].p) {
    const char *s = strrchr(tab[i].p, '/');
    if (s) { char d[KOH_KEY_MAX]; snprintf(d, sizeof d, "%.*s", (int)(s - tab[i].p), tab[i].p); if (slot(d)->k != 2) continue; }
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
