#!/usr/bin/env bash
# Test make_msi.sh and check_msi.sh without Windows and without installing anything: make an
# MSI from a stand-in zip, read it back, and check that check_msi.sh refuses an installer
# made for every user. Needs wixl and msiinfo (msitools) and zip; skips without them.
#
#   tools/release/msi_test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
for tool in "${WIXL:-wixl}" msiinfo zip unzip; do
    command -v "$tool" >/dev/null || { echo "msi_test: skipped, $tool is not on PATH (msitools)"; exit 0; }
done
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/zip/zigame" "$work/tools"
printf 'MZ stand-in' > "$work/zip/zigame/zigame.exe"
echo licence > "$work/zip/zigame/LICENSE"
echo notices > "$work/zip/zigame/THIRD_PARTY_NOTICES.md"
(cd "$work/zip" && zip -qr ../zigame-windows-x86_64.zip zigame)

"$here/make_msi.sh" "$work/zigame-windows-x86_64.zip" 1.2.3 "$work/out" >/dev/null 2>"$work/wixl.log" \
    || { cat "$work/wixl.log" >&2; exit 1; }
"$here/check_msi.sh" "$work/out/zigame-windows-x86_64.msi" 1.2.3 >"$work/good.txt" \
    || { cat "$work/good.txt" >&2; echo "msi_test: FAIL, the MSI made does not pass its check" >&2; exit 1; }
if "$here/check_msi.sh" "$work/out/zigame-windows-x86_64.msi" 1.2.4 >/dev/null 2>&1; then
    echo "msi_test: FAIL, the check passed an MSI of another version" >&2; exit 1
fi

# The same installer for every user must fail the check: it would ask for an administrator.
sed 's/InstallScope="perUser"/InstallScope="perMachine"/' "$here/zigame.wxs" > "$work/tools/zigame.wxs"
cp "$here/make_msi.sh" "$here/check_msi.sh" "$work/tools/"
"$work/tools/make_msi.sh" "$work/zigame-windows-x86_64.zip" 1.2.3 "$work/machine" >/dev/null 2>&1
if "$work/tools/check_msi.sh" "$work/machine/zigame-windows-x86_64.msi" 1.2.3 >"$work/machine.txt" 2>&1; then
    echo "msi_test: FAIL, the check passed an installer for every user" >&2; exit 1
fi
grep -q "FAIL  per user, no administrator prompt" "$work/machine.txt" \
    || { cat "$work/machine.txt" >&2; echo "msi_test: FAIL, the check did not name the administrator prompt" >&2; exit 1; }
echo "msi_test: ok"
