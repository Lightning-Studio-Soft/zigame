#!/usr/bin/env bash
# tools/server/build.sh <project> [--tag NAME] [--only stripped|debug] [--work DIR]
#
# Build the dedicated server's images (tools/server/Dockerfile) on this machine from one build of
# zigame-server (`zig build server`: `serve` with no graphics code, ReleaseFast,
# x86_64-linux-gnu.2.36). Each image's build context holds only its binary and a copy of
# <project> (its .git and caches left out); then `docker build --pull=never` (podman's docker
# works the same). The base image must already be here (debian:bookworm-slim). Nothing is pushed:
# the images stay in this machine's store. Run it in `nix develop` on NixOS.
#
# Two images, the rule:
# - NAME (default zigame-server:local): the binary without its debug info (`objcopy
#   --strip-debug`, or `llvm-objcopy`); a panic's stack trace names each function but not its
#   file and line.
# - NAME-debug (zigame-server:local-debug; a NAME with no tag gets :debug): the same binary with
#   its debug info, so a trace names the file and line too.
# --only builds one of them.
set -eu
cd "$(dirname "$0")/../.." || exit 2
usage="usage: tools/server/build.sh <project> [--tag NAME] [--only stripped|debug] [--work DIR]"
project=""
tag="zigame-server:local"
only=""
work=".zig-cache/server-image"
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) shift; tag="${1:-}" ;;
        --only) shift; only="${1:-}" ;;
        --work) shift; work="${1:-}" ;;
        -*) echo "$usage" >&2; exit 2 ;;
        *) project="$1" ;;
    esac
    shift
done
[ -n "$project" ] && [ -f "$project/project.json" ] || { echo "$usage (a folder with project.json)" >&2; exit 2; }
case "$only" in "" | stripped | debug) ;; *) echo "$usage" >&2; exit 2 ;; esac
[ -n "$tag" ] && [ -n "$work" ] || { echo "$usage" >&2; exit 2; }
# The debug image's name: a tag gains -debug, a bare name gains :debug (a registry's port is not a tag).
case "${tag##*/}" in
    *:*) debug_tag="$tag-debug" ;;
    *) debug_tag="$tag:debug" ;;
esac
engine="$(command -v docker || command -v podman || true)"
[ -n "$engine" ] || { echo "server image: neither docker nor podman is installed" >&2; exit 2; }
objcopy=""
if [ "$only" != debug ]; then
    objcopy="$(command -v objcopy || command -v llvm-objcopy || true)"
    [ -n "$objcopy" ] || { echo "server image: no objcopy or llvm-objcopy here to strip the debug info; install binutils, or build only the debug image with --only debug" >&2; exit 2; }
fi

# -Dgpu=false: the server needs no GPU dependency, and the step reads the binary it built for any
# graphics library's names before installing it (tools/server/link_check.zig).
tools/zig build server -Dgpu=false -Doptimize=ReleaseFast -Dtarget=x86_64-linux-gnu.2.36 --prefix "$work/out"
rm -rf "$work/project" "$work/context" "$work/context-debug"
mkdir -p "$work/project"
tar -C "$project" --exclude=.git --exclude=.zig-cache --exclude=.zigame --exclude=zig-out -cf - . | tar -C "$work/project" -xf -

# image <context dir> <tag> [strip]: stage the binary and the project, then build.
image() {
    mkdir -p "$1"
    cp "$work/out/bin/zigame-server" "$1/zigame-server"
    [ "${3:-}" != strip ] || "$objcopy" --strip-debug "$1/zigame-server"
    cp -R "$work/project" "$1/project"
    "$engine" build --pull=never -t "$2" -f tools/server/Dockerfile "$1"
    echo "server image: $2 (run: $engine run --rm -p 4242:4242/udp -p 127.0.0.1:4243:4243/tcp $2)"
}
[ "$only" = debug ] || image "$work/context" "$tag" strip
[ "$only" = stripped ] || image "$work/context-debug" "$debug_tag"
