#!/usr/bin/env bash
# Offline test of axectl.sh: curl is a stub that serves files from a local folder.
# Usage: tests/axectl_sh_test.sh [path to axectl.sh]
set -euo pipefail

SCRIPT="${1:-$(cd "$(dirname "$0")/.." && pwd)/axectl.sh}"
T=$(mktemp -d)
trap 'rm -rf "${T:?}"' EXIT
ASSET=axectl-linux-x86_64.tar.gz
mkdir "$T/stubs" "$T/www"

# Like curl: without -f, a missing file is a 404 page and exit code 0.
cat > "$T/stubs/curl" <<'STUB'
#!/usr/bin/env bash
fail=0 out=/dev/stdout url= limit= proto= tls12=0
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift ;;
        --proto) proto="$2"; shift ;;
        --tlsv1.2) tls12=1 ;;
        --connect-timeout) shift ;;
        --max-time) limit="$2"; shift ;;
        -*) [[ "$1" != *f* ]] || fail=1 ;;
        *) url="$1" ;;
    esac
    shift
done
file="$WWW/${url##*/}"
echo "${url##*/}" >> "$LOG"
# Only a process that holds the update lock downloads the checksums
if [[ -n "${OVERLAPS:-}" && "$url" == */checksums.txt ]]; then
    mkdir "$OVERLAPS.busy" 2>/dev/null || echo overlap >> "$OVERLAPS"
    sleep 0.3
    rmdir "$OVERLAPS.busy" 2>/dev/null
fi
[[ "$limit" =~ ^[1-9][0-9]*$ ]] || echo "no time limit" >> "$LOG"
[[ "$proto" == "=https" && "$tls12" == 1 ]] || echo "weak transport" >> "$LOG"
if [[ -f "$file" ]]; then
    cat "$file" > "$out"
elif (( fail )); then
    exit 22
else
    echo '<html>404 Not Found</html>' > "$out"
fi
STUB
cat > "$T/stubs/uname" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == -s ]] && echo Linux || echo x86_64
STUB
cat > "$T/stubs/tar" <<STUB
#!/usr/bin/env bash
echo tar >> "\$LOG"
exec "$(command -v tar)" "\$@"
STUB
# Kills the updating process right after rename number $KILL_AFTER_MV
cat > "$T/stubs/mv" <<STUB
#!/usr/bin/env bash
echo mv >> "\$LOG"
"$(command -v mv)" "\$@" || exit
[[ "\$(grep -cx mv "\$LOG")" != "\${KILL_AFTER_MV:-}" ]] || kill -9 "\$PPID"
STUB
# Another process replaces the old lock $REPLACE_LOCK right after its age was read
cat > "$T/stubs/find" <<STUB
#!/usr/bin/env bash
"$(command -v find)" "\$@"
if [[ "\$1" == "\${REPLACE_LOCK:-}" && ! -e "$T/replaced" ]]; then
    touch "$T/replaced"; rmdir "\$1"; mkdir "\$1"
