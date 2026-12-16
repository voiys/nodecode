#!/usr/bin/env bash
# install-dogfood.sh --- build and stage a standalone local Nodecode dogfood install
# under ~/.local/share/nodecode-acp/current/ (kept completely separate from mise
# and upstream ~/.local/share/nodecode/current/).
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
label="$(git rev-parse --short=9 HEAD)"
stage="$prefix/$label"
tmp_stage="$prefix/.${label}.staging.$$"
trap 'rm -rf "$tmp_stage"' EXIT

echo "==> Building dogfood nodecode ($label) with shipped cells from cells/bundle.json..."
NODECODE_BUILD_COMMIT="$label" mise run just -- release

echo "==> Staging standalone layout into $stage..."
rm -rf "$tmp_stage"
mkdir -p "$tmp_stage/src"
cp "$repo/nodecode" "$tmp_stage/nodecode"
if [ "$(uname -s)" = Darwin ] && [ -x "$repo/nodecode-launcher" ]; then
  cp "$repo/nodecode-launcher" "$tmp_stage/nodecode-launcher"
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

ln -sfn "$label" "$prefix/current.next.$$"
mv -Tf "$prefix/current.next.$$" "$prefix/current" 2>/dev/null || {
  rm -f "$prefix/current.next.$$"
  ln -sfn "$label" "$prefix/current"
}

echo "==> Installed: $prefix/current/nodecode ($("$prefix/current/nodecode" --version))"
