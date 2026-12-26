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
fail=0 out=/dev/stdout url=
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift ;;
        --connect-timeout) shift ;;
        -*) [[ "$1" != *f* ]] || fail=1 ;;
        *) url="$1" ;;
    esac
    shift
done
file="$WWW/${url##*/}"
echo "${url##*/}" >> "$LOG"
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
chmod +x "$T"/stubs/*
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
    output=$(PATH="$T/stubs:$PATH" AXECTL_INSTALL_DIR="$T/bin" \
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

fresh_install_dir; mkdir "$T/bin"; mv "$T/wrapper/axectl.sh" "$T/bin/axectl"
ln -s "$T/bin/axectl" "$T/wrapper/axectl.sh"; run
check "refuses to replace itself" says "over the wrapper script"

(( failures == 0 )) || { echo "$failures check(s) failed"; exit 1; }
echo "All axectl.sh checks passed"
