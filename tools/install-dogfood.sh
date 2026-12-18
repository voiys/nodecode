#!/usr/bin/env bash
# install-dogfood.sh --- build and stage a standalone local Nodecode dogfood install
# under ~/.local/share/nodecode-acp/current/ (kept completely separate from mise
# and upstream ~/.local/share/nodecode/current/).
#
# On macOS, builds and caches nodecode's patched SBCL (tools/build/sbcl/build.sh,
# incl. patch 0009 Mach semaphores + signal blocking around pthread_create/join)
# and patched OpenSSL 3 (tools/build/openssl/build.sh, USE_RWLOCK disabled on
# Darwin) under .local/, so dogfood never runs on unpatched SBCL or Homebrew
# OpenSSL.
#
# Usage: tools/install-dogfood.sh [PREFIX]
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
prefix="${1:-$HOME/.local/share/nodecode-acp}"

# Keep any live organism's environment out of the dumped image (same rule as pack.sh).
for var in $(compgen -e); do
  case "$var" in
    NODECODE_BUILD_*) ;;
    NODECODE_*) unset "$var" ;;
  esac
done

cd "$repo"
os="$(uname -s)"
label="$(git rev-parse --short=9 HEAD)"
stage="$prefix/$label"
tmp_stage="$prefix/.${label}.staging.$$"
trap 'rm -rf "$tmp_stage"' EXIT

openssl_prefix=""
if [ "$os" = Darwin ]; then
  L="$repo/.local"
  mkdir -p "$L/home" "$L/dl"

  # 1. Patched SBCL (cached in .local/sbcl by build.sh + patches hash).
  sbcl_key="$(cat "$repo"/tools/build/sbcl/build.sh "$repo"/tools/build/sbcl/patches/* | shasum -a 256 | cut -d' ' -f1)"
  if [ ! -x "$L/sbcl/bin/sbcl" ] || [ "$(cat "$L/sbcl/.key" 2>/dev/null || true)" != "$sbcl_key" ]; then
    echo "==> Building patched SBCL into $L/sbcl..."
    host_bin=""
    if [ -x "$L/hostbin/sbcl" ]; then
      host_bin="$L/hostbin"
    else
      host="$(ls -d "$L"/host/sbcl/*/ 2>/dev/null | head -n 1 || true)"
      if [ -z "$host" ] || [ ! -x "${host}libexec/bin/sbcl" ]; then
        brew_prefix="/opt/homebrew"
        [ "$(uname -m)" = x86_64 ] && brew_prefix="/usr/local"
        brewenv=(HOMEBREW_CACHE="$L/brew-cache" HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1)
        env "${brewenv[@]}" "$brew_prefix/bin/brew" fetch --formula sbcl
        bottle="$(env "${brewenv[@]}" "$brew_prefix/bin/brew" --cache --formula sbcl)"
        rm -rf "$L/host" && mkdir -p "$L/host"
        tar -xzf "$bottle" -C "$L/host"
        host="$(ls -d "$L"/host/sbcl/*/ | head -n 1)"
        install_name_tool -change @@HOMEBREW_PREFIX@@/opt/zstd/lib/libzstd.1.dylib \
          "$brew_prefix/opt/zstd/lib/libzstd.1.dylib" "${host}libexec/bin/sbcl" 2>/dev/null || true
        codesign -f -s - "${host}libexec/bin/sbcl"
      fi
      mkdir -p "$L/hostbin"
      printf '#!/bin/sh\nSBCL_HOME="%slib/sbcl" exec "%slibexec/bin/sbcl" "$@"\n' "$host" "$host" > "$L/hostbin/sbcl"
      chmod 0755 "$L/hostbin/sbcl"
      host_bin="$L/hostbin"
    fi
    rm -rf "$L/sbcl.new"
    PATH="$host_bin:$PATH" sh "$repo/tools/build/sbcl/build.sh" "$L/sbcl.new" "$L/sbcl-build"
    rm -rf "$L/sbcl"
    mv "$L/sbcl.new" "$L/sbcl"
    printf '%s\n' "$sbcl_key" > "$L/sbcl/.key"
  fi
  if nm -u "$L/sbcl/bin/sbcl" | grep -q '_dispatch_semaphore_wait'; then
    echo "install-dogfood: FAIL ($L/sbcl/bin/sbcl still imports _dispatch_semaphore_wait; patch 0009 missing)" >&2
    exit 1
  fi
  export PATH="$L/sbcl/bin:$PATH"
  export SBCL_HOME="$L/sbcl/lib/sbcl"

  # 2. Patched OpenSSL 3 (cached in .local/openssl by openssl/build.sh hash).
  openssl_prefix="$L/openssl"
  openssl_key="$(shasum -a 256 "$repo/tools/build/openssl/build.sh" | cut -d' ' -f1)"
  if [ ! -f "$openssl_prefix/lib/libcrypto.3.dylib" ] || [ "$(cat "$openssl_prefix/.key" 2>/dev/null || true)" != "$openssl_key" ]; then
    echo "==> Building patched OpenSSL 3 into $openssl_prefix..."
    rm -rf "$openssl_prefix"
    sh "$repo/tools/build/openssl/build.sh" "$openssl_prefix" "$L/openssl-build"
    printf '%s\n' "$openssl_key" > "$openssl_prefix/.key"
  fi
  sh "$repo/tools/build/openssl/rwlock-signal-check.sh" "$openssl_prefix"
  export NODECODE_BUILD_MAC_OPENSSL="$openssl_prefix"
