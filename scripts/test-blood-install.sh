#!/bin/bash
# Offline installer regression tests. Run only a copy with a tiny fixture SDK.
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d /tmp/blood-install.XXXXXX)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" LIMBRI_DATA_DIR="$work/data" TMPDIR="$work/tmp"
export FIXTURE="$work/sdk.tgz" LOG="$work/downloads"
unset LIMBRI_BLOOD_ARCHIVE
mkdir -p "$HOME" "$LIMBRI_DATA_DIR" "$TMPDIR" "$work"/{bin,scripts,src,fixture}
cd "$work"
cat > fixture/blood <<'SDK'
#!/bin/bash
echo "fixture $*"
SDK
chmod +x fixture/blood
tar -czf "$FIXTURE" -C fixture blood
size="$(stat -f%z "$FIXTURE")"
digest="$(shasum -a 256 "$FIXTURE" | cut -d ' ' -f1)"
sed -e "s/^ARCHIVE_BYTES=.*/ARCHIVE_BYTES=$size/" -e "s/^SHA256=.*/SHA256=$digest/" \
    "$source_dir/blood" > scripts/blood
version="$(sed -n 's/^VERSION=//p' scripts/blood)"
sdk=target/blood-sdk
partial="$sdk/blood-$version-macos-arm64.tar.gz.part"
head -c 16 "$FIXTURE" > prefix
# A same-length corrupt response must fail the real checksum check.
dd if=/dev/zero of=bad.tgz bs="$size" count=1 2>/dev/null

cat > bin/curl <<'MOCK'
#!/bin/bash
set -eu
resume=no
while [ "$#" -gt 0 ]; do
    case "$1" in
        --continue-at) shift; resume="$1" ;;
        -o) shift; out="$1" ;;
    esac
    shift
done
offset=0
if [[ "$resume" == - && -s "$out" ]]; then offset="$(stat -f%z "$out")"; fi
echo "$MODE $offset" >> "$LOG"
case "$MODE" in
    interrupt) head -c 16 "$FIXTURE" > "$out"; exit 18 ;;
    corrupt) cp bad.tgz "$out"; exit 0 ;;
    no-range) if (( offset > 0 )); then exit 33; fi ;;
    ok) ;;
    *) exit 99 ;;
esac
if (( offset > 0 )); then
    tail -c "+$((offset + 1))" "$FIXTURE" >> "$out"
else
    cp "$FIXTURE" "$out"
fi
MOCK
printf '#!/bin/bash\nexit 0\n' > bin/sleep
chmod +x bin/curl bin/sleep
export PATH="$work/bin:/usr/bin:/bin"
: > "$LOG"

fail() {
    cat stderr "$LOG" >&2
    echo "FAIL: $*" >&2
    exit 1
}

install_sdk() {
    MODE="$1" bash scripts/blood check > stdout 2> stderr
}

expect_failure() {
    if install_sdk "$1"; then fail "unexpected install: $1"; fi
    [[ ! -e "$sdk/checked" ]] || fail "published failed install"
    if compgen -G "$sdk/install.*" >/dev/null; then fail "stage leaked"; fi
    grep -q "$2" stderr stdout || fail "missing error: $2"
}

expect_success() {
    install_sdk "$1" || fail "install: $1"
    [[ "$(tail -n 1 stdout)" == 'fixture check' ]] || fail "SDK did not run"
    [[ ! -e "$partial" ]] || fail "partial left after install"
}

expect_failure interrupt 'Download failed'
cmp prefix "$partial"
[[ "$(wc -l < "$LOG")" -eq 4 ]] || fail "retry count"
LIMBRI_BLOOD_ARCHIVE="$work/bad.tgz" expect_failure offline FAILED
cmp prefix "$partial"
expect_success ok
grep -qx 'ok 16' "$LOG" || fail "did not resume"
cp "$LOG" before
LIMBRI_BLOOD_ARCHIVE="$work/bad.tgz" expect_success offline
cmp before "$LOG"
cmp fixture/blood "$sdk/checked/blood"
echo 'PASS interrupted download, local checksum failure, resume and cache reuse'

mv "$sdk/checked" first-install
expect_failure corrupt FAILED
[[ ! -e "$partial" ]] || fail "cached corrupt response"
expect_success ok
echo 'PASS corrupt download and clean retry'

mv "$sdk/checked" second-install
cp prefix "$partial"
expect_success no-range
grep -qx 'no-range 16' "$LOG" || fail "skipped resume attempt"
grep -qx 'no-range 0' "$LOG" || fail "missing full retry"
echo 'PASS server refused resume and full retry succeeded'
