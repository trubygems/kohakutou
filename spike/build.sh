#!/bin/sh
# Runs inside the Ruby image. Gems are in /gems, apps in /apps/<name>, binaries go to /out/<name>.
# Each app lists its root gems in /apps/<name>/koh.gems, and any static libraries to answer dlopen
# with in koh.static, see dltable.rb. These live in $KOH_LIBDIR, default /gems/static-libs. Extra link
# flags for a gem's static library go in koh.libs.
#
# Every app gets its own link. A runtime's native code has to match the Ruby files packed with it:
# an app whose closure has no json gem packs stdlib's json, so it needs stdlib's json extension too.
#
# Size options, 1 or 0:
#   KOH_TRIM (default 1)  leave out docs, source maps and other files gems don't run
#   KOH_Z    (default 1)  compress each packed file
#   KOH_MIN  (default 0)  no CJK, EBCDIC, emoji or UTF8-MAC transcoders, nor rarely used stdlib extensions
#   KOH_UPX  (default 0)  compress the runtime with UPX: smaller on disk, more memory
#   KOH_CA   (default 1)  pack the CA bundle, as a binary run on a machine or image without one can't do TLS
#
# APPS limits which apps are built, default all.
set -e
export KOH_TRIM=${KOH_TRIM-1} KOH_Z=${KOH_Z-1}
[ "${KOH_CA-1}" = 1 ] && export KOH_CA_FILE=/etc/ssl/cert.pem
export PATH=/opt/ruby/bin:$PATH
RB=/b/ruby-4.0.9; cd $RB
mkdir -p /w /tmp /out
INC="-I$RB -I$RB/include -I$RB/.ext/include/$(ruby -e 'print RbConfig::CONFIG["arch"]') -I/w"
EXTRA=$(ruby -e 'print RbConfig::CONFIG["LIBS"]')
gcc -O2 -Wall -c /spike/cvfs.c -o /w/cvfs.o

# Stdlib links its extensions statically. A gem providing the same feature replaces stdlib's copy,
# as RubyGems would activate the gem. extinit.c lists them: Ruby renames these Init_ symbols, so
# their names don't match the gem's.
drop_stdlib_ext() {
  sym=$(sed -n "s#.*init(\(Init_[A-Za-z0-9_]*\), \"$1\").*#\1#p" /w/extinit.c)
  [ -n "$sym" ] || return 0
  sed -i "/init($sym, /d" /w/extinit.c
  for a in $ALLA; do
    if nm --defined-only $a 2>/dev/null | grep -q " T $sym\$"; then ALLA=$(echo " $ALLA " | sed "s# $a # #"); fi
  done
  echo "gem replaces stdlib: $1"
}

