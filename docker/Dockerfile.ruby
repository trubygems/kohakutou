FROM alpine:3.22
RUN apk add --no-cache build-base linux-headers curl tar xz openssl-dev openssl-libs-static zlib-dev zlib-static yaml-dev yaml-static libffi-dev gmp-dev sqlite sqlite-dev sqlite-static
WORKDIR /b
RUN curl -fsSL https://cache.ruby-lang.org/pub/ruby/4.0/ruby-4.0.9.tar.gz | tar xz
WORKDIR /b/ruby-4.0.9
RUN ./configure --prefix=/opt/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle > /b/configure.log 2>&1 || (tail -40 /b/configure.log; exit 1)
RUN make -j8 > /b/make.log 2>&1 || (tail -60 /b/make.log; exit 1)
RUN make install > /b/install.log 2>&1 || (tail -40 /b/install.log; exit 1)
RUN /opt/ruby/bin/ruby -v && /opt/ruby/bin/ruby -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'
