export PATH=/opt/ruby/bin:$PATH
set -e
GI="gem install --no-document --install-dir /gems --platform ruby"
# The VFS links libsqlite3, so the sqlite3 gem must share it rather than vendor a second copy.
[ -d /gems/gems/sqlite3-2.10.2 ] || $GI sqlite3 -v 2.10.2 -- --enable-system-libraries
# --disable-clean keeps nokogiri's static libxml2 and libxslt for our link.
ls /gems/gems/nokogiri-*/ports/*/libxml2/*/lib/libxml2.a >/dev/null 2>&1 || $GI --force nokogiri -- --disable-clean
[ -d /gems/gems/pact_broker-2.122.0 ] || $GI puma pact_broker:2.122.0 pact_broker-client:1.78.0
# pact_broker requires padrino-core but declares it only in its Gemfile, as a pre-release.
[ -d /gems/gems/padrino-core-0.16.0.pre4 ] || $GI padrino-core -v 0.16.0.pre4
if [ "$KOH_UPX" = 1 ]; then apk add --no-cache upx >/dev/null; fi
sh /spike/build.sh
