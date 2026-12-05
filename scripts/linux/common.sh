#!/bin/bash
# Shared helpers for building NexDB's server programs on Linux (x86_64).
# Built on Ubuntu 22.04, so they run on glibc 2.35 and newer (Ubuntu 22.04+, Mint 21+,
# Pop!_OS 22.04+, Debian 12). Libraries a program needs beyond the base system go inside its
# own folder (lib/), found through RPATH $ORIGIN, so the folder runs from wherever NexDB puts it.
set -euo pipefail

GLIBC_FLOOR="${GLIBC_FLOOR:-2.35}"
CHIP="x86_64"
WORK="${WORK:-$PWD/work}"                            # sources and temporary installs
OUT="${OUT:-$PWD/out}"                               # finished .tar.xz files
DEPS="$WORK/deps"                                    # static OpenSSL, PCRE2 shared by all builds
DEPS_SHARED="$WORK/deps-shared"                      # shared OpenSSL for PostgreSQL
JOBS="$(nproc)"
mkdir -p "$WORK/src" "$OUT" "$DEPS"

export CFLAGS="-O2 -fPIC"
export CXXFLAGS="$CFLAGS"
export LDFLAGS=""

OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.4}"
PCRE2_VERSION="${PCRE2_VERSION:-10.46}"

log() { printf '\n==> %s\n' "$*"; }

# fetch URL [FILE]: downloads once into $WORK/src and prints the path.
fetch() {
  local url="$1" file="${2:-$WORK/src/$(basename "$1")}"
  if [ ! -s "$file" ]; then
    curl -fL --retry 3 -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  echo "$file"
}

# unpack ARCHIVE: unpacks into $WORK/src and prints the folder it made.
unpack() {
  local archive="$1" dir
  dir="$(tar -tf "$archive" | head -1 | cut -d/ -f1)"
  rm -rf "${WORK:?}/src/$dir"
  tar -xf "$archive" -C "$WORK/src"
  echo "$WORK/src/$dir"
}

openssl_src() {
  unpack "$(fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz")"
}

# Static OpenSSL in $DEPS (libssl.a, libcrypto.a only, so nothing links to a system copy).
deps_openssl() {
  [ -f "$DEPS/lib/libssl.a" ] && return
  log "OpenSSL $OPENSSL_VERSION"
  local src; src="$(openssl_src)"
  (cd "$src" && ./Configure linux-x86_64 no-shared no-tests --prefix="$DEPS" --libdir=lib \
    && make -j"$JOBS" && make install_sw)
}

# Shared OpenSSL in $DEPS_SHARED, for PostgreSQL (its client library refuses static OpenSSL).
deps_openssl_shared() {
  [ -f "$DEPS_SHARED/lib/libssl.so" ] && return
  log "OpenSSL $OPENSSL_VERSION (shared)"
  local src; src="$(openssl_src)"
  (cd "$src" && ./Configure linux-x86_64 shared no-tests --prefix="$DEPS_SHARED" --libdir=lib \
    && make -j"$JOBS" && make install_sw)
}

# bundle_openssl LIBDIR: copies the shared OpenSSL libraries into a program's lib folder.
bundle_openssl() {
  mkdir -p "$1"
  cp -L "$DEPS_SHARED"/lib/libssl.so.3 "$DEPS_SHARED"/lib/libcrypto.so.3 "$1/"
}

# Static PCRE2 in $DEPS (Apache, nginx).
deps_pcre2() {
  [ -f "$DEPS/lib/libpcre2-8.a" ] && return
  log "PCRE2 $PCRE2_VERSION"
  local src
  src="$(unpack "$(fetch "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.bz2")")"
  (cd "$src" && ./configure --prefix="$DEPS" --disable-shared --enable-static --with-pic && make -j"$JOBS" && make install)
}

is_elf() { [ "$(head -c4 "$1" 2>/dev/null | od -An -c | tr -d ' ')" = '177ELF' ]; }

# relocate DIR: every program and library finds its folder's libraries through RPATH
# ($ORIGIN, $ORIGIN/../lib), never the build machine's paths.
relocate() {
  local f
  while IFS= read -r f; do
    is_elf "$f" || continue
    chmod u+w "$f"
    patchelf --set-rpath '$ORIGIN/../lib:$ORIGIN' "$f" 2>/dev/null || true
  done < <(find "$1" -type f \( -perm -u+x -o -name '*.so' -o -name '*.so.*' \))
}

# check DIR: fails when any program needs a glibc newer than the floor, or loads a library
# that is neither in its folder nor part of a normal Ubuntu install.
check() {
  local dir="$1" f need bad=0
  log "Checking $(basename "$dir") for glibc $GLIBC_FLOOR and loose libraries"
  while IFS= read -r f; do
    is_elf "$f" || continue
    # `|| true`: a file with no glibc symbols makes grep fail, which pipefail would turn into a silent exit.
    need="$(objdump -T "$f" 2>/dev/null | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -Vu | tail -1 || true)"
    if [ -n "$need" ] && [ "$(printf '%s\n%s\n' "$need" "$GLIBC_FLOOR" | sort -V | tail -1)" != "$GLIBC_FLOOR" ]; then
      echo "::error::$f needs glibc $need (floor is $GLIBC_FLOOR)"; bad=1
    fi
    # ldd prints $ORIGIN libraries as full paths inside DIR: those ship with the program and are fine.
    if ldd "$f" 2>/dev/null | grep -E "=> ($WORK|/home/runner|/usr/local)" | grep -vF "=> $dir/" ; then
      echo "::error::$f loads a library from the build machine (listed above)"; bad=1
    fi
    if ldd "$f" 2>/dev/null | grep "not found"; then
      echo "::error::$f misses a library (listed above)"; bad=1
    fi
  done < <(find "$dir" -type f \( -perm -u+x -o -name '*.so' -o -name '*.so.*' \))
  return "$bad"
}

# check_version EXPECTED COMMAND...: fails unless the command's output names EXPECTED.
# Stops mislabelled builds (the Mac PHP 8.5-as-8.2 bug).
check_version() {
  local want="$1"; shift
  local got; got="$("$@" 2>&1 | head -3 || true)"
  if ! grep -qF "$want" <<<"$got"; then
    echo "::error::expected version $want, the program says: $got"; return 1
  fi
}

# package ID VERSION DIR: DIR becomes $OUT/ID-VERSION-linux-x86_64.tar.xz (one top folder)
# plus a .sha256 file beside it.
package() {
  local id="$1" version="$2" dir="$3" name="$1-$2-linux-$CHIP"
  check "$dir"
  rm -rf "${WORK:?}/pkg/$name"; mkdir -p "$WORK/pkg"
  cp -a "$dir" "$WORK/pkg/$name"
  tar -C "$WORK/pkg" -cJf "$OUT/$name.tar.xz" "$name"
  (cd "$OUT" && sha256sum "$name.tar.xz" | awk '{print $1}' > "$name.tar.xz.sha256")
  log "Made $OUT/$name.tar.xz ($(du -h "$OUT/$name.tar.xz" | cut -f1))"
}
