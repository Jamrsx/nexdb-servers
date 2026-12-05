#!/bin/bash
# Builds one NexDB server program for Linux x86_64, for glibc 2.35 (Ubuntu 22.04) and newer.
#   scripts/linux/build.sh <id> <version>
# ids: apache nginx php postgres redis  (MySQL, Node, Mailpit and others use official Linux
# downloads; NexDB's catalog points at them directly.)
# Output: out/<id>-<version>-linux-x86_64.tar.xz and .sha256 (see common.sh). The folder layout
# inside each archive is the same as in the Mac archives, so NexDB installs both the same way.
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

id="${1:?id}"; version="${2:?version}"
line="$(echo "$version" | cut -d. -f1-2)"
stage="$WORK/stage/$id-$version"                      # the install prefix while building
rm -rf "$stage"; mkdir -p "$stage"

build_redis() {
  deps_openssl
  local src; src="$(unpack "$(fetch "https://download.redis.io/releases/redis-$version.tar.gz")")"
  # Core server only: Redis 8's optional modules (search, JSON, ...) need extra toolchains.
  (cd "$src" && make -C src -j"$JOBS" all BUILD_TLS=yes OPENSSL_PREFIX="$DEPS" MALLOC=libc)
  mkdir -p "$stage/bin"
  cp "$src"/src/redis-server "$src"/src/redis-cli "$src"/src/redis-benchmark "$stage/bin/"
  cp "$src/redis.conf" "$stage/"
  check_version "v=$version" "$stage/bin/redis-server" --version
}

build_postgres() {
  deps_openssl_shared
  local src; src="$(unpack "$(fetch "https://ftp.postgresql.org/pub/source/v$version/postgresql-$version.tar.bz2")")"
  (cd "$src" && ./configure --prefix="$stage" --with-openssl --without-icu --without-readline \
      CPPFLAGS="-I$DEPS_SHARED/include" LDFLAGS="-L$DEPS_SHARED/lib -Wl,-rpath,\$\$ORIGIN/../lib" \
    && make -j"$JOBS" && make install && make -C contrib -j"$JOBS" install)
  bundle_openssl "$stage/lib"
  relocate "$stage"
  check_version "$version" "$stage/bin/postgres" --version
}