fi

echo "==> Building dogfood nodecode ($label) with shipped cells from cells/bundle.json..."
NODECODE_BUILD_COMMIT="$label" mise run just -- release

echo "==> Staging standalone layout into $stage..."
rm -rf "$tmp_stage"
mkdir -p "$tmp_stage/src"
cp "$repo/nodecode" "$tmp_stage/nodecode"
if [ "$os" = Darwin ]; then
  if [ -x "$repo/nodecode-launcher" ]; then
    cp "$repo/nodecode-launcher" "$tmp_stage/nodecode-launcher"
  fi
  mkdir -p "$tmp_stage/lib"
  cp "$openssl_prefix/lib/libcrypto.3.dylib" \
     "$openssl_prefix/lib/libssl.3.dylib" \
     "$openssl_prefix/cert.pem" \
     "$openssl_prefix/OPENSSL-LICENSE.txt" \
     "$tmp_stage/lib/"
fi
cp -R "$repo/src" "$tmp_stage/src/src"
cp -R "$repo/cells" "$tmp_stage/src/cells"
cp "$repo/nodecode.asd" "$tmp_stage/src/nodecode.asd"
find "$tmp_stage/src/cells" -type d -name test -prune -exec rm -rf {} +

rm -rf "$stage"
mv "$tmp_stage" "$stage"

echo "==> Compiling shipped cells into $stage/src/fasl..."
"$repo/tools/build/compile-cells.sh" "$stage/nodecode" "$stage/src/cells" "$stage/src/fasl"

echo "==> Warming launch image..."
"$stage/nodecode" warm

if [ "$os" = Darwin ]; then
  if nm -u "$stage/nodecode" | grep -q '_dispatch_semaphore_wait'; then
    echo "install-dogfood: FAIL ($stage/nodecode still imports _dispatch_semaphore_wait)" >&2
    exit 1
  fi
  python3 "$repo/tools/check/darwin-spawn.py" "$stage/nodecode"
  sh "$repo/tools/build/openssl/rwlock-signal-check.sh" "$stage" "$stage/nodecode"
fi

ln -sfn "$label" "$prefix/current.next.$$"
mv -Tf "$prefix/current.next.$$" "$prefix/current" 2>/dev/null || {
  rm -f "$prefix/current.next.$$"
  ln -sfn "$label" "$prefix/current"
}

echo "==> Installed: $prefix/current/nodecode ($("$prefix/current/nodecode" --version))"
