#!/usr/bin/env bash
# Install a Zig build and (optionally) move the repo pin to it.
#
#   tools/zig_bump.sh                # install whatever .zigversion says (no pin change)
#   tools/zig_bump.sh master         # resolve current master, install it, update .zigversion
#   tools/zig_bump.sh 0.17.0-dev.NNNN+hash
#   tools/zig_bump.sh own [<archive>] # install zigame-zig, the pinned Zig with our fixes, beside it: from the
#                                    # archive (built by zigame/build.sh in its tree), else its release
#
# It also puts FreeType's sources in zig-pkg/, where the build looks first: Zig
# often cannot fetch them from their own site, above all on Windows.
#
# After a pin change, run `tools/zig build test`; on
#   error: hash mismatch: manifest declares X but the fetched package has Y
# write Y into the named build.zig.zon and retry (loop in .claude/skills/zig-toolchain).
# Then append what broke to the Migrations table in that skill.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
want="${1:-$(tr -d '[:space:]' < "$root/.zigversion")}"

sums="$root/tools/zig_sums.txt"
if [[ "$want" == "master" ]]; then
  want="$(curl -fsSL https://ziglang.org/download/index.json | python -c 'import sys,json; print(json.load(sys.stdin)["master"]["version"])')"
fi

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) os=windows; ext=zip; install_root="${ZIG_INSTALL_ROOT:-$([[ -d /d ]] && echo /d/Tools || echo "$HOME/.zig")}" ;;
  Darwin) os=macos; ext=tar.xz; install_root="${ZIG_INSTALL_ROOT:-$HOME/.zig}" ;;
  *) os=linux; ext=tar.xz; install_root="${ZIG_INSTALL_ROOT:-$HOME/.zig}" ;;
esac
arch="$(uname -m)"; [[ "$arch" == "arm64" ]] && arch=aarch64
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1 | tr -d '\\'; }

# zigame-zig compiles the Windows Debug builds and the incremental ones (tools/zig). It is installed on
# request alone, and only the archive whose SHA-256 tools/zigame_zig.txt lists is, wherever it came from.
if [[ "$want" == own ]]; then
  pin="$root/tools/zigame_zig.txt"
  [[ -f "$pin" ]] || pin=/dev/null # no archive is out yet
  version="$(awk '$1 == "version" { print $2 }' "$pin")"
  asset="zigame-zig-$arch-$os-$version.tar.xz"
  listed="$(awk -v asset="$asset" '$2 == asset { print $1 }' "$pin")"
  [[ "$version" == "$(tr -d '[:space:]' < "$root/.zigversion")".zigame.* ]] || listed=""  # made for another pin
  [[ -n "$listed" ]] || { echo "there is no zigame-zig for $arch-$os: development builds use stock Zig here" >&2; exit 1; }
  dest="$install_root/zigame-zig-$version"
  runs() { [[ "$("$1/zig.exe" version 2>/dev/null || "$1/zig" version 2>/dev/null)" == "$version" ]]; }
  # Windows renames no folder while a program in it is open, and a virus scanner keeps a new one open for a while.
  move() {
    local try
    for try in {1..60}; do
      mv "$1" "$2" 2>/dev/null && return 0
      [[ "$try" != 1 ]] || echo "$1 is still in use, by a virus scanner perhaps: trying again for a minute"
      sleep 1
    done
    mv "$1" "$2"
  }
  if runs "$dest"; then echo "already installed: $dest"; exit 0; fi
  [[ ! -e "$dest" ]] || echo "$dest is there and does not run: a new one takes its place"
  mkdir -p "$install_root"
  tmp="$(mktemp -d "$install_root/zigame-zig.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  archive="${2:-}"
  if [[ -z "$archive" ]]; then
    archive="$tmp/$asset"
    from="https://github.com/Lightning-Studio-Soft/zigame-zig/releases/download/${version//+/-}/$asset"
    echo "downloading $from"
    curl -fL --retry 3 --connect-timeout 15 -o "$archive" "$from" || { echo "zigame-zig $version could not be downloaded" >&2; exit 1; }
  fi
  [[ "$(sha256 "$archive")" == "$listed" ]] || { echo "$archive is not the archive tools/zigame_zig.txt names, so it is not installed. It may have been cut short: fetch it again. If it stays so, tell us" >&2; exit 1; }
  mkdir "$tmp/unpacked"
  tar -xf "$archive" -C "$tmp/unpacked" --strip-components=1
  runs "$tmp/unpacked" || { echo "zigame-zig $version does not run on this machine, so it is not installed" >&2; exit 1; }
  [[ ! -e "$dest" ]] || move "$dest" "$tmp/broken"
  move "$tmp/unpacked" "$dest"
  echo "installed: $dest"
  exit 0
fi
asset="zig-${arch}-${os}-${want}.${ext}"

# Tagged releases live under /download/<ver>/, dev builds under /builds/.
if [[ "$want" == *-dev.* ]]; then url="https://ziglang.org/builds/${asset}"; else url="https://ziglang.org/download/${want}/${asset}"; fi

