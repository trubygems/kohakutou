/* macOS: Ruby + the code db in a __KOH,__db Mach-O section, so the signature covers it. */
#include <ruby.h>
#include <sqlite3.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <sys/stat.h>
#include <unistd.h>
#include <limits.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include "static_exts.h"
sqlite3 *crate_db; time_t crate_mtime;
void crate_vfs_index(void);
static void die(const char *m){ fprintf(stderr,"crate: %s\n",m); _exit(70); }
static void open_db(void){
  sqlite3 *db; unsigned long n=0; struct stat st; char exe[PATH_MAX]; uint32_t l=sizeof exe;
  unsigned char *m=getsectiondata(&_mh_execute_header,"__KOH","__db",&n);
  if(!m||!n) die("no code db section");
  if(sqlite3_open_v2(":memory:",&db,SQLITE_OPEN_READWRITE,0)) die("sqlite open");
  if(sqlite3_deserialize(db,"main",m,n,n,SQLITE_DESERIALIZE_READONLY)) die("deserialize");
  crate_mtime=(!_NSGetExecutablePath(exe,&l)&&!stat(exe,&st))?st.st_mtime:0; crate_db=db; crate_vfs_index();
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
