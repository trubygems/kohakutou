export PATH=/opt/ruby/bin:$PATH
[ -d /gems/gems/puma-8.0.2 ] || { gem install --no-document --install-dir /gems --ignore-dependencies rack thor bcrypt nio4r puma >/tmp/g1.log 2>&1; gem install --no-document --install-dir /gems sinatra activesupport zeitwerk >/tmp/g2.log 2>&1; }
sh /spike/build.sh
