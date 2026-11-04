#!/bin/sh
# Runs inside crate-spike-ruby. Gems installed earlier in /gems; artefacts to /out.
set -e
export PATH=/opt/ruby/bin:$PATH
RB=/b/ruby-4.0.9; cd $RB
mkdir -p /w /tmp; : > /w/static_exts.h; EXTA=""; REG=""; DECL=""
# Compile each native gem's extension to a static archive, read its name from its Makefile.
for conf in $(find /gems/gems -path '*/ext/*' -name extconf.rb | grep -vE "/(json|prism)-"); do
  d=$(dirname $conf); ( cd $d && ruby extconf.rb >/dev/null && make -j8 >/w/make.log 2>&1 || true )
  T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
  OBJS=$(find $d -name '*.o'); [ -n "$OBJS" ] || { echo "no objects for $d"; continue; }
  ar rcs /w/gem_$T.a $OBJS; EXTA="$EXTA /w/gem_$T.a"
  F=$T.so; [ -n "$P" ] && F=$P/$T.so
  DECL="$DECL void Init_$T(void);"; REG="$REG ruby_init_ext(\"$F\", Init_$T);"
  echo "static ext: $F"
done
printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void crate_register_static_exts(void){%s}\n' "$DECL" "$REG" > /w/static_exts.h
INC="-I$RB -I$RB/include -I$RB/.ext/include/$(ruby -e 'print RbConfig::CONFIG["arch"]') -I/w"
gcc -O2 -D_GNU_SOURCE=1 $INC -c /spike/stub.c -o /w/stub.o
gcc -O2 -Wall -c /spike/cvfs.c -o /w/cvfs.o
ALLA=$(find ext -name '*.a' | sort | tr '\n' ' ')
EXTRA=$(ruby -e 'print RbConfig::CONFIG["LIBS"]')
gcc -static -O2 -Wl,--wrap=open,--wrap=openat,--wrap=close,--wrap=stat,--wrap=statx,--wrap=lstat,--wrap=fstatat,--wrap=access,--wrap=eaccess,--wrap=faccessat,--wrap=fopen,--wrap=realpath,--wrap=readlink,--wrap=chdir,--wrap=getcwd,--wrap=opendir,--wrap=fdopendir,--wrap=readdir,--wrap=closedir,--wrap=rewinddir,--wrap=dirfd -o /w/runtime ext/extinit.o /w/stub.o /w/cvfs.o $ALLA $EXTA enc/encinit.o enc/libenc.a enc/libtrans.a libruby-static.a \
  -lssl -lcrypto -lyaml -lz -lsqlite3 $EXTRA -lpthread -lm
strip /w/runtime
ruby /spike/pack.rb /w/code.db /gems /spike/app
cat /w/runtime /w/code.db > /out/myapp
ruby -e 'print [File.size("/w/code.db")].pack("Q<"), "CRATEDB1"' >> /out/myapp
chmod +x /out/myapp; cp /w/runtime /out/runtime
ls -la /w/runtime /w/code.db /out/myapp; file /out/myapp 2>/dev/null || true
