#!/usr/bin/env bash
set -euo pipefail

# Configuration
REPO="douglaz/axectl"
BINARY_NAME="axectl"
DEFAULT_INSTALL_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/${BINARY_NAME}/bin"
INSTALL_DIR="${AXECTL_INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}"
INSTALLED_BINARY="${INSTALL_DIR}/${BINARY_NAME}"
# Each build is in a folder named after the SHA-256 of its release archive, and the
# installed binary is a symlink into it. One rename changes both, so they always match.
# The release tag cannot tell builds apart: latest-master keeps its name when it is rebuilt.
RELEASES_DIR="${INSTALL_DIR}/.${BINARY_NAME}.releases"
LOCK_FILE="${INSTALL_DIR}/.${BINARY_NAME}.lock"
# Exit status of update_binary when another process is updating
LOCKED=75
# Time of the next update check, in seconds since the epoch
NEXT_CHECK_FILE="${INSTALL_DIR}/.${BINARY_NAME}.next_check"
# Determine script directory (only available when run as a file, not via stdin)
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SCRIPT_PATH="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
else
    SCRIPT_DIR=""
    SCRIPT_PATH=""
fi

fail() {
    echo "Error: $1" >&2
    exit 1
}

# fetch MAX_SECONDS CURL_ARGS...
# -f: the body of an HTTP error page must never pass for a download
fetch() {
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time "$@"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum < "$1"
    else
        shasum -a 256 < "$1"
    fi | cut -d ' ' -f 1
}

# Platform detection
detect_platform() {
    local os=$(uname -s | tr '[:upper:]' '[:lower:]')
    local arch=$(uname -m)
    
    case "$os" in
        linux)
            case "$arch" in
                x86_64) echo "linux-x86_64" ;;
                aarch64) echo "linux-aarch64" ;;
                *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
            esac
            ;;
        darwin)
            case "$arch" in
                x86_64) echo "macos-x86_64" ;;
                arm64) echo "macos-aarch64" ;;
                *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
            esac
            ;;
        mingw*|msys*|cygwin*)
            case "$arch" in
                x86_64) echo "windows-x86_64" ;;
                *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
            esac
            ;;
        *) echo "Unsupported OS: $os" >&2; exit 1 ;;
    esac
}

# Follow the rolling latest-master release by default, or an explicit tag via AXECTL_VERSION.
# Avoiding the /releases list keeps selection deterministic when stable tags also exist and
# avoids GitHub API rate limits.
get_latest_version() {
    echo "${AXECTL_VERSION:-latest-master}"
}

would_overwrite_wrapper() {
    local target_path="$1"

    if [[ -z "$SCRIPT_PATH" || ! -e "$SCRIPT_PATH" || ! -e "$target_path" ]]; then
        return 1
    fi

    [[ "$target_path" -ef "$SCRIPT_PATH" ]]
}

# Print the digest that checksums file $1 gives for release file $2. A line of
# sha256sum is the digest, a space, a space or "*", and the exact file name.
published_digest() {
    local line
    while IFS= read -r line; do
        if [[ "${line:64}" == "  $2" || "${line:64}" == " *$2" ]]; then
            echo "${line:0:64}"
            return
        fi
    done < "$1"
}

# Whether $1 exists and has not changed for more than 10 minutes
too_old() { [[ -n "$(find "$1" -prune -mmin +10 2>/dev/null)" ]]; }

# Release our unique owner marker inside lock directory $1 and remove $1 only if empty.
release_lock_dir() {
    local dir="$1" entry="$2"
    [[ -n "$entry" ]] || return 0
    if [[ -e "${dir}/${entry}" ]]; then
        rm -f "${dir}/${entry}" 2>/dev/null || true
        rmdir "$dir" 2>/dev/null || true
    fi
}