link_runtime() {  # sets up /w/$1.runtime and /w/$1.skip for the app at $2
  EXTA=""; REG=""; DECL=""; GEMLIBS=""
  : > /w/$1.skip
  cp ext/extinit.c /w/extinit.c
  ALLA=$(find ext -name '*.a' | sort | tr '\n' ' ')
  for g in $(ruby /spike/closure.rb /gems $(cat $2/koh.gems)); do
    [ -d /gems/gems/$g/ext ] || continue
    for conf in $(find /gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/'); do
      d=$(dirname $conf)
      # gem install left a Makefile configured with this gem's build options, so keep it.
      [ -f $d/Makefile ] || ( cd $d && ruby extconf.rb >/dev/null )
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      # Ruby's own parser is prism: its core is inside libruby, so the gem's copy can't be linked with it.
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> /w/$1.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j8 >/w/make.log 2>&1 ) || { tail -30 /w/make.log; echo "make failed: $d"; exit 1; }
      ( cd $d && ar rcs /w/gem_$LIB.a $(sed -n 's/^OBJS = //p' Makefile) )
      EXTA="$EXTA /w/gem_$LIB.a"
      # Whatever the extension links against (nokogiri's libxml2.a and friends) joins the final link.
      for tok in $(sed -n 's/^LIBS = //p' $d/Makefile); do
        case "$tok" in
          *.a|-l*) case " $GEMLIBS " in *" $tok "*) ;; *) GEMLIBS="$GEMLIBS $tok" ;; esac ;;
        esac
      done
      F=$T.so; [ -n "$P" ] && F=$P/$T.so
      DECL="$DECL void Init_$T(void);"; REG="$REG ruby_init_ext(\"$F\", Init_$T);"
      echo "static ext: $F"
    done
  done
  # A static library's own dependencies aren't in the gem's Makefile, so an app lists them in koh.libs.
  [ ! -f $2/koh.libs ] || GEMLIBS="$GEMLIBS $(cat $2/koh.libs)"
  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void crate_register_static_exts(void){%s}\n' "$DECL" "$REG" > /w/static_exts.h

  # Dropping these breaks encoding conversions and the extensions' requires, so an app opts in.
  ENCINIT=enc/encinit.o
  if [ "$KOH_MIN" = 1 ]; then
    for e in objspace coverage pty continuation digest/bubblebabble digest/rmd160; do drop_stdlib_ext $e; done
    sed -E '/init_trans\((big5|chinese|ebcdic|emoji[a-z0-9_]*|gb18030|gbk|iso2022|japanese[a-z_]*|korean|utf8_mac)\)/d' enc/encinit.c > /w/encinit_min.c
    gcc -O2 $INC -Ienc -c /w/encinit_min.c -o /w/encinit_min.o
    ENCINIT=/w/encinit_min.o
  fi
  gcc -O2 $INC -c /w/extinit.c -o /w/extinit.o
  gcc -O2 $INC -c /spike/stub.c -o /w/stub.o
  DLOBJ=""; DLWRAP=""; DLLIBS=""
  if [ -f $2/koh.static ]; then
    ruby /spike/dltable.rb /w/$1.dltable.c ${KOH_LIBDIR:-/gems/static-libs} nm < $2/koh.static
    gcc -O2 -Wall -c /spike/cdl.c -o /w/cdl.o
    gcc -O2 -w -c /w/$1.dltable.c -o /w/$1.dltable.o
    DLOBJ="/w/cdl.o /w/$1.dltable.o"; DLWRAP=",--wrap=dlopen,--wrap=dlsym,--wrap=dlerror,--wrap=dlclose"
    # A shared library would keep its own symbols to itself, and these need that too: libpact_ffi holds
    # an Oniguruma that shares names, not structs, with the Onigmo in Ruby. So each library becomes one
    # object where only the table's symbols stay global.
    : > /w/$1.static.rsp
    sed "s/^/-u /" /w/$1.dltable.c.syms >> /w/$1.static.rsp
    for l in $(awk "!/^#/ {print \$1}" $2/koh.static); do echo "${KOH_LIBDIR:-/gems/static-libs}/lib$l.a" >> /w/$1.static.rsp; done
    ld -r -o /w/$1.static.o @/w/$1.static.rsp
    objcopy --keep-global-symbols=/w/$1.dltable.c.syms /w/$1.static.o
    DLLIBS="/w/$1.static.o -Wl,--gc-sections,--eh-frame-hdr"
  fi
  gcc -static -O2 -Wl,--wrap=open,--wrap=openat,--wrap=close,--wrap=stat,--wrap=statx,--wrap=lstat,--wrap=fstatat,--wrap=access,--wrap=eaccess,--wrap=faccessat,--wrap=fopen,--wrap=realpath,--wrap=readlink,--wrap=chdir,--wrap=getcwd,--wrap=opendir,--wrap=fdopendir,--wrap=readdir,--wrap=closedir,--wrap=rewinddir,--wrap=dirfd$DLWRAP -o /w/$1.runtime /w/extinit.o /w/stub.o /w/cvfs.o $DLOBJ $ALLA \
    -Wl,--start-group $EXTA $GEMLIBS $DLLIBS -Wl,--end-group $ENCINIT enc/libenc.a enc/libtrans.a libruby-static.a \
    -lssl -lcrypto -lyaml -lz -lsqlite3 $EXTRA -lpthread -lm
  strip /w/$1.runtime
  if [ "$KOH_UPX" = 1 ]; then upx -q --best /w/$1.runtime >/dev/null; fi
}

for app in /apps/*/; do
  name=$(basename $app)
  [ -f $app/koh.gems ] || continue
  case " ${APPS:-$name} " in *" $name "*) ;; *) continue ;; esac
  echo "== $name"
  link_runtime $name ${app%/}
  ruby /spike/pack.rb /w/$name.db /gems ${app%/} /w/$name.skip
  cat /w/$name.runtime /w/$name.db > /out/$name
  ruby -e 'print [File.size(ARGV[0])].pack("Q<"), "CRATEDB1"' /w/$name.db >> /out/$name
  chmod +x /out/$name
done
ls -la /w/*.runtime /w/*.db /out
