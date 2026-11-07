/* Windows: Ruby + the code db in a PE section of its own, so an Authenticode signature covers it. lib/kohakutou/pe.rb
   adds the section, so this finds it from the image's headers rather than from a symbol. */
#include <ruby.h>
#include <windows.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#include "static_exts.h"
sqlite3 *koh_vfs_db;
void koh_vfs_index(void);
static void die(const char *m){ fprintf(stderr,"kohakutou: %s\n",m); _exit(70); }
static void open_db(void){
  sqlite3 *db; unsigned char *base=(unsigned char *)GetModuleHandleW(0), *data=0; long long n=0;
  IMAGE_NT_HEADERS *nt=(IMAGE_NT_HEADERS *)(base+((IMAGE_DOS_HEADER *)base)->e_lfanew);
  IMAGE_SECTION_HEADER *s=IMAGE_FIRST_SECTION(nt);
  for(int i=0;i<nt->FileHeader.NumberOfSections;i++)
    if(!memcmp(s[i].Name,".kohdb\0",8)){ data=base+s[i].VirtualAddress; n=s[i].Misc.VirtualSize; }
  if(n<72) die("no code db section");
  { unsigned long expected = (unsigned long)data[68] << 24 | (unsigned long)data[69] << 16 | (unsigned long)data[70] << 8 | (unsigned long)data[71];
    unsigned long got = crc32(0, data, 68);
    got = crc32(got, data + 72, n - 72);
    if(got != expected) die("the packed database is damaged: its checksum doesn't match"); }
  if(sqlite3_open_v2(":memory:",&db,SQLITE_OPEN_READWRITE,0)) die("sqlite open");
  if(sqlite3_deserialize(db,"main",data,n,n,SQLITE_DESERIALIZE_READONLY)) die("deserialize");
  koh_vfs_db=db; koh_vfs_index();
}
static int koh_vfs_has(const char *key) {
  sqlite3_stmt *q; int r = 0;
  if (sqlite3_prepare_v2(koh_vfs_db, "select count(*) from files where path=?1", -1, &q, 0) == SQLITE_OK) {
    sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
    if (sqlite3_step(q) == SQLITE_ROW) r = sqlite3_column_int(q, 0) > 0;
    sqlite3_finalize(q);
  }
  return r;
}

/* As in runtime/stub.c: when packed with koh.selfruby, this binary can act as Ruby. */
static int as_ruby(void) {
  wchar_t w[32768]; char self[98304];
  if (!koh_vfs_has("__self_ruby")) return 0;
  if (!GetModuleFileNameW(0, w, 32768) || !WideCharToMultiByte(CP_UTF8, 0, w, -1, self, sizeof self, 0, 0)) return 0;
  const char *k = getenv("KOH_RUBY");
  int same = k && _stricmp(k, self) == 0;
  SetEnvironmentVariableA("KOH_RUBY", self);
  return same;
}

int main(int argc,char **argv){
  ruby_sysinit(&argc,&argv);
  RUBY_INIT_STACK;
  ruby_init();
  open_db();
  /* What koh builds from. Ruby's own names can't say, as to Ruby the script is /__koh__/app/main.rb. */
  { wchar_t w[32768]; char self[98304];
    if(!GetModuleFileNameW(0,w,32768)||!WideCharToMultiByte(CP_UTF8,0,w,-1,self,sizeof self,0,0)) die("can't find this binary");
    rb_define_global_const("KOH_EXE",rb_obj_freeze(rb_utf8_str_new_cstr(self))); }
  koh_register_static_exts();
  int ruby = as_ruby();
  char **o=calloc(argc+7,sizeof(char*)); int c=0;
  o[c++]=argv[0]; o[c++]="--disable=gems"; o[c++]="--disable=rubyopt";
  o[c++]="-r"; o[c++]="/__koh__/__boot.rb";
  if (!ruby) o[c++]="/__koh__/app/main.rb";
  for(int i=1;i<argc;i++) o[c++]=argv[i];
  return ruby_run_node(ruby_options(c,o));
}
