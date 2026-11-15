/* Ruby + the SQLite code db, for Linux and macOS. Ruby sees the db as a read-only filesystem at /__koh__.
   On Linux the db is appended to the executable; on macOS it's a __KOH,__db Mach-O section, so the signature
   covers it. Windows has its own, in platform/windows/stub.c. */
#define _GNU_SOURCE
#include <ruby.h>
#include <sqlite3.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <zlib.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#else
#include <sys/auxv.h>
#include <sys/mman.h>
#endif
#include "static_exts.h"
sqlite3 *koh_vfs_db; time_t koh_vfs_mtime;
void koh_vfs_index(void);
int koh_vfs_has(const char *key);
static char self[PATH_MAX];
static void die(const char *m){ fprintf(stderr,"kohakutou: %s\n",m); _exit(70); }
static void use_db(unsigned char *m,unsigned long long n,time_t mtime){
  sqlite3 *db; unsigned long expected, got;
  if(n < 72) die("no code db");
  expected = (unsigned long)m[68] << 24 | (unsigned long)m[69] << 16 | (unsigned long)m[70] << 8 | (unsigned long)m[71];
  /* The code signature on Apple silicon covers the section, but only from when it was signed: a database damaged
     before that is signed as it is, so the CRC runs there too. It touches every page at start, and KOH_VERIFY=0
     skips it where the signature is checked anyway. */
#if defined(__APPLE__) && defined(__arm64__)
  const char *verify = getenv("KOH_VERIFY");
  if (!(verify && !strcmp(verify, "0")))
#endif
  {
    got = crc32(0, m, 68);
    got = crc32(got, m + 72, n - 72);
    if (got != expected) die("the packed database is damaged: its checksum doesn't match");
  }
  if(sqlite3_open_v2(":memory:",&db,SQLITE_OPEN_READWRITE,0)) die("sqlite open");
  if(sqlite3_deserialize(db,"main",m,n,n,SQLITE_DESERIALIZE_READONLY)) die("deserialize");
  koh_vfs_mtime=mtime; koh_vfs_db=db; koh_vfs_index();
}
#ifdef __APPLE__
static void open_db(const char *argv0){
  unsigned long n=0; struct stat st; char p[PATH_MAX]; uint32_t l=sizeof p; (void)argv0;
  unsigned char *m=getsectiondata(&_mh_execute_header,"__KOH","__db",&n);
  if(!m||!n) die("no code db section");
  /* It may be relative, or go through a symlink. */
  if(!_NSGetExecutablePath(p,&l)&&!realpath(p,self)) strlcpy(self,p,sizeof self);
  use_db(m,n,(self[0]&&!stat(self,&st))?st.st_mtime:0);
}
#else
/* /proc may not be there, as in a chroot or a minimal sandbox. The kernel passes the path it ran too. */
static int open_self(const char *argv0){
  ssize_t n=readlink("/proc/self/exe",self,sizeof self-1);
  if(n>0) self[n]=0;
  int fd=open("/proc/self/exe",O_RDONLY|O_CLOEXEC);
  if(fd>=0) return fd;
  const char *e=(const char *)getauxval(AT_EXECFN);
  if(!e||!realpath(e,self)) { if(!realpath(argv0,self)) return -1; }
  return open(self,O_RDONLY|O_CLOEXEC);
}
static void open_db(const char *argv0){
  int fd=open_self(argv0); struct stat st; if(fd<0||fstat(fd,&st)) die("cannot open its own executable");
  if(st.st_size<16) die("no code db appended");
  unsigned char *m=mmap(0,st.st_size,PROT_READ,MAP_PRIVATE,fd,0); if(m==MAP_FAILED) die("cannot map its own executable");
  close(fd);
  if(memcmp(m+st.st_size-8,"KOHAKUDB",8)) die("no code db appended");
  unsigned long long n; memcpy(&n,m+st.st_size-16,8);
  if(n==0||n>(unsigned long long)st.st_size-16) die("the code db's recorded size doesn't fit this file, so it's truncated or damaged");
  use_db(m+st.st_size-16-n,n,st.st_mtime);
}
#endif
/* An app packed with koh.selfruby has RbConfig.ruby point at this binary, and a run of it from the app
   itself acts as Ruby. KOH_RUBY says which binary that is: it's set for children, so it only counts here if
   it names this file. It's opt-in because it lets the environment run code, as RUBYOPT would. */
static int as_ruby(void){
  if(!koh_vfs_has("__self_ruby")) return 0;
  const char *k=getenv("KOH_RUBY"); struct stat a,b;
  int same=k&&!stat(k,&a)&&!stat(self,&b)&&a.st_dev==b.st_dev&&a.st_ino==b.st_ino;
  setenv("KOH_RUBY",self,1);
  return same;
}
int main(int argc,char **argv){
  ruby_sysinit(&argc,&argv);
  RUBY_INIT_STACK;
  ruby_init();
  open_db(argv[0]);
  /* What koh builds from, without needing /proc, or anything at all on macOS. Ruby's own names can't say, as to Ruby
     the script is /__koh__/app/main.rb. */
  rb_define_global_const("KOH_EXE",rb_obj_freeze(rb_str_new_cstr(self)));
  koh_register_static_exts();
  int ruby=as_ruby();
  char **o=calloc(argc+7,sizeof(char*)); int c=0;
  if(!o) die("out of memory");
  o[c++]=argv[0]; o[c++]="--disable=gems"; o[c++]="--disable=rubyopt";
  o[c++]="-r"; o[c++]="/__koh__/__boot.rb";
  if(!ruby) o[c++]="/__koh__/app/main.rb";
  for(int i=1;i<argc;i++) o[c++]=argv[i];
  return ruby_run_node(ruby_options(c,o));
}
