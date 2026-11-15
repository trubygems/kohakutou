#!/bin/bash
# Static Ruby for ./build.sh, in an MSYS2 CLANGARM64 shell, under $KOH_WORK (default ~/koh). KOH_ARCH=x64 cross-builds
# x64 with llvm-mingw, see env.sh: configure is told the C runtime, as its own check needs GNU sed.
# Needs: pacman -S --needed mingw-w64-clang-aarch64-{clang,lld,llvm,openssl,zlib,libyaml,sqlite3,libffi,gmp,pkgconf,libxml2,libxslt,ca-certificates} make tar patch diffutils curl
#
# These stop stock Ruby (found on 4.0.9) building like this with LLVM on arm64, patched below:
# - ruby.exp's rule needs dllwrap, which LLVM doesn't have, and a static link doesn't use the file.
# - clang rejects a redeclaration in ext/digest/digest.c.
# - Bundled gems link the import library of a shared Ruby, even when Ruby is static. It can be made
#   from the static library, so the first make fails at the gems, and the second finishes.
# - On 3.4, configure doesn't find clock_gettime, but mingw's headers define CLOCK_REALTIME, so process.c
#   uses variables it only declares when the function was found. Ruby 4.0 settled this by always using its
#   own versions under another name, so do the same.
# - Native Ruby reads the /c/Users/... prefix as C:\c\Users\..., so 3.4 installs where nothing looks. Ruby 4.0's
#   configure already moves the prefix to DESTDIR, where MSYS2 converts it on the command line; 3.4 needs asking.
# - win32-registry's gemspec also claims win32/resolv, which doesn't use the registry, and depends on fiddle, which
#   isn't built. So requiring win32/resolv raises a LoadError. On 4.0 resolv catches it and quietly loses the system's
#   hosts file and DNS settings. On 3.4 RubyGems' copy of resolv doesn't, and RubyGems reports that as an uninitialized
#   Gem::Commands::InstallCommand. Removing the gemspec leaves win32/resolv as plain stdlib, in the binaries too.
# - On 3.4, configure misses getuid and friends, which win32.c defines, and forces tgamma off for all of mingw rather
#   than just x64, though clang's math.h declares it. So ruby/missing.h redeclares them all as dllimport. clang warns,
#   and mkmf checks flags with -Werror, so every flag check fails in every gem, dropping -O2 and any -I. Ruby 4.0 sets
#   these in configure, so do the same. Configure also forces round and tgamma off for x64 on every series; UCRT has
#   both, so those lines go too and the checks run.
# - 3.4 builds win32ole into every binary, and the link has no OLE libraries. On 4.0 it's a bundled gem, so isn't linked,
#   and only Sequel's ADO adapter uses it, so leave it out and have both ship the same extensions.
# - On x64, configure forces __builtin_setjmp, and clang's restores too little: after a raise, rb_vm_exec's locals are
#   garbage and miniruby crashes generating builtin_binary. MSYS2's own package asks for setjmp, so do the same.
# make install then stops unpacking bundled gems. Ruby and stdlib are installed by then, and gem
# runs from the source tree's bin/.
KOH_RUBY_SERIES=${KOH_RUBY_SERIES:-4.0}; PINS=$(cd "$(dirname "$0")/.." && pwd)/ruby-versions
V=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2 }' "$PINS"); SHA=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $3 }' "$PINS")
[ -n "$V" ] || { echo "KOH_RUBY_SERIES=$KOH_RUBY_SERIES isn't in platform/ruby-versions"; exit 1; }
M=$(cygpath -u "${KOH_WORK:-$HOME/koh}"); mkdir -p $M
. "$(dirname "$0")/env.sh"; export PATH=$KOH_PATH:$PATH
cd $M
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
# A runner may point these at a file only its own shell can see; this MSYS2 has its own /tmp and its own CA bundle.
unset SSL_CERT_FILE CURL_CA_BUNDLE
set -e
# Every step logs to a file; on failure the tail goes to the CI log, as a bare `set -e` exit says nothing.
fail() { tail -40 "$1"; echo "$2 failed"; exit 1; }
# Gitea shows nothing from a killed or hung step, so name the step and show the newest log on any failure,
# and print a line every minute so a long step is told from a dead one.
STEP=start
trap 'rc=$?; kill $HB 2>/dev/null; [ $rc -eq 0 ] || { echo "exit $rc during: $STEP"; L=$(ls -t $M/*.log 2>/dev/null | head -1); [ -z "$L" ] || tail -40 "$L"; }' EXIT
while sleep 60; do echo "[$(date +%T)] still running, newest log: $(ls -t $M/*.log 2>/dev/null | head -1)"; done & HB=$!
echo "building $KOH_ARCH in $M"
koh_fetch_x64
[ -d ruby-$V ] || { curl -fsSL https://cache.ruby-lang.org/pub/ruby/$KOH_RUBY_SERIES/ruby-$V.tar.gz -o r.tgz; echo "$SHA  r.tgz" | sha256sum -c - || exit 1; tar xzf r.tgz --exclude='*/test/*'; }
cd ruby-$V
echo "configure"; STEP=configure
perl -ni -e 'print unless /^\s*ac_cv_func_(round|tgamma)=no$/' configure
SETJMP=; [ "$KOH_ARCH" != x64 ] || SETJMP=--with-setjmp-type=setjmp
./configure --prefix=/. --with-destdir=$M/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp \
  --with-out-ext=gdbm,readline,dbm,fiddle,win32ole CC=$CC CXX=$CXX $CROSS $SETJMP \
  ac_cv_func_clock_gettime=yes ac_cv_func_clock_getres=yes ac_cv_func_chown=yes \
  ac_cv_func_getuid=yes ac_cv_func_geteuid=yes ac_cv_func_getgid=yes ac_cv_func_getegid=yes > ../configure.log 2>&1 || fail ../configure.log configure
perl -0pi -e 's/^(\$\(RUBY_EXP\):.*\n)(\t.*\n)+/$1\t\@echo | \$(CC) -xc -c - -o \$\@\n/m' GNUmakefile
perl -pi -e 's/^RUBY_FUNC_EXPORTED VALUE$/VALUE/' ext/digest/digest.c
if [ "$KOH_RUBY_SERIES" = 3.4 ]; then
  perl -0pi -e 's/^typedef int clockid_t;\n(?!#define clock_gettime)/typedef int clockid_t;\n#define clock_gettime rb_w32_clock_gettime\n#define clock_getres rb_w32_clock_getres\n/m' include/ruby/win32.h
  perl -pi -e 's/^#if !defined\(__MINGW32__\) \|\| !defined\(HAVE_CLOCK_GET(TIME|RES)\)$/#if 1/' win32/win32.c
fi
echo "make (first pass)"; STEP=make1
make -j8 > ../make1.log 2>&1 || true
N=$RBPFX-ucrt-ruby$(echo $KOH_RUBY_SERIES | tr -d .)0
if ! make $N.def >> ../make1.log 2>&1; then
  # A miniruby that crashes says nothing, so say how: the Windows exception code, and what make ran it with.
  T=$(sed -n 's/^make: \*\*\* \[[^]]*: \([^]]*\)\] Segmentation fault.*/\1/p' ../make1.log | head -1)
  if [ -n "$T" ] && [ -f miniruby.exe ]; then
    C=$(make -n "$T" 2>/dev/null | sed -e ':a' -e '/\\$/N; s/\\\n//; ta' | grep -m1 'miniruby.exe')
    echo "crashed making $T: $C"
    pacman -S --noconfirm --needed "$MINGW_PACKAGE_PREFIX-gdb" >/dev/null 2>&1 || true
    eval "gdb -batch -ex run -ex bt -ex 'info registers rip rsp' -ex 'x/6i \$pc' --args $C" 2>&1 | tail -60
  fi
  fail ../make1.log "make $N.def"
fi
llvm-dlltool -m $DLLTOOL_M -D ruby.exe -d $N.def -l lib$N.a
echo "make (second pass)"; STEP=make2
make -j8 > ../make2.log 2>&1 || fail ../make2.log make
echo "make install"; STEP=install
make install-nodoc > ../install.log 2>&1 || true
cp lib$N.a $M/ruby/lib/
find $M/ruby/lib/ruby/gems -name 'win32-registry-*.gemspec' -delete
$M/ruby/bin/ruby -v -ropenssl -ryaml -rzlib -rio/wait -rwin32/resolv -e 'puts OpenSSL::OPENSSL_LIBRARY_VERSION; puts RbConfig::CONFIG["ENABLE_SHARED"], RbConfig::CONFIG["EXTSTATIC"]; p Win32::Resolv.get_hosts_path, Win32::Resolv.get_resolv_info'
# RubyGems hides a failed require inside a command, so load one here, where the real error shows.
$M/ruby/bin/ruby -e 'require "rubygems/commands/install_command"; puts Gem::Commands::InstallCommand'
# A warning from Ruby's own headers fails every flag check in every gem, and gems only break later, for other reasons.
$M/ruby/bin/ruby -rmkmf -e 'exit try_cflags("-O2")' || fail mkmf.log "compiling against ruby.h with -Werror"