build_apache() {
  deps_openssl; deps_pcre2
  local src apr aprutil
  src="$(unpack "$(fetch "https://archive.apache.org/dist/httpd/httpd-$version.tar.bz2")")"
  apr="$(unpack "$(fetch "https://archive.apache.org/dist/apr/apr-${APR_VERSION:-1.7.6}.tar.bz2")")"
  aprutil="$(unpack "$(fetch "https://archive.apache.org/dist/apr/apr-util-${APRUTIL_VERSION:-1.6.3}.tar.bz2")")"
  rm -rf "$src/srclib/apr" "$src/srclib/apr-util"
  mv "$apr" "$src/srclib/apr"; mv "$aprutil" "$src/srclib/apr-util"
  (cd "$src" && ./configure --prefix="$stage" --with-included-apr --with-mpm=event \
      --enable-mods-shared=reallyall --enable-ssl --with-ssl="$DEPS" \
      --with-pcre="$DEPS/bin/pcre2-config" --disable-http2 --disable-proxy-http2 --disable-brotli \
      --disable-lua --disable-xml2enc --disable-proxy-html --without-expat-builtin \
      --without-odbc --without-pgsql --without-mysql --without-oracle --without-freetds \
    && make -j"$JOBS" && make install)
  rm -rf "$stage/manual" "$stage/htdocs"/* "$stage/cgi-bin"/*
  relocate "$stage"
  check_version "Apache/$version" "$stage/bin/httpd" -v
}

build_nginx() {
  local src ossl pcre
  src="$(unpack "$(fetch "https://nginx.org/download/nginx-$version.tar.gz")")"
  ossl="$(openssl_src)"
  pcre="$(unpack "$(fetch "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.bz2")")"
  (cd "$src" && ./configure --prefix=. --sbin-path=nginx --conf-path=conf/nginx.conf \
      --error-log-path=logs/error.log --http-log-path=logs/access.log --pid-path=logs/nginx.pid \
      --with-http_ssl_module --with-http_v2_module --with-http_realip_module --with-http_gzip_static_module \
      --with-openssl="$ossl" --with-openssl-opt="no-shared no-tests" --with-pcre="$pcre" --with-pcre-jit \
      --with-cc-opt="$CFLAGS" \
    && make -j"$JOBS")
  mkdir -p "$stage/conf" "$stage/logs" "$stage/temp"
  cp "$src/objs/nginx" "$stage/"
  cp -R "$src/conf/." "$stage/conf/"
  check_version "nginx/$version" "$stage/nginx" -v
}

# PHP with every extension NexDB offers built in (static-php-cli), fully static (musl), so it
# runs on any Linux. There is no ext folder: NexDB's php.ini lists no extension= lines, as on Mac.
PHP_EXTENSIONS="${PHP_EXTENSIONS:-bcmath,calendar,ctype,curl,dom,exif,fileinfo,filter,ftp,gd,iconv,intl,mbstring,mysqli,mysqlnd,opcache,openssl,pcntl,pdo,pdo_mysql,pdo_pgsql,pdo_sqlite,pgsql,phar,posix,redis,session,simplexml,sockets,sodium,sqlite3,tokenizer,xml,xmlreader,xmlwriter,zip,zlib}"
build_php() {
  local spc_dir="$WORK/spc"
  mkdir -p "$spc_dir"
  # phpredis does not compile against PHP 8.6's session API yet (zend_string changes), so 8.6
  # ships without the redis extension on Linux until a phpredis release supports it.
  case "$version" in 8.6.*) PHP_EXTENSIONS="$(echo ",$PHP_EXTENSIONS," | sed 's/,redis,/,/; s/^,//; s/,$//')" ;; esac
  if [ ! -x "$spc_dir/spc" ]; then
    tar -xzf "$(fetch "https://github.com/crazywhalecc/static-php-cli/releases/latest/download/spc-linux-x86_64.tar.gz" "$WORK/src/spc-linux-x86_64.tar.gz")" -C "$spc_dir"
    chmod +x "$spc_dir/spc"
  fi
  rm -rf "$spc_dir/buildroot" "$spc_dir/source/php-src"
  # --ignore-cache-sources: without it the tool reuses the first PHP it downloaded, so every
  # version in a run would really be that one. check_version below stops that from shipping.
  # phpredis calls php_hash_bin2hex (part of PHP's ext/hash) without including its header; clang
  # on Linux stops on that by default, so it is lowered to a warning. The rest are spc's defaults.
  (cd "$spc_dir" && unset CFLAGS CXXFLAGS LDFLAGS && export SPC_MICRO_PATCHES="" \
    && export SPC_CMD_VAR_PHP_MAKE_EXTRA_CFLAGS="-g -fstack-protector-strong -fno-ident -fPIE -fPIC -O3 -Wno-error=implicit-function-declaration" \
    && ./spc doctor --auto-fix \
    && ./spc download --with-php="$version" --ignore-cache-sources=php-src --for-extensions="$PHP_EXTENSIONS" --prefer-pre-built \
    && ./spc build "$PHP_EXTENSIONS" --build-cli --build-fpm --build-cgi) || {
    echo "--- static-php-cli shell log (end) ---"; tail -60 "$spc_dir/log/spc.shell.log" 2>/dev/null
    return 1; }
  cp "$spc_dir"/buildroot/bin/php "$spc_dir"/buildroot/bin/php-fpm "$spc_dir"/buildroot/bin/php-cgi "$stage/"
  local built; built="$("$stage/php" -n -r 'echo PHP_VERSION;')"
  if [ "$built" != "$version" ]; then echo "::error::built PHP $built instead of $version"; return 1; fi
  (cd "$spc_dir/source/php-src" && cp php.ini-development php.ini-production "$stage/" 2>/dev/null || true)
}

case "$id" in
  apache|nginx|php|postgres|redis) "build_$id" ;;
  *) echo "Unknown id: $id (Linux builds: apache nginx php postgres redis)"; exit 2 ;;
esac
package "$id" "$version" "$stage"
