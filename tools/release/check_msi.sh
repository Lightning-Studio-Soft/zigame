#!/usr/bin/env bash
# Read a zigame .msi back without installing it (docs/PACKAGING.md -> "The MSI"): per user
# with no administrator prompt, into %LOCALAPPDATA%\Programs\zigame, the four files, the Start
# menu entry, and a major upgrade that replaces any other version. Needs msiinfo (msitools).
#
#   tools/release/check_msi.sh <zigame-windows-x86_64.msi> <version>
set -euo pipefail

die() { echo "check_msi: $*" >&2; exit 1; }

[ $# -eq 2 ] || { sed -n '2,7p' "$0" >&2; exit 2; }
msi="$1"
version="$2"
command -v msiinfo >/dev/null || die "msiinfo is not on PATH (msitools)"
[ -f "$msi" ] || die "no such file: $msi"

failed=0
check() { # <what> <command...>
    local what="$1"
    shift
    if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; failed=1; fi
}
table() { msiinfo export "$msi" "$1" | tr -d '\r'; }

suminfo="$(msiinfo suminfo "$msi" | tr -d '\r')"
# The Word Count property (msiinfo calls it Source): 10 = compressed (2) + no elevation (8),
# so Windows asks for no administrator.
check "per user, no administrator prompt (Word Count 10)" grep -Eq '^Source: 10 ' <<<"$suminfo"
check "x64 package" grep -Eq '^Template: x64;' <<<"$suminfo"
property="$(table Property)"
check "ProductVersion $version" grep -Eq "^ProductVersion	$version\$" <<<"$property"
check "no ALLUSERS (a per-user install)" bash -c '! grep -q "^ALLUSERS	" <<<"$0"' "$property"
check "Manufacturer Lightning Studio LLC" grep -Eq '^Manufacturer	Lightning Studio LLC$' <<<"$property"
check "UpgradeCode never changes" grep -Eq '^UpgradeCode	\{20C1043A-8E2F-4B57-931C-B4A864464A9A\}$' <<<"$property"
check "an icon in Settings -> Apps" grep -Eq '^ARPPRODUCTICON	zigame.exe$' <<<"$property"
directory="$(table Directory)"
check "under LocalAppDataFolder\\Programs\\zigame" bash -c 'grep -q "^UserPrograms	LocalAppDataFolder	Programs$" <<<"$0" && grep -q "^INSTALLDIR	UserPrograms	zigame$" <<<"$0"' "$directory"
files="$(table File)"
for name in zigame.exe LICENSE THIRD_PARTY_NOTICES.md zigame-install.json; do
    check "file $name" grep -Eq "	$name	" <<<"$files"
done
check "a Start menu entry" grep -Eq '^StartMenuShortcut	ProgramMenuFolder	zigame	StartMenu	\[INSTALLDIR\]zigame.exe' <<<"$(table Shortcut)"
upgrade="$(table Upgrade)"
code='\{20C1043A-8E2F-4B57-931C-B4A864464A9A\}'
# UpgradeCode, VersionMin, VersionMax, Language, Attributes, Remove, ActionProperty; no row
# carries OnlyDetect (2), so each version found is removed.
check "an older version is replaced" grep -Eq "^$code		$version		1		WIX_UPGRADE_DETECTED\$" <<<"$upgrade"
check "the same version again is replaced" grep -Eq "^$code	$version	$version		769		WIX_SAME_VERSION_UPGRADE_DETECTED\$" <<<"$upgrade"
check "a newer version is replaced (Go back)" grep -Eq "^$code	$version			1		WIX_DOWNGRADE_DETECTED\$" <<<"$upgrade"
check "the older version is removed during the install" grep -Eq '^RemoveExistingProducts	' <<<"$(table InstallExecuteSequence)"
[ "$failed" -eq 0 ] || die "$msi does not hold what zigame's installer must"
echo "$msi: every check passed"
