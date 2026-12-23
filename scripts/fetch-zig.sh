#!/usr/bin/env bash
# Put the Zig that Blueprint.lock names for this machine (Linux, for CI) into Blueprint's
# store, from one of Zig's community mirrors, so that a build does not depend on ziglang.org
# answering. Only bytes with the SHA-256 in Blueprint.lock are kept, and Blueprint checks them
# again. When no mirror has them this still succeeds: Blueprint then asks ziglang.org itself.
#
# The mirrors: https://ziglang.org/download/community-mirrors/ (as of 2026-12-23).
set -euo pipefail
cd "$(dirname "$0")/.."
mirrors=${ZIG_MIRRORS:-"
https://pkg.machengine.org/zig
https://zigmirror.hryx.net/zig
https://zig.linus.dev/zig
https://zig.squirl.dev
https://zig.mirror.mschae23.de/zig
https://ziglang.freetls.fastly.net
https://zig.tilok.dev
https://zig-mirror.tsimnet.eu/zig
https://zig.karearl.com/zig
https://pkg.earth/zig
https://fs.liujiacai.net/zigbuilds
https://zigmirror.com
https://zig.chainsafe.dev
https://zig.savalione.com
"}

# The lock lists each archive's sha256 before its url.
read -r sha url < <(awk -v end="/zig-$(uname -m)-linux-" '
  /\(sha256 "/ { split($0, q, "\""); sha = q[2] }
  /\(urls \("/ { split($0, q, "\""); if (index(q[2], end)) { print sha, q[2]; exit } }
' Blueprint.lock) || { echo "fetch-zig: Blueprint.lock names no Zig for $(uname -m) Linux" >&2; exit 1; }
file=${url##*/}
kept="${XDG_CACHE_HOME:-$HOME/.cache}/blueprint/v1/artifacts/sha256/$sha"
is_it() { echo "$sha  $1" | sha256sum --check --status 2>/dev/null; }

if [ -f "$kept" ] && is_it "$kept"; then echo "fetch-zig: $file is already there"; exit 0; fi
mkdir -p "$(dirname "$kept")"
part=$(mktemp "$(dirname "$kept")/../fetch-zig.XXXXXX")
trap 'rm -f "$part"' EXIT
# In random order, so that no one mirror serves everybody.
for mirror in $(shuf -e $mirrors); do
  if ! curl -fsSL --connect-timeout 10 --max-time 90 -o "$part" "$mirror/$file?source=github-actions"; then
    echo "fetch-zig: $mirror did not serve $file"
  elif ! is_it "$part"; then
    echo "fetch-zig: $mirror served other bytes than Blueprint.lock names; not used"
  else
    chmod 644 "$part"
    mv "$part" "$kept"
    echo "fetch-zig: $file from $mirror"
    exit 0
  fi
done
echo "fetch-zig: no mirror served $file; Blueprint will ask ziglang.org"