# ziglang.org drops old master builds after a while; the pinned one is kept in a
# release of this repository, and the community mirrors have some too. An archive is taken from anywhere when its SHA-256 is the one in
# tools/zig_sums.txt. One that is not listed there is trusted from ziglang.org,
# and from a mirror only through Zig's own signature, which needs `minisign`
# (the Nix shell has it). The trusted comment must name the file asked for, or a
# mirror could hand over a different, validly signed build.
kept_copy="https://github.com/Lightning-Studio-Soft/zigame/releases/download/zig-${want%%+*}"
zig_pubkey="RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U"
download() { # <asset> <output file>
  local listed mirrors mirror verdict
  listed="$(awk -v asset="$1" '$2 == asset { print $1 }' "$sums" 2>/dev/null || true)"
  if curl -fsSL -o "$2" "$url" 2>/dev/null; then
    [[ -z "$listed" || "$(sha256 "$2")" == "$listed" ]] && return 0
    echo "$url is not the archive tools/zig_sums.txt names" >&2
  fi
  [[ "$want" == *-dev.* ]] || return 1
  [[ -n "$listed" ]] || command -v minisign >/dev/null || { echo "$url is gone; install minisign to take a signed copy from a community mirror" >&2; return 1; }
  mirrors="$(curl -fsSL --retry 3 https://ziglang.org/download/community-mirrors.txt || true)"
  for mirror in "$kept_copy" $mirrors; do
    curl -fsSL --connect-timeout 15 -o "$2" "$mirror/$1?source=zigame-zig-bump" 2>/dev/null || continue
    if [[ -n "$listed" ]]; then
      [[ "$(sha256 "$2")" == "$listed" ]] && { echo "took it from $mirror (SHA-256 verified)"; return 0; }
    elif curl -fsSL -o "$2.minisig" "$mirror/$1.minisig?source=zigame-zig-bump" &&
      verdict="$(minisign -Vm "$2" -x "$2.minisig" -P "$zig_pubkey")" && grep -qF "file:$1"$'\t' <<<"$verdict"; then
      rm -f "$2.minisig"
      echo "took it from $mirror (signature verified)"
      return 0
    fi
    echo "the copy on $mirror is not $1; trying the next mirror" >&2
  done
  rm -f "$2" "$2.minisig"
  echo "no mirror has $1 any more" >&2
  return 1
}

# A package put where the build would fetch it to: zig-pkg/<the hash its
# build.zig.zon names>. Best effort: without it the build tries the site itself.
seed() { # <package hash> <sha256 of the archive> <url>...
  local slot="$root/zig-pkg/$1" sum="$2" tmp from
  [[ -d "$slot" ]] && return 0
  shift 2
  tmp="$(mktemp -d)"
  for from in "$@"; do
    curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp/package.tar.xz" "$from" 2>/dev/null || continue
    [[ "$(sha256 "$tmp/package.tar.xz")" == "$sum" ]] || continue
    mkdir -p "$tmp/package" "$root/zig-pkg"
    tar -xJf "$tmp/package.tar.xz" -C "$tmp/package" --strip-components=1 && mv "$tmp/package" "$slot" && break
  done
  rm -rf "$tmp"
  if [[ -d "$slot" ]]; then echo "ready: ${slot#"$root"/}"; else echo "${slot#"$root"/} could not be made ready; the build will fetch it" >&2; fi
}

dest="$install_root/zig-$want"
if compgen -G "$dest/zig-*/zig" >/dev/null || compgen -G "$dest/zig-*/zig.exe" >/dev/null; then
  echo "already installed: $dest"
else
  mkdir -p "$dest"
  echo "downloading $url"
  download "$asset" "$dest/$asset"
  case "$ext" in
    zip)
      # Git Bash's GNU tar cannot read zip; Windows ships bsdtar in System32.
      if [[ -x /c/Windows/System32/tar.exe ]]; then /c/Windows/System32/tar.exe -xf "$dest/$asset" -C "$dest"; else unzip -q "$dest/$asset" -d "$dest"; fi ;;
    tar.xz) tar -xf "$dest/$asset" -C "$dest" ;;
  esac
  rm -f "$dest/$asset"
  echo "installed: $dest"
fi

# FreeType, through dvui: the same archive from its download mirror, then its site.
freetype="releases/freetype/freetype-2.14.3.tar.xz"
seed N-V-__8AAJo-LAHFNfa0p0oMQqmwlBEAZMOeo03azXgrKLTT 36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f \
  "https://download-mirror.savannah.gnu.org/$freetype" "https://download.savannah.gnu.org/$freetype"

# GitHub Actions: the pinned Zig on the PATH of the steps that follow.
if [[ -n "${GITHUB_PATH:-}" ]]; then
  for found in "$dest"/zig-*/; do
    found="${found%/}"
    if [[ "$os" == windows ]]; then found="$(cygpath -w "$found")"; fi
    echo "$found" >> "$GITHUB_PATH"
  done
fi

if [[ -n "${1:-}" ]]; then
  printf '%s\n' "$want" > "$root/.zigversion"
  echo "pinned .zigversion = $want"
  echo "then put the new archives' SHA-256 in tools/zig_sums.txt (CI installs from it) and keep a copy of them in a release named zig-${want%%+*}"
  echo "next: tools/zig build test   # refresh dependency hashes on mismatch, record migrations in the zig-toolchain skill"
fi
