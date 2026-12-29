#!/usr/bin/env bash
# Offline test of the "Publish release" step in release-binaries.yml. gh is a stub that
# keeps one release in a local folder. Needs jq.
# Usage: tests/publish_step_test.sh [path to release-binaries.yml]
set -euo pipefail

WORKFLOW="${1:-$(cd "$(dirname "$0")/.." && pwd)/.github/workflows/release-binaries.yml}"
T=$(mktemp -d)
trap 'rm -rf "${T:?}"' EXIT
mkdir "$T/stubs"

# The run block of the last step
awk '/- name: Publish release$/ { step = 1 }
    run { sub(/^        /, ""); print }
    step && /^      run: \|$/ { run = 1 }' "$WORKFLOW" > "$T/step.sh"
[[ -s "$T/step.sh" ]] || { echo "Publish step not found"; exit 1; }

# State in $S: release (exists if published), tag (commit), assets/ID (name, then content).
# After each call, "missing" gets the number of release files that users cannot download.
cat > "$T/stubs/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
call="$*"
echo "$call" >> "$S/log"
[[ -z "${FAIL:-}" || "$call" != *"$FAIL"* ]] || { echo '{"message": "Server Error"}'; exit 1; }
[[ -z "${FAIL_DIRECT:-}" || "$call" != *"$FAIL_DIRECT"* ]] || { echo '{"message": "Server Error"}'; exit 1; }
filter=.
for ((i = 1; i < $#; i++)); do [[ "${!i}" != --jq ]] || { j=$((i + 1)); filter="${!j}"; }; done
upload() {
    local file id
    for file; do
        [[ -f "$file" ]] || continue
        [[ "$(grep -c "" "$S/uploaded")" != "${FAIL_AFTER_UPLOADS:-}" ]] || exit 1
        echo "$file" >> "$S/uploaded"
        id=$(($(cat "$S/next_id") + 1)); echo "$id" > "$S/next_id"
        ! old=$(grep -lxF "${file##*/}" "$S"/assets/* 2>/dev/null) || rm $old
        { echo "${file##*/}"; cat "$file"; } > "$S/assets/$id"
    done
}
case "$call" in
    "api --paginate repos/o/r/releases?"*)
        { echo '{"tag_name": "latest-master", "draft": true}'
          [[ ! -e "$S/release" ]] || echo '{"tag_name": "latest-master", "draft": false}'
        } | jq -s . | if [[ -e "$S/release" ]]; then cat; else jq '.[:1]'; fi | jq -r "$filter" ;;
    "api repos/o/r/compare/latest-master...new "*) jq -nr "{status: \"$STATUS\"} | $filter" ;;
    "api repos/o/r/releases/tags/latest-master "*)
        for file in "$S"/assets/*; do
            jq -n --arg name "$(head -n 1 "$file")" --arg id "${file##*/}" '{$name, $id}'
        done | jq -s '{assets: .}' | jq -r "$filter" ;;
    "api --silent --method DELETE repos/o/r/releases/assets/"*) rm "$S/assets/${call##*/}" ;;
    "api --silent --method PATCH repos/o/r/releases/assets/"*" -f name="*)
        id="${5##*/}"; name="${7#name=}"
        ! grep -qxF "$name" "$S"/assets/* || exit 1
        { echo "$name"; tail -n +2 "$S/assets/$id"; } > "$S/tmp"; mv "$S/tmp" "$S/assets/$id" ;;
    "api --silent --method PATCH repos/o/r/git/refs/tags/latest-master -f sha=new -F force=true")
        [[ -e "$S/tag" ]]; echo new > "$S/tag" ;;
    "release create latest-master "*) [[ ! -e "$S/release" ]]; touch "$S/release"
        [[ -e "$S/tag" ]] || echo new > "$S/tag"
        upload "${@:4}" ;;
    "release upload latest-master "*" --clobber") upload "${@:4}" ;;
    "release edit latest-master "*" --target new "*) ;;
    *) echo "unexpected: gh $call" >&2; exit 1 ;;
esac
present=0
for name in $NAMES; do ! grep -qxF "$name" "$S"/assets/* 2>/dev/null || present=$((present + 1)); done
echo $((7 - present)) >> "$S/missing"
STUB
chmod +x "$T/stubs/gh"
export S="$T/state" STATUS FAIL FAIL_DIRECT
export NAMES="axectl-linux-aarch64.tar.gz axectl-linux-x86_64.tar.gz axectl-macos-aarch64.tar.gz \
axectl-macos-x86_64.tar.gz axectl-windows-x86_64.zip axectl.sh checksums.txt"

# with_release old: a release of an older build. with_release none: no release yet.
with_release() {
    rm -rf "${S:?}"; mkdir -p "$S/assets"; echo 0 > "$S/next_id"; : > "$S/missing"
    STATUS=ahead FAIL= FAIL_DIRECT=
    [[ "$1" == old ]] || return 0
    touch "$S/release"; echo old > "$S/tag"
    for name in $NAMES; do
        echo $(($(cat "$S/next_id") + 1)) > "$S/next_id"
        printf '%s\nold\n' "$name" > "$S/assets/$(cat "$S/next_id")"
    done
}
publish() {
    rm -rf "${T:?}/work"; mkdir -p "$T/work/release-files"; : > "$S/log"; : > "$S/uploaded"
    for name in $NAMES; do echo new > "$T/work/release-files/$name"; done
    status=0
    (cd "$T/work" && PATH="$T/stubs:$PATH" GH_REPO=o/r TAG=latest-master DRAFT=latest-master-draft \
        GITHUB_SHA=new bash -e "$T/step.sh") > "$T/out" 2>&1 || status=$?
}
failures=0
check() {
    if "${@:2}"; then
        echo "ok: $1"
    else
        echo "FAILED: $1 (status $status, output: $(cat "$T/out"))"
        failures=$((failures + 1))
    fi
}
# All seven files have content $1, nothing else is in the release, and the tag is at $1
release_is() {
    [[ "$(cat "$S/tag")" == "$1" && "$(cat "$S"/assets/* | sort)" == "$(
        for name in $NAMES; do echo "$name"; echo "$1"; done | sort)" ]]
}
published() { [[ "$status" == 0 ]] && release_is new; }
refused() { [[ "$status" != 0 ]] && release_is old && ! grep -Eq 'release (create|upload|edit|delete)|--method' "$S/log"; }

for failed_call in /releases? /compare/; do
    with_release old; FAIL=$failed_call; publish
    check "refuses when the $failed_call API call fails" refused
done
for STATUS in diverged behind ""; do
    result=$STATUS; with_release old; STATUS=$result; publish
    check "refuses when the comparison is '$result'" refused
done
for result in ahead identical; do
    with_release old; STATUS=$result; publish
    check "updates the release when the comparison is '$result'" published
    check "keeps all files but the one being renamed available" \
        eval '[[ "$(sort -n "$S/missing" | tail -n 1)" -le 1 ]]'
done

with_release old; FAIL="release upload"; publish
check "keeps the old release when an upload fails" eval '[[ "$status" != 0 ]] && release_is old'
staged_files() { grep -l '^staged\.' "$S"/assets/*; }
with_release old; FAIL_AFTER_UPLOADS=3 publish
check "uploads some files before the failure" test "$(grep -c "" "$S/uploaded")" == 3
check "removes the staged files when an upload fails midway" eval '[[ "$status" != 0 ]] && release_is old'
publish
check "publishes when the failed upload is run again" published
with_release old; FAIL_AFTER_UPLOADS=3 FAIL="--method DELETE" publish
check "fails when the staged files cannot be removed" eval '[[ "$status" != 0 ]] && staged_files > /dev/null'
with_release old; FAIL="git/refs/tags/latest-master"; publish
check "keeps the old release when moving the tag fails" eval '[[ "$status" != 0 ]] && release_is old'
check "removes staged files when moving the tag fails" eval '! staged_files > /dev/null'

with_release old; FAIL="-f name=axectl.sh"; publish
check "recovers via direct upload when rename fails so no asset is missing" published
check "leaves no staged files after rename fallback" eval '! staged_files > /dev/null'

with_release old; FAIL="-f name=axectl.sh"; FAIL_DIRECT="release-files/axectl.sh"; publish
check "reports when both rename and fallback upload fail" test "$status" != 0
check "advances the tag before rename so older commits cannot downgrade" eval '[[ "$(cat "$S/tag")" == new ]]'
check "removes the staged files when promotion fails" eval '! staged_files > /dev/null'
FAIL=; FAIL_DIRECT=; STATUS=behind; publish
check "refuses an older commit after a failed promotion" eval '[[ "$status" != 0 ]]'
FAIL=; FAIL_DIRECT=; STATUS=identical; publish
check "completes the release when the failed run is run again" published

with_release none; publish
check "creates the first release" published
with_release none; echo old > "$S/tag"; publish
check "moves a tag that has no release" published

(( failures == 0 )) || { echo "$failures check(s) failed"; exit 1; }
echo "All publish step checks passed"
