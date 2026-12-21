#!/usr/bin/env bash
# Tests for tools/ci/mac_app.sh, the macOS job's check of a packaged game: every check must fail
# on the fault it is there for, or it guards nothing. Stand-ins for zigame, plutil, codesign and
# file answer here, so it runs on any machine; CI runs it before it trusts the script:
#
#   bash tools/ci/mac_app_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin"

# The stand-in zigame: `new` makes a folder, `build` the bundle a flag asks for, each launcher a
# script that notes the HOME it ran with and exits FAKE_PLAY_<kind> (0). FAKE_EXTRA puts a second
# file in Contents/MacOS; FAKE_NO_UNPACK makes a single file that unpacks nothing.
cat > "$scratch/zigame" <<'EOF'
#!/usr/bin/env bash
command="$1"
shift
case "$command" in
    new) mkdir -p "$1" && echo '{}' > "$1/project.json"; exit ;;
    build) ;;
    *) exit 64 ;;
esac
out="" kind=folder
shift
while [ $# -gt 0 ]; do
    case "$1" in
        --out) out="$2"; shift ;;
        --mac-app) kind=app ;;
        --single-file) kind=single ;;
    esac
    shift
done
launcher() { # <path> <kind>
    mkdir -p "$(dirname "$1")"
    printf '#!/usr/bin/env bash\necho "%s $HOME" >> "$FAKE_RUNS"\n%s\nexit "${FAKE_PLAY_%s:-0}"\n' "$2" \
        "$([ "$2" = single ] && [ -z "${FAKE_NO_UNPACK:-}" ] && echo 'mkdir -p "$XDG_DATA_HOME/zigame/games/Packcheck-0123"')" "$2" > "$1"
    chmod +x "$1"
}
case "$kind" in
    folder) launcher "$out/Packcheck/Packcheck" folder ;;
    single) launcher "$out/Packcheck-single/Packcheck" single ;;
    app)
        contents="$out/Packcheck.app/Contents"
        launcher "$contents/MacOS/Packcheck" app
        mkdir -p "$contents/Resources/game"
        printf '<plist><dict><key>CFBundleExecutable</key><string>Packcheck</string></dict></plist>\n' > "$contents/Info.plist"
        printf 'APPL????' > "$contents/PkgInfo"
        echo '{}' > "$contents/Resources/zigame-launch.json"
        echo '{}' > "$contents/Resources/game/project.json"
        [ -n "${FAKE_EXTRA:-}" ] && echo '{}' > "$contents/MacOS/zigame-launch.json"
        ;;
esac
exit 0
EOF
# plutil: -lint exits FAKE_LINT (0); -extract reads the key's string.
cat > "$scratch/bin/plutil" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = -lint ]; then echo "$2: ${FAKE_LINT_SAYS:-OK}"; exit "${FAKE_LINT:-0}"; fi
sed -n 's|.*<key>CFBundleExecutable</key><string>\([^<]*\)</string>.*|\1|p' "${@: -1}"
EOF
# codesign: what a valid ad-hoc signature prints, or a refusal with FAKE_SIGNATURE=1.
cat > "$scratch/bin/codesign" <<'EOF'
#!/usr/bin/env bash
echo "${@: -1}: ${FAKE_SIGNATURE_SAYS:-valid on disk}" >&2
exit "${FAKE_SIGNATURE:-0}"
EOF
# file: an arm64 Mach-O, or what FAKE_KIND says.
cat > "$scratch/bin/file" <<'EOF'
#!/usr/bin/env bash
echo "${FAKE_KIND:-Mach-O 64-bit executable arm64}"
EOF
chmod +x "$scratch/zigame" "$scratch/bin/"*

# check <name> <exit code> [<words the output must have>]: mac_app.sh with whatever FAKE_* is set.
check() {
    local name="$1" want="$2" words="${3:-}" code
    export FAKE_RUNS="$scratch/runs"
    : > "$FAKE_RUNS"
    PATH="$scratch/bin:$PATH" bash tools/ci/mac_app.sh "$scratch/zigame" "$scratch/work" > "$scratch/out" 2>&1
    code=$?
    if [ "$code" = "$want" ] && { [ -z "$words" ] || grep -qF -- "$words" "$scratch/out"; }; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code, want $want${words:+ and \"$words\"}"
        sed 's/^/  | /' "$scratch/out" | tail -12
        failed=$((failed + 1))
    fi
}

check "a sound .app, folder bundle and single file pass" 0 "the Mac's packaged game: all of it holds"
if [ "$(cut -d' ' -f1 "$FAKE_RUNS" | tr '\n' ' ')" = "folder app single " ]; then passed=$((passed + 1)); else
    echo "FAIL each of the three plays once: $(tr '\n' ' ' < "$FAKE_RUNS")"
    failed=$((failed + 1))
fi
if [ "$(cut -d' ' -f2 "$FAKE_RUNS" | sort -u)" = "$scratch/work/home" ]; then passed=$((passed + 1)); else
    echo "FAIL every game runs with its HOME in the work folder: $(tr '\n' ' ' < "$FAKE_RUNS")"
    failed=$((failed + 1))
fi

FAKE_SIGNATURE=1 FAKE_SIGNATURE_SAYS="a sealed resource is missing or invalid" \
    check "a signature codesign refuses fails, with codesign's words" 1 "a sealed resource is missing or invalid"
FAKE_LINT=1 FAKE_LINT_SAYS="Encountered unexpected character" \
    check "an Info.plist plutil refuses fails, with plutil's words" 1 "Encountered unexpected character"
FAKE_EXTRA=1 check "a second file in Contents/MacOS fails, naming what is there" 1 "Contents/MacOS holds 'Packcheck zigame-launch.json'"
FAKE_KIND="Mach-O 64-bit executable x86_64" check "a launcher that is not for arm64 fails" 1 "is not an arm64 Mach-O executable: Mach-O 64-bit executable x86_64"
FAKE_PLAY_app=3 check "a .app that does not play fails, with its exit code" 1 "the .app did not play (exit 3)"
FAKE_PLAY_single=1 check "a single file that does not play fails" 1 "the single file did not play (exit 1)"
FAKE_NO_UNPACK=1 check "a single file that unpacks nothing fails" 1 "the single file left nothing in its data folder"
FAKE_PLAY_folder=2 check "a folder bundle that does not play fails, and the rest still runs" 1 "the folder bundle did not play (exit 2)"
if [ "$(cut -d' ' -f1 "$FAKE_RUNS" | tr '\n' ' ')" = "folder app single " ]; then passed=$((passed + 1)); else
    echo "FAIL after one failure the other two still play: $(tr '\n' ' ' < "$FAKE_RUNS")"
    failed=$((failed + 1))
fi

bash tools/ci/mac_app.sh > /dev/null 2>&1
if [ $? = 2 ]; then passed=$((passed + 1)); else echo "FAIL no zigame is a usage error"; failed=$((failed + 1)); fi

echo "tools/ci/mac_app_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
