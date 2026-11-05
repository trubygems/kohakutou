/* Windows: Ruby + the code db in a PE section of its own, so an Authenticode signature covers it. */
#include <ruby.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include "static_exts.h"
sqlite3 *crate_db;
void crate_vfs_index(void);
extern unsigned char koh_db[], koh_db_end[];
static void die(const char *m){ fprintf(stderr,"crate: %s\n",m); _exit(70); }
static void open_db(void){
  sqlite3 *db; long long n=koh_db_end-koh_db;
  if(n<=0) die("no code db section");
  if(sqlite3_open_v2(":memory:",&db,SQLITE_OPEN_READWRITE,0)) die("sqlite open");
  if(sqlite3_deserialize(db,"main",koh_db,n,n,SQLITE_DESERIALIZE_READONLY)) die("deserialize");
  crate_db=db; crate_vfs_index();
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
