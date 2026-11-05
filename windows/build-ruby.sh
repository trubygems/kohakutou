#!/bin/bash
# Static Ruby for ./build.sh, in an MSYS2 CLANGARM64 shell, under $KOH_WORK (default ~/koh).
# Needs: pacman -S --needed mingw-w64-clang-aarch64-{clang,lld,llvm,openssl,zlib,libyaml,sqlite3,libffi,gmp,pkgconf,libxml2,libxslt,ca-certificates} make tar patch diffutils curl
#
# Three things stop stock Ruby 4.0.9 building like this with LLVM on arm64, patched below:
# - ruby.exp's rule needs dllwrap, which LLVM doesn't have, and a static link doesn't use the file.
# - clang rejects a redeclaration in ext/digest/digest.c.
# - Bundled gems link the import library of a shared Ruby, even when Ruby is static. It can be made
#   from the static library, so the first make fails at the gems, and the second finishes.
# make install then stops unpacking bundled gems. Ruby and stdlib are installed by then, and gem
# runs from the source tree's bin/.
M=$(cygpath -u "${KOH_WORK:-$HOME/koh}"); mkdir -p $M; cd $M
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
echo "building in $M"
[ -d ruby-4.0.9 ] || { curl -fsSL https://cache.ruby-lang.org/pub/ruby/4.0/ruby-4.0.9.tar.gz -o r.tgz; tar xzf r.tgz --exclude='*/test/*'; }
cd ruby-4.0.9
echo "configure"; STEP=configure
./configure --prefix=$M/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp \
  --with-out-ext=gdbm,readline,dbm,fiddle CC=clang CXX=clang++ > ../configure.log 2>&1 || fail ../configure.log configure
perl -0pi -e 's/^(\$\(RUBY_EXP\):.*\n)(\t.*\n)+/$1\t\@echo | \$(CC) -xc -c - -o \$\@\n/m' GNUmakefile
perl -pi -e 's/^RUBY_FUNC_EXPORTED VALUE$/VALUE/' ext/digest/digest.c
echo "make (first pass)"; STEP=make1
make -j8 > ../make1.log 2>&1 || true
N=aarch64-ucrt-ruby400
make $N.def >> ../make1.log 2>&1 || fail ../make1.log "make $N.def"
llvm-dlltool -m arm64 -D ruby.exe -d $N.def -l lib$N.a
echo "make (second pass)"; STEP=make2
make -j8 > ../make2.log 2>&1 || fail ../make2.log make
make install-nodoc > ../install.log 2>&1 || true
cp lib$N.a $M/ruby/lib/
$M/ruby/bin/ruby -v -ropenssl -ryaml -rzlib -e 'puts OpenSSL::OPENSSL_LIBRARY_VERSION; puts RbConfig::CONFIG["ENABLE_SHARED"], RbConfig::CONFIG["EXTSTATIC"]'