fi
STUB
chmod +x "$T"/stubs/*
# The commands that axectl.sh needs, without flock, as on macOS
mkdir "$T/no-flock"
for tool in bash basename cat chmod cmp cut date dirname env find grep gzip head jq ln mkdir \
    mktemp mv rm rmdir sed sh sha256sum sleep timeout tr; do
    ln -s "$(command -v "$tool")" "$T/no-flock/$tool"
done
export WWW="$T/www" LOG="$T/log"

# Publish a build that prints $1, always under the tag latest-master
publish() {
    mkdir -p "$T/build/linux-x86_64"
    printf '#!/bin/sh\necho "%s $*"\n' "$1" > "$T/build/linux-x86_64/axectl"
    chmod +x "$T/build/linux-x86_64/axectl"
    tar -czf "$WWW/$ASSET" -C "$T/build" linux-x86_64
    (cd "$WWW" && sha256sum -- "$ASSET" > checksums.txt)
    echo '[{"tag_name": "latest-master"}]' > "$WWW/releases"
}

fresh_install_dir() {
    rm -rf "${T:?}/bin" "${T:?}/wrapper"
    mkdir "$T/wrapper"
    cp "$SCRIPT" "$T/wrapper/axectl.sh"
}

make_check_due() { rm -f "${T:?}/bin/.axectl.last_check" "${T:?}/bin/.axectl.next_check"; }

run() {
    : > "$LOG"
    status=0
    output=$(PATH="$T/stubs:${TOOLS:-$PATH}" AXECTL_INSTALL_DIR="$T/bin" \
        timeout 20 bash "$T/wrapper/axectl.sh" list 2>"$T/err") || status=$?
}

failures=0
check() {
    if "${@:2}"; then
        echo "ok: $1"
    else
        echo "FAILED: $1 (status $status, output '$output', stderr: $(cat "$T/err"))"
        failures=$((failures + 1))
    fi
}
runs() { [[ "$status" == 0 && "$output" == "$1 list" ]]; }
refuses() { [[ "$status" != 0 && ! -e "$T/bin/axectl" ]] && ! grep -qx tar "$LOG"; }
says() { grep -q "$1" "$T/err"; }
fetched() { grep -qx "$1" "$LOG"; }
not() { ! "$@"; }

publish v1; fresh_install_dir; run
check "installs a first binary" runs v1
check "downloaded the release archive" fetched "$ASSET"
check "gives every download a time limit" not fetched "no time limit"
check "enforces https and tls 1.2 on every download" not fetched "weak transport"
make_check_due; run
check "keeps running an unchanged build" runs v1
check "does not download an unchanged build again" not fetched "$ASSET"

publish v2; run
check "does not check again before the check is due" runs v1
make_check_due; run
check "updates to a new digest under the same tag" runs v2

# What the older axectl.sh left behind: the tag name and a recent check, but no digest
fresh_install_dir; mkdir "$T/bin"
printf '#!/bin/sh\necho "old $*"\n' > "$T/bin/axectl"; chmod +x "$T/bin/axectl"
echo latest-master > "$T/bin/.axectl.version"; touch "$T/bin/.axectl.last_check"
run
check "updates an install made by the older script" runs v2

publish v3; echo tampered >> "$WWW/$ASSET"; make_check_due; run
check "keeps the installed binary on a checksum mismatch" runs v2
check "reports the checksum mismatch" says "Checksum mismatch"
check "does not extract a mismatched archive" not fetched tar
fresh_install_dir; run
check "refuses a first install on a checksum mismatch" refuses

publish v3; : > "$WWW/checksums.txt"; fresh_install_dir; run
check "refuses an archive without a published checksum" refuses

publish v3; sed -i 's/$/ /' "$WWW/checksums.txt"; fresh_install_dir; run
check "refuses a checksum for a file name with a trailing space" refuses

publish v3; mv "$WWW/$ASSET" "$T/hidden"; fresh_install_dir; run
check "fails on HTTP 404 for the archive" refuses
mv "$T/hidden" "$WWW/$ASSET"; mv "$WWW/checksums.txt" "$T/hidden"; fresh_install_dir; run
check "fails on HTTP 404 for the checksums" refuses

publish v3; fresh_install_dir; run
mv "$WWW" "$T/offline"; make_check_due; run
check "runs the installed binary when the release is unreachable" runs v3
run
check "does not retry at once after a failed check" not fetched checksums.txt
check "leaves no temporary files" not compgen -G "$T/bin/.update.*"

# If the binary and its digest could differ, the script would take v5 for v4 when v4 is
# published again, and would never replace it.
mv "$T/offline" "$WWW"
for step in 1 2 3; do
    publish v4; cp -r "$WWW" "$T/v4"; fresh_install_dir; run
    publish v5; make_check_due; KILL_AFTER_MV=$step run
    check "still runs after a kill at rename $step" eval 'runs v4 || runs v5'
    rm -r "${WWW:?}"; mv "$T/v4" "$WWW"; make_check_due; run
    check "has the published build after a kill at rename $step" runs v4
done

fresh_install_dir; run; publish v5; make_check_due; run
check "keeps only the installed build" eval '[[ "$(ls "$T/bin/.axectl.releases" | wc -l)" == 1 ]]'

publish v6; make_check_due
mkdir "$T/bin/.axectl.lock.d"; run
check "runs the installed binary during another update" runs v5
check "does not update during another update" not fetched checksums.txt
check "does not remove another process's lock" test -d "$T/bin/.axectl.lock.d"
printf '%s\n' "$$" > "$T/bin/.axectl.lock.d/pid"
touch -d '1 hour ago' "$T/bin/.axectl.lock.d"
run
check "does not reclaim an old lock owned by a live process" test -d "$T/bin/.axectl.lock.d"
check "does not update while a live owner holds an old lock" not fetched checksums.txt
rm -f "$T/bin/.axectl.lock.d/pid"
rmdir "$T/bin/.axectl.lock.d"; run
check "updates once the other update has ended" runs v6

# Deterministic release tag: ignores unrelated stable tags in /releases and honors AXECTL_VERSION
echo '[{"tag_name": "v9.9.9"}, {"tag_name": "latest-master"}]' > "$WWW/releases"
make_check_due; run
check "follows latest-master even when other tags exist" runs v6
check "does not call /releases API" not fetched releases

TOOLS="$T/no-flock"
publish v7; make_check_due; mkdir "$T/bin/.axectl.lock.d"; run
check "runs the installed binary during another update, without flock" runs v6
check "does not update during another update, without flock" not fetched checksums.txt
touch -d '1 hour ago' "$T/bin/.axectl.lock.d"; run
check "removes the lock of a killed update, without flock" runs v7
check "releases the lock, without flock" not compgen -G "$T/bin/.axectl.lock.d*"

publish v8; make_check_due; mkdir "$T/bin/.axectl.lock.d"; touch -d '1 hour ago' "$T/bin/.axectl.lock.d"
REPLACE_LOCK="$T/bin/.axectl.lock.d" run
check "keeps a new lock that replaced the old one, without flock" test -d "$T/bin/.axectl.lock.d"
check "does not update under the lock of another process, without flock" not fetched checksums.txt

# An existing install recovers an abandoned .reclaim guard and stale lock in one invocation
fresh_install_dir; run; runs v8
publish v9; make_check_due
mkdir -p "$T/bin/.axectl.lock.d" "$T/bin/.axectl.lock.d.reclaim"
touch -d '1 hour ago' "$T/bin/.axectl.lock.d" "$T/bin/.axectl.lock.d.reclaim"
run
check "recovers stale lock and reclaim guard on an existing install" runs v9
publish v8

for round in 1 2 3; do
    rm -f "$T/overlaps"; fresh_install_dir; mkdir -p "$T/bin/.axectl.lock.d" "$T/bin/.axectl.lock.d.reclaim"
    touch -d '1 hour ago' "$T/bin/.axectl.lock.d" "$T/bin/.axectl.lock.d.reclaim"
    for i in 1 2 3 4 5 6; do
        (OVERLAPS="$T/overlaps" run; runs v8) & pids[i]=$!
    done
    ended=0
    for pid in "${pids[@]}"; do wait "$pid" || ended=1; done
    check "completes simultaneous runs that find an old lock ($round)" test "$ended" == 0
    check "lets one of them update at a time ($round)" not test -e "$T/overlaps"
    check "leaves no lock behind ($round)" not compgen -G "$T/bin/.axectl.lock.d*"
done

for TOOLS in "$PATH" "$T/no-flock"; do
    fresh_install_dir
    for i in 1 2 3 4; do
        (run; runs v8) & pids[i]=$!
    done
    ended=0
    for pid in "${pids[@]}"; do wait "$pid" || ended=1; done
    check "completes simultaneous first runs" test "$ended" == 0
done
TOOLS=

fresh_install_dir; mkdir "$T/bin"; mv "$T/wrapper/axectl.sh" "$T/bin/axectl"
ln -s "$T/bin/axectl" "$T/wrapper/axectl.sh"; run
check "refuses to replace itself" says "over the wrapper script"

# Optional build provenance attestation verification via AXECTL_VERIFY_ATTESTATION=1
cat > "$T/stubs/gh" <<'GHSTUB'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
[[ "${GH_ATTEST_FAIL:-0}" == "0" ]]
GHSTUB
chmod +x "$T/stubs/gh"
fresh_install_dir
GH_ATTEST_FAIL=1 AXECTL_VERIFY_ATTESTATION=1 run
check "refuses install when attestation verification fails" refuses
fresh_install_dir
GH_ATTEST_FAIL=0 AXECTL_VERIFY_ATTESTATION=1 run
check "installs when attestation verification succeeds" runs v8
check "pins release-binaries.yml signer workflow for latest-master" grep -q -- "--signer-workflow douglaz/axectl/.github/workflows/release-binaries.yml" "$LOG"
fresh_install_dir
GH_ATTEST_FAIL=0 AXECTL_VERSION=v1.0.0 AXECTL_VERIFY_ATTESTATION=1 run
check "pins release.yml signer workflow for tagged versions" grep -q -- "--signer-workflow douglaz/axectl/.github/workflows/release.yml" "$LOG"
# Interrupted unverified install leaves the cached release dir without .attested:
# opt-in verification must not activate it without verifying provenance first.
fresh_install_dir; run; runs v8
digest=$(cut -d ' ' -f 1 "$WWW/checksums.txt")
rm -f "$T/bin/axectl" "$T/bin/.axectl.releases/$digest/.attested"
GH_ATTEST_FAIL=1 AXECTL_VERIFY_ATTESTATION=1 run
check "refuses to activate an unattested cached release" refuses
GH_ATTEST_FAIL=0 AXECTL_VERIFY_ATTESTATION=1 run
check "verifies and activates previously unattested cached release" runs v8
check "stamps .attested marker with signer workflow" grep -qxF "douglaz/axectl/.github/workflows/release-binaries.yml" "$T/bin/.axectl.releases/$digest/.attested"
# Switching to a tagged channel with the same cached digest must still verify release.yml
rm -f "$T/bin/axectl"
GH_ATTEST_FAIL=1 AXECTL_VERSION=v1.0.0 AXECTL_VERIFY_ATTESTATION=1 run
check "rejects cached attestation from a different signer workflow" refuses
rm -f "$T/stubs/gh"

(( failures == 0 )) || { echo "$failures check(s) failed"; exit 1; }
echo "All axectl.sh checks passed"