# Atomically create lock directory $1 and claim it with unique marker file $2
# (named owner.<pid_or_0>.<unique_token>). Because reclaim only unlinks specific
# previously observed owner.* filenames and relies on kernel-atomic rmdir (ENOTEMPTY
# when non-empty), a live lock cannot be removed by a concurrent reclaimer. If two
# processes somehow land markers in the same directory after an empty-dir ABA race,
# the post-create directory check sees >1 owner.* entries and backs off safely.
acquire_lock_dir() {
    local dir="$1" entry="$2"
    mkdir "$dir" 2>/dev/null || return 1
    if ! : > "${dir}/${entry}" 2>/dev/null; then
        return 1
    fi
    local nullglob_was_set=0
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    local entries=("${dir}"/owner.*)
    (( nullglob_was_set )) || shopt -u nullglob
    if (( ${#entries[@]} != 1 )) || [[ "${entries[0]}" != "${dir}/${entry}" ]]; then
        rm -f "${dir}/${entry}" 2>/dev/null || true
        rmdir "$dir" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Reclaim lock directory $1 only if every observed owner inside it is dead (subshell PID)
# or older than 10 minutes when PID is 0. Removes only the exact owner.* filenames snapshotted before
# checking, then calls rmdir so a newly created owner.* entry blocks removal with ENOTEMPTY.
reclaim_stale_dir() {
    local dir="$1"
    [[ -d "$dir" ]] || return 1

    local nullglob_was_set=0
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    local entries=("${dir}"/owner.*)
    (( nullglob_was_set )) || shopt -u nullglob

    if (( ${#entries[@]} > 0 )); then
        local f base rest pid
        for f in "${entries[@]}"; do
            [[ -f "$f" ]] || return 1
            base="${f##*/}"
            rest="${base#owner.}"
            pid="${rest%%.*}"
            if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
                kill -0 "$pid" 2>/dev/null && return 1
            else
                too_old "$f" || return 1
            fi
        done
        rm -f "${entries[@]}" 2>/dev/null || true
        rmdir "$dir" 2>/dev/null
        return $?
    fi

    # Legacy lock directory with pid file (from earlier axectl.sh versions or tests).
    if [[ -f "$dir/pid" ]]; then
        local pid now_pid
        pid=$(cat "$dir/pid" 2>/dev/null) || return 1
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            kill -0 "$pid" 2>/dev/null && return 1
        else
            too_old "$dir" || return 1
        fi
        # Re-check pid before unlinking to narrow replacement races with legacy wrappers.
        now_pid=$(cat "$dir/pid" 2>/dev/null) || return 1
        [[ "$now_pid" == "$pid" ]] || return 1
        rm -f "$dir/pid" 2>/dev/null || true
        rmdir "$dir" 2>/dev/null
        return $?
    fi

    # Empty (or legacy unmarked) lock directory: re-check age to narrow the replacement
    # window before rmdir (populated token locks are protected by ENOTEMPTY).
    too_old "$dir" || return 1
    too_old "$dir" || return 1
    rmdir "$dir" 2>/dev/null
}

# Take the update lock without waiting. Always uses one atomic lock directory protocol per
# install directory so processes with different PATHs contend on the same lock.
try_lock() {
    local dir="${LOCK_FILE}.d" entry="$1"
    # Clean up any abandoned legacy .reclaim directory left by an older wrapper.
    ! too_old "${dir}.reclaim" || rmdir "${dir}.reclaim" 2>/dev/null || true

    if acquire_lock_dir "$dir" "$entry"; then
        return 0
    fi
    if reclaim_stale_dir "$dir"; then
        acquire_lock_dir "$dir" "$entry"
        return $?
    fi
    return 1
}

# Install the latest release, unless the installed binary came from the same archive.
# This runs in a subshell: a failure at any step leaves the installed binary as it was.
update_binary() (
    platform="$1"
    ext="tar.gz"
    exe=""
    if [[ "$platform" == windows-* ]]; then
        ext="zip"
        exe=".exe"
    fi
    asset="${BINARY_NAME}-${platform}.${ext}"

    mkdir -p "$RELEASES_DIR" || fail "Cannot create ${RELEASES_DIR}"
    # Record the updater subshell PID (BASHPID on Bash 4+, sh $PPID on Bash 3.2) so live
    # updaters are never reclaimed by age; fall back to 0 (age check) only if unavailable.
    my_pid="${BASHPID:-$(sh -c 'echo $PPID' 2>/dev/null || echo 0)}"
    [[ "$my_pid" =~ ^[1-9][0-9]*$ ]] || my_pid=0
    my_entry="owner.${my_pid}.$$-$(date +%s)-${RANDOM:-0}-${RANDOM:-0}"
    work_dir=""
    trap 'rm -rf ${work_dir:+"$work_dir"}; release_lock_dir "${LOCK_FILE}.d" "$my_entry"' EXIT
    tries=0
    until try_lock "$my_entry"; do
        # Only a first install has to wait for the other process
        if [[ -f "$INSTALLED_BINARY" ]]; then
            exit "$LOCKED"
        fi
        (( ++tries < 120 )) || fail "Another process is still installing ${BINARY_NAME}"
        sleep 1
    done
    # Inside the install directory, so that every mv is an atomic rename
    work_dir=$(mktemp -d "${INSTALL_DIR}/.update.XXXXXX") || fail "Cannot write to ${INSTALL_DIR}"

    version=$(get_latest_version)
    base_url="https://github.com/${REPO}/releases/download/${version}"
    fetch 15 -o "${work_dir}/checksums.txt" "${base_url}/checksums.txt" \
        || fail "Failed to download the checksums of ${BINARY_NAME} ${version}"
    expected=$(published_digest "${work_dir}/checksums.txt" "$asset")
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
        || fail "${BINARY_NAME} ${version} has no SHA-256 checksum for ${asset}"

    release_dir="${RELEASES_DIR}/${expected}"
    release_binary="${release_dir}/${BINARY_NAME}"
    verify_attest="${AXECTL_VERIFY_ATTESTATION:-0}"
    if [[ "$version" == "latest-master" ]]; then
        signer_workflow="${REPO}/.github/workflows/release-binaries.yml"
    else
        signer_workflow="${REPO}/.github/workflows/release.yml"
    fi
    needs_attest=0
    if [[ "$verify_attest" == "1" ]] \
        && ! grep -qxF "$signer_workflow" "${release_dir}/.attested" 2>/dev/null; then
        needs_attest=1
    fi
    # cmp: Git Bash on Windows makes a copy instead of a symlink
    if (( ! needs_attest )) && { [[ "$INSTALLED_BINARY" -ef "$release_binary" ]] \
        || cmp -s "$INSTALLED_BINARY" "$release_binary" 2>/dev/null; }; then
        exit 0
    fi

    if [[ ! -f "$release_binary" ]] || (( needs_attest )); then
        echo "Downloading ${BINARY_NAME} ${version} for ${platform}..." >&2
        fetch 60 -o "${work_dir}/${asset}" "${base_url}/${asset}" || fail "Failed to download ${asset}"
        actual=$(sha256_of "${work_dir}/${asset}") || fail "Cannot compute the SHA-256 checksum of ${asset}"
        [[ "$actual" == "$expected" ]] \
            || fail "Checksum mismatch for ${asset}: expected ${expected}, got ${actual}. It was not installed."
        if [[ "$verify_attest" == "1" ]]; then
            command -v gh >/dev/null 2>&1 \
                || fail "AXECTL_VERIFY_ATTESTATION=1 requires GitHub CLI (gh) on PATH"
            gh attestation verify "${work_dir}/${asset}" \
                --repo "$REPO" \
                --signer-workflow "$signer_workflow" >/dev/null \
                || fail "Build provenance attestation verification failed for ${asset}. It was not installed."
        fi

        if [[ ! -f "$release_binary" ]]; then
            if [[ "$ext" == "zip" ]]; then
                unzip -q "${work_dir}/${asset}" -d "$work_dir" || fail "Cannot extract ${asset}"
            else
                tar -xzf "${work_dir}/${asset}" -C "$work_dir" || fail "Cannot extract ${asset}"
            fi

            # The archive holds one platform directory (e.g. linux-x86_64/)
            new_binary="${work_dir}/${platform}/${BINARY_NAME}${exe}"
            [[ -f "$new_binary" ]] || fail "Binary not found in ${asset}"
            chmod +x "$new_binary" || fail "Cannot make ${BINARY_NAME} executable"
            mkdir "${work_dir}/release" && mv "$new_binary" "${work_dir}/release/${BINARY_NAME}" \
                || fail "Cannot stage ${release_dir}"
            if [[ "$verify_attest" == "1" ]]; then
                printf '%s\n' "$signer_workflow" > "${work_dir}/release/.attested" \
                    || fail "Cannot mark attested release"
            fi
            rm -rf "${release_dir:?}" && mv "${work_dir}/release" "$release_dir" \
                || fail "Cannot install to ${release_dir}"
        elif [[ "$verify_attest" == "1" ]]; then
            # Binary with matching digest is already staged/active; record this signer workflow
            # atomically without deleting $release_dir so an active symlink never dangles.
            { cat "${release_dir}/.attested" 2>/dev/null || true; printf '%s\n' "$signer_workflow"; } \
                > "${work_dir}/.attested" \
                && mv -f "${work_dir}/.attested" "${release_dir}/.attested" \
                || fail "Cannot mark attested release"
        fi
    fi

    # The only step that changes what is installed
    (cd "$INSTALL_DIR" && ln -s "${release_binary#"${INSTALL_DIR}/"}" "${work_dir##*/}.link") \
        && mv -f "${work_dir}.link" "$INSTALLED_BINARY" \
        || { rm -f "${work_dir}.link"; fail "Cannot install to ${INSTALLED_BINARY}"; }

    for old in "$RELEASES_DIR"/*; do
        [[ "$old" == "$release_dir" ]] || rm -rf "${old:?}" || true
    done
    echo "${BINARY_NAME} ${version} installed successfully" >&2
)

update_check_due() {
    [[ -f "$INSTALLED_BINARY" ]] || return 0

    local now next
    now=$(date +%s)
    next=$(cat "$NEXT_CHECK_FILE" 2>/dev/null) || return 0
    [[ "$next" =~ ^[1-9][0-9]*$ ]] || return 0
    # More than a day ahead means that the clock was wrong when it was written
    (( now >= next || next > now + 86400 ))
}

schedule_next_check() {
    { echo "$(( $(date +%s) + $1 ))" > "$NEXT_CHECK_FILE"; } 2>/dev/null || true
}

# Main logic
main() {
    # First, check if we're in the repository and can run locally
    if [[ -n "$SCRIPT_DIR" && -d "${SCRIPT_DIR}/.git" ]]; then
        # Check if we have a local build
        local local_binary="${SCRIPT_DIR}/target/release/${BINARY_NAME}"
        if [[ ! -f "$local_binary" ]]; then
            local_binary="${SCRIPT_DIR}/target/x86_64-unknown-linux-musl/release/${BINARY_NAME}"
        fi
        
        if [[ -f "$local_binary" ]]; then
            # Use local build directly
            exec "$local_binary" "$@"
        fi
    fi
    
    if would_overwrite_wrapper "$INSTALLED_BINARY"; then
        fail "Refusing to install ${BINARY_NAME} over the wrapper script. Set AXECTL_INSTALL_DIR to a different directory."
    fi

    local platform
    platform=$(detect_platform)

    if update_check_due; then
        local update_status=0
        update_binary "$platform" || update_status=$?
        if (( update_status == 0 )); then
            schedule_next_check 86400
        elif (( update_status == LOCKED )); then
            echo "Another process is updating ${BINARY_NAME}. Running the installed version." >&2
        elif [[ -f "$INSTALLED_BINARY" ]]; then
            # Miners must stay controllable without internet access
            schedule_next_check 3600
            echo "Warning: update failed. Running the installed ${BINARY_NAME}; the next try is in an hour." >&2
        fi
    fi

    if [[ -f "$INSTALLED_BINARY" ]]; then
        exec "$INSTALLED_BINARY" "$@"
    fi

    fail "${BINARY_NAME} is not installed. See https://github.com/${REPO}/releases"
}

# Run main function
main "$@"
