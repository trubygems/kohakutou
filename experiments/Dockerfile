# Experiment: Ruby with fat LTO objects and optionally a minimal OpenSSL. A fat object still links
# without LTO, so the Ruby build stays quick and only a final link with -flto pays for it.
FROM alpine:3.22
ARG OSSL=1
ARG LTO=1
RUN apk add --no-cache build-base linux-headers curl tar xz perl zlib-dev zlib-static yaml-dev yaml-static libffi-dev gmp-dev sqlite sqlite-dev sqlite-static && \
    if [ "$OSSL" != 1 ]; then apk add --no-cache openssl-dev openssl-libs-static; fi
WORKDIR /b
COPY ossl-flags /b/ossl-flags
RUN if [ "$OSSL" = 1 ]; then \
      curl -fsSL https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz | tar xz && cd openssl-3.5.9 && \
      ./Configure --prefix=/usr --libdir=lib --openssldir=/etc/ssl $(cat /b/ossl-flags) -Os -ffunction-sections -fdata-sections > /b/ossl-conf.log 2>&1 && \
      make -j8 build_libs > /b/ossl.log 2>&1 && make install_dev > /b/ossl-inst.log 2>&1 && ls -la /usr/lib/libcrypto.a /usr/lib/libssl.a || { tail -30 /b/ossl*.log; exit 1; }; \
    fi
RUN curl -fsSL https://cache.ruby-lang.org/pub/ruby/4.0/ruby-4.0.9.tar.gz | tar xz
WORKDIR /b/ruby-4.0.9
RUN if [ "$LTO" = 1 ]; then set -- optflags="-O2 -flto=auto -ffat-lto-objects -ffunction-sections -fdata-sections" debugflags=; else set -- debugflags=; fi; \
    ./configure --prefix=/opt/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle "$@" > /b/configure.log 2>&1 || (tail -40 /b/configure.log; exit 1)
RUN make -j8 > /b/make.log 2>&1 || (tail -60 /b/make.log; exit 1)
RUN make install > /b/install.log 2>&1 || (tail -40 /b/install.log; exit 1)
RUN /opt/ruby/bin/ruby -v && /opt/ruby/bin/ruby -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION; p OpenSSL::SSL::SSLContext.new.ciphers.size'
