#!/bin/sh
# Runs inside the Ruby image. Gems are in /gems, apps in /apps/<name>, binaries go to /out/<name>.
# Each app lists its root gems in /apps/<name>/koh.gems, and any static libraries to answer dlopen
# with in koh.static, see lib/kohakutou/dltable.rb. These live in $KOH_LIBDIR, default /gems/static-libs. Extra link
# flags for a gem's static library go in koh.libs.
#
# An app with native code of its own gets its own link, and any other can use the prebuilt runtime at
# /opt/koh-runtime if there is one. A runtime's native code has to match the Ruby files packed with it:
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
PACK_OPTS=""
[ "${KOH_TRIM-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --trim"
[ "${KOH_Z-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --compress"
[ "${KOH_CA-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --ca-file /etc/ssl/cert.pem"
[ "${KOH_DEBUG-0}" != 1 ] || PACK_OPTS="$PACK_OPTS --debug"
export PATH=/opt/ruby/bin:$PATH
sh /koh/platform/hold-gems.sh /gems
. /koh/platform/shadow-exts.sh
RB=/b/ruby-$(ruby -e 'print RUBY_VERSION'); cd $RB
mkdir -p /w /tmp /out
INC="-I$RB -I$RB/include -I$RB/.ext/include/$(ruby -e 'print RbConfig::CONFIG["arch"]') -I/w"
EXTRA=$(ruby -e 'print RbConfig::CONFIG["LIBS"]')
gcc -O2 -Wall -c /koh/runtime/vfs.c -o /w/vfs.o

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
  for g in $(ruby /koh/exe/koh closure /gems $(cat $2/koh.gems)); do
    [ -d /gems/gems/$g/ext ] || continue
    for conf in $(find /gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/' | LC_ALL=C sort); do
      d=$(dirname $conf)
      # gem install left a Makefile configured with this gem's build options, so keep it.
      [ -f $d/Makefile ] || ( cd $d && ruby extconf.rb >/dev/null )
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      # The VFS links libsqlite3; a gem vendoring its own would put a second copy, and second symbols, in the binary.
      if [ "$T" = sqlite3_native ] && ! grep -q '^LIBS = .*-lsqlite3' $d/Makefile; then
        echo "$g builds its own SQLite. Install it with -- --enable-system-libraries so it shares the runtime's."; exit 1
      fi
      # Ruby's own parser is prism: its core is inside libruby, so the gem's copy can't be linked with it.
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> /w/$1.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j8 >/w/make.log 2>&1 ) || { tail -30 /w/make.log; echo "make failed: $d"; exit 1; }
      ( cd $d && rm -f /w/gem_$LIB.a && ar rcs /w/gem_$LIB.a $(sed -n 's/^OBJS = //p' Makefile) )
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
  libs=$2/koh.libs.linux; [ -f $libs ] || libs=$2/koh.libs
  [ ! -f $libs ] || GEMLIBS="$GEMLIBS $(eval echo "$(grep -v '^#' $libs)")"
  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void koh_register_static_exts(void){%s}\n' "$DECL" "$REG" > /w/static_exts.h

  # Dropping these breaks encoding conversions and the extensions' requires, so an app opts in.
  ENCINIT=enc/encinit.o
  if [ "$KOH_MIN" = 1 ]; then
    for e in objspace coverage pty continuation digest/bubblebabble digest/rmd160; do drop_stdlib_ext $e; done
    sed -E '/init_trans\((big5|chinese|ebcdic|emoji[a-z0-9_]*|gb18030|gbk|iso2022|japanese[a-z_]*|korean|utf8_mac)\)/d' enc/encinit.c > /w/encinit_min.c
    gcc -O2 $INC -Ienc -c /w/encinit_min.c -o /w/encinit_min.o
    ENCINIT=/w/encinit_min.o
  fi
  shadow_exts "ruby /koh/exe/koh" /w $1 linux $2 /gems "$RB" $([ "$KOH_MIN" != 1 ] || echo --min)
  gcc -O2 $INC -c /w/extinit.c -o /w/extinit.o
  gcc -O2 $INC -c /koh/runtime/stub.c -o /w/stub.o
  DLOBJ=""; DLWRAP=""; DLLIBS=""
  if [ -f $2/koh.static ]; then
    ruby /koh/exe/koh dltable /w/$1.dltable.c ${KOH_LIBDIR:-/gems/static-libs} nm < $2/koh.static
    gcc -O2 -Wall -c /koh/runtime/cdl.c -o /w/cdl.o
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
  # Every __wrap_ that runtime/vfs.c defines, so a new wrapper can't be left out of the link.
  VFSWRAP=$(nm -g /w/vfs.o | sed -n 's/.* T __wrap_\(.*\)/--wrap=\1/p' | LC_ALL=C sort | paste -sd, -)
  gcc -static -O2 -Wl,$VFSWRAP$DLWRAP -o /w/$1.runtime /w/extinit.o /w/stub.o /w/vfs.o $DLOBJ $ALLA \
    -Wl,--start-group $EXTA $GEMLIBS $DLLIBS -Wl,--end-group $ENCINIT enc/libenc.a enc/libtrans.a libruby-static.a \
    -lssl -lcrypto -lyaml -lz -lsqlite3 $EXTRA -lpthread -lm
  strip /w/$1.runtime
  if [ "$KOH_UPX" = 1 ]; then upx -q --best /w/$1.runtime >/dev/null; fi
}

# The prebuilt runtime holds every extension in Ruby and no gem's, so it's what a link would produce
# for an app with no native code of its own. The packer says why not, which explains the link in the log.
prebuilt_fits() {  # for the app at $1
  [ -f /opt/koh-runtime ] && [ "$KOH_MIN" != 1 ] && [ "$KOH_UPX" != 1 ] || return 1
  ruby /koh/exe/koh fits --gems /gems --app $1
}

for app in /apps/*/; do
  name=$(basename $app)
  [ -f $app/koh.gems ] || continue
  case " ${APPS:-$name} " in *" $name "*) ;; *) continue ;; esac
  echo "== $name"
  if prebuilt_fits ${app%/}; then
    echo "prebuilt runtime"
    cp /opt/koh-runtime /w/$name.runtime; : > /w/$name.skip
  else
    link_runtime $name ${app%/}
  fi
  # The runtime layer stops here: it packs nothing.
  [ "$KOH_RUNTIME_ONLY" != 1 ] || continue
  ruby /koh/exe/koh pack --gems /gems --app ${app%/} --out /w/$name.db --skip-file /w/$name.skip $PACK_OPTS
  [ ! -f $app/koh.dbsql ] || sqlite3 /w/$name.db < $app/koh.dbsql  # a test changing what's packed
  ruby /koh/exe/koh join /w/$name.runtime /w/$name.db /out/$name
done
[ "$KOH_RUNTIME_ONLY" = 1 ] || ls -la /w/*.runtime /w/*.db /out
