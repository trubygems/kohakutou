#!/bin/bash
# Windows build, run in an MSYS2 CLANGARM64 shell for KOH_ARCH (see env.sh), after ./build-ruby.sh or ../native-layers.sh ensure.
# Binaries go to $KOH_WORK/out. Takes KOH_TRIM, KOH_Z, KOH_CA and KOH_DEBUG as ../linux/build.sh does, and APPS, default "client broker pactffi".
#
# What differs from ../linux/build.sh:
# - The wrapped functions are kernel32 imports rather than libc, see vfs.c.
# - The database goes in a PE section, as data after the image can't be signed cleanly: see lib/kohakutou/pe.rb.
#
# KOH_RUNTIME_ONLY=1 links with no database, for that to add to. See build-runtime.sh.
HERE=$(cd "$(dirname "$0")" && pwd -W); K=$(cd "$HERE/../.." && pwd -W); A=$(cygpath -m "${KOH_APPS:-$K/examples/pact_broker}"); PACK="ruby $K/exe/koh"
M=$(cygpath -m "${KOH_WORK:-$HOME/koh}")
PACK_OPTS="--skip-ext dll,exe,lib,def"
[ "${KOH_TRIM-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --trim"
[ "${KOH_Z-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --compress"
[ "${KOH_CA-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --ca-file $(cygpath -m $MINGW_PREFIX/etc/ssl/cert.pem)"
[ "${KOH_DEBUG-0}" != 1 ] || PACK_OPTS="$PACK_OPTS --debug"
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
# A runner may point these at a file only its own shell can see; this MSYS2 has its own /tmp and its own CA bundle.
unset SSL_CERT_FILE CURL_CA_BUNDLE
. "$(cygpath -u "$HERE")/env.sh"
export PATH=$(cygpath -u "$M")/ruby/bin:$KOH_PATH:/usr/bin:$PATH
set -e
set -x
echo 'ruby eval test:'; ruby -e 'puts :ok' || true
RB=$(ls -d "$M"/ruby-* | head -1)
LIBRUBY=$(ruby -r rbconfig -e 'print RbConfig::CONFIG["LIBRUBY_A"]')
echo "ruby interpreter:"; command -v ruby || true; ruby -v || true
echo "ruby dependencies:"
cygcheck "$M/ruby/bin/ruby.exe" 2>&1 | head -40 || true
echo "mingw bin on PATH:"
command -v $CC || true
W=$M/w; L=$M/static-libs; mkdir -p $W $M/out
bash $HERE/install-gems.sh
cd $RB
ARCH=$(ruby -r rbconfig -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$ARCH -I$W"  # not include/ruby: its io.h would shadow the CRT's
# Without these the headers say dllimport, and lld won't pull such a symbol out of a static library.
STATIC_DEFS="-DLIBXML_STATIC -DLIBXSLT_STATIC -DLIBEXSLT_STATIC -DYAML_DECLARE_STATIC"
$CC -O2 -Wall -c $HERE/vfs.c -o $W/vfs.o
# Every __wrap_ that vfs.c defines, as on Linux, so a new wrapper can't be left out of the link.
WRAPS=$(llvm-nm -g $W/vfs.o | sed -n 's/.* [TD] __wrap_\(.*\)/-Wl,--wrap=\1/p' | LC_ALL=C sort | tr '\n' ' ')
[ -n "$WRAPS" ] || { echo "vfs.o defines no wrappers"; exit 1; }
build_app() {
  name=$1; app=$A/$1
  # Builds the gems' extensions and writes extinit.c, static_exts.h, $name.skip and ALLA, EXTA and GEMLIBS.
  KOH_LIBDIR=${KOH_LIBDIR:-} STATIC_DEFS="$STATIC_DEFS" $PACK exts --gems $M/gems --app $app --work $W --ruby-build "$RB" --os windows --name $name
  . $W/$name.exts.rsp
  $CC -O2 $INC -c $W/extinit.c -o $W/extinit.o
  $CC -O2 $INC -c $HERE/stub.c -o $W/stub.o
  DLOBJ=""; DLWRAP=""; DLLIBS=""; RENAMED=""
  if [ -f $app/koh.static ]; then
    $PACK dltable $W/$name.dltable.c $L llvm-nm < $app/koh.static
    tr -d "\r" < $W/$name.dltable.c.syms > $W/$name.syms
    $CC -O2 -Wall -c $K/runtime/cdl.c -o $W/cdl.o
    $CC -O2 -w -c $W/$name.dltable.c -o $W/$name.dltable.o
    $CC -O2 -Wall -c $HERE/msvcshim.c -o $W/msvcshim.o
    DLOBJ="$W/cdl.o $W/msvcshim.o $W/$name.dltable.o"
    DLWRAP="-Wl,--wrap=__imp_LoadLibraryExA -Wl,--wrap=__imp_GetProcAddress -Wl,--wrap=__imp_FreeLibrary"
    # A library can bundle a dependency Ruby also defines. lld has no relocatable link to hide it with,
    # and llvm-objcopy rejects these MSVC archives, so whatever both define is renamed on Ruby's side.
    OURS="$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY"
    llvm-nm -gj --defined-only $OURS 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u > $W/$name.ours
    : > $W/$name.rename
    for l in $(awk "!/^#/ {print \$1}" $app/koh.static | tr -d "\r"); do
      lib=$L/$l.lib; [ -f "$lib" ] || lib=$L/lib$l.a
      llvm-nm -gj --defined-only "$lib" 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u | LC_ALL=C comm -12 - $W/$name.ours | sed "s/.*/& koh_ruby_&/" >> $W/$name.rename
      DLLIBS="$DLLIBS $lib"
    done
    echo "$(wc -l < $W/$name.rename) symbols renamed in Ruby"
    mkdir -p $W/rn; RENAMED=""
    for a in $OURS; do
      o=$W/rn/$(echo $a | tr /: __); llvm-objcopy --redefine-syms=$W/$name.rename $a $o; RENAMED="$RENAMED $o"
    done
    # An MSVC library asks for this by name. mingw-w64 calls the same aliases moldname.
    cp "$(cygpath -u "$($CC -print-file-name=libmoldname.a)")" $W/libOLDNAMES.a
    DLLIBS="-L$W $DLLIBS -lbcrypt -lntdll -luserenv -lsecur32 -lncrypt -lole32 -loleaut32 -liphlpapi -lshell32 -lpsapi -lpdh -lpowrprof -lnetapi32 -lsynchronization -lruntimeobject"
  fi
  $CC -O2 -static -fuse-ld=lld $WRAPS $DLWRAP -Wl,--gc-sections -s -o $W/$name.linked.exe \
    -L$KOH_DEPS_W/lib $W/vfs.o $DLOBJ $W/extinit.o $W/stub.o ${RENAMED:-$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY} -Wl,--start-group $GEMLIBS -Wl,--end-group $DLLIBS \
    -lssl -lcrypto -lyaml -lzstd -lz -lffi -lgmp -liconv -llzma $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lcrypt32 -lws2_32 -luser32 -ladvapi32 -lm
  if [ "${KOH_RUNTIME_ONLY-0}" = 1 ]; then
    cp $W/$name.linked.exe $M/out/$name.exe
  else
    $PACK pack --gems $M/gems --app $app --out $W/$name.db --skip-file $W/$name.skip $PACK_OPTS
    if [ -f "$app/koh.dbpatch" ]; then ruby -I"$K/lib" "$app/koh.dbpatch" "$W/$name.db"; fi
    $PACK join $W/$name.linked.exe $W/$name.db $M/out/$name.exe
  fi
  ls -la $M/out/$name.exe; ldd $M/out/$name.exe
}
for a in ${APPS:-client broker pactffi}; do build_app $a; done
