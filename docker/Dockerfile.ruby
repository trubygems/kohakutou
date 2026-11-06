# Built with platform/ as the context, for ruby-versions:
#   docker build -f docker/Dockerfile.ruby --build-arg KOH_RUBY_SERIES=3.4 -t kohakutou-ruby:3.4-arm64 platform
# Update the digest below on purpose, not by a tag moving.
FROM alpine:3.22@sha256:bfe7ceb9f09ec0566c48fb93356e45a47a00be5a1dd14fa5b909e7709c66b034
ARG KOH_RUBY_SERIES=4.0
RUN apk add --no-cache build-base linux-headers curl tar xz openssl-dev openssl-libs-static zlib-dev zlib-static yaml-dev yaml-static libffi-dev gmp-dev sqlite sqlite-dev sqlite-static
WORKDIR /b
COPY ruby-versions .
RUN set -- $(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2, $3 }' ruby-versions) && [ -n "$1" ] && curl -fsSL "https://cache.ruby-lang.org/pub/ruby/$KOH_RUBY_SERIES/ruby-$1.tar.gz" -o r.tgz && echo "$2  r.tgz" | sha256sum -c - && tar xzf r.tgz
# platform/linux/build.sh finds the source tree here from the version of the Ruby installed below.
RUN cd ruby-* && ./configure --prefix=/opt/ruby --disable-shared --disable-install-doc --with-static-linked-ext --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle > /b/configure.log 2>&1 || (tail -40 /b/configure.log; exit 1)
RUN cd ruby-* && make -j8 > /b/make.log 2>&1 || (tail -60 /b/make.log; exit 1)
RUN cd ruby-* && make install > /b/install.log 2>&1 || (tail -40 /b/install.log; exit 1)
RUN /opt/ruby/bin/ruby -v && /opt/ruby/bin/ruby -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'
