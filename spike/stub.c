/* Ruby + SQLite code db appended to the executable. Ruby sees the db as a read-only filesystem. */
#define _GNU_SOURCE
#include <ruby.h>
#include <sqlite3.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "static_exts.h"
sqlite3 *crate_db; time_t crate_mtime;
void crate_vfs_index(void);
static void die(const char *m){ fprintf(stderr,"crate: %s\n",m); _exit(70); }
static void open_db(void){
  sqlite3 *db;
  int fd=open("/proc/self/exe",O_RDONLY); struct stat st; if(fd<0||fstat(fd,&st)) die("cannot open self");
  unsigned char *m=mmap(0,st.st_size,PROT_READ|PROT_WRITE,MAP_PRIVATE,fd,0); if(m==MAP_FAILED) die("mmap");
  if(st.st_size<16||memcmp(m+st.st_size-8,"CRATEDB1",8)) die("no code db appended");
  unsigned long long n; memcpy(&n,m+st.st_size-16,8);
  if(sqlite3_open_v2(":memory:",&db,SQLITE_OPEN_READWRITE,0)) die("sqlite open");
  if(sqlite3_deserialize(db,"main",m+st.st_size-16-n,n,n,SQLITE_DESERIALIZE_READONLY)) die("deserialize");
  crate_mtime=st.st_mtime; crate_db=db; crate_vfs_index();
}
int main(int argc,char **argv){
  ruby_sysinit(&argc,&argv);
  RUBY_INIT_STACK;
  ruby_init();
  open_db();
  crate_register_static_exts();
  char **o=calloc(argc+7,sizeof(char*)); int c=0;
  o[c++]=argv[0]; o[c++]="--disable=gems"; o[c++]="--disable=rubyopt";
  o[c++]="-r"; o[c++]="/__crate__/__boot.rb"; o[c++]="/__crate__/app/main.rb";
  for(int i=1;i<argc;i++) o[c++]=argv[i];
  return ruby_run_node(ruby_options(c,o));
}
