# Ruby, built statically on the dependencies layer. Built by docker/layers.sh.
ARG BASE
FROM ${BASE}
ARG KOH_RUBY_SERIES=4.0
WORKDIR /b
COPY platform/ruby-versions .
RUN set -- $(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2, $3 }' ruby-versions) && [ -n "$1" ] && curl -fsSL "https://cache.ruby-lang.org/pub/ruby/$KOH_RUBY_SERIES/ruby-$1.tar.gz" -o r.tgz && echo "$2  r.tgz" | sha256sum -c - && tar xzf r.tgz
# platform/linux/build.sh finds the source tree here from the version of the Ruby installed below.
RUN cd ruby-* && ./configure --prefix=/opt/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle > /b/configure.log 2>&1 || (tail -40 /b/configure.log; exit 1)
RUN cd ruby-* && make -j8 > /b/make.log 2>&1 || (tail -60 /b/make.log; exit 1)
RUN cd ruby-* && make install > /b/install.log 2>&1 || (tail -40 /b/install.log; exit 1)
RUN /opt/ruby/bin/ruby -v && /opt/ruby/bin/ruby -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'
