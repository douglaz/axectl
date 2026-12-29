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
    curl -fsSL --connect-timeout 10 --max-time "$@"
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

# Whether lock directory $1 was left behind by a dead or timed-out update.
# Never reclaim a lock whose recorded owner PID is still alive on this host, even if older
# than the age threshold.
lock_stale() {
    local dir="$1" pid
    if [[ -f "$dir/pid" ]]; then
        pid=$(cat "$dir/pid" 2>/dev/null) || return 1
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            kill -0 "$pid" 2>/dev/null && return 1
            return 0
        fi
    fi
    too_old "$dir"
}

# Take the update lock without waiting. Always uses one atomic lock directory protocol per
# install directory so processes with different PATHs contend on the same lock. A lock folder
# whose owner died or that is older than the fetch limits (10 minutes) is reclaimed safely one
# process at a time.
try_lock() {
    local dir="${LOCK_FILE}.d" my_pid="$1"
    ! too_old "${dir}.reclaim" || rmdir "${dir}.reclaim" 2>/dev/null || true
    # One process at a time removes a stale lock, and checks again inside the guard:
    # another one may have replaced the old lock with its own since the first look
    if lock_stale "$dir" && mkdir "${dir}.reclaim" 2>/dev/null; then
        ! lock_stale "$dir" || { mv "$dir" "${dir}.old.${my_pid}" && rm -rf "${dir}.old.${my_pid}"; } 2>/dev/null || true
        rmdir "${dir}.reclaim" 2>/dev/null || true
    fi
    if mkdir "$dir" 2>/dev/null; then
        printf '%s
' "$my_pid" > "${dir}/pid" 2>/dev/null || true
        return 0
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
    my_pid=$(sh -c 'echo $PPID')
    have_lock=0
    work_dir=""
    trap 'rm -rf ${work_dir:+"$work_dir"}; if (( have_lock )) && [[ "$(cat "${LOCK_FILE}.d/pid" 2>/dev/null)" == "$my_pid" ]]; then rm -rf "${LOCK_FILE}.d" 2>/dev/null || true; fi' EXIT
    tries=0
    until try_lock "$my_pid"; do
        # Only a first install has to wait for the other process
        if [[ -f "$INSTALLED_BINARY" ]]; then
            exit "$LOCKED"
        fi
        (( ++tries < 120 )) || fail "Another process is still installing ${BINARY_NAME}"
        sleep 1
    done
    have_lock=1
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
    # cmp: Git Bash on Windows makes a copy instead of a symlink
    if [[ "$INSTALLED_BINARY" -ef "$release_binary" ]] \
        || cmp -s "$INSTALLED_BINARY" "$release_binary" 2>/dev/null; then
        exit 0
    fi

    if [[ ! -f "$release_binary" ]]; then
        echo "Downloading ${BINARY_NAME} ${version} for ${platform}..." >&2
        fetch 60 -o "${work_dir}/${asset}" "${base_url}/${asset}" || fail "Failed to download ${asset}"
        actual=$(sha256_of "${work_dir}/${asset}") || fail "Cannot compute the SHA-256 checksum of ${asset}"
        [[ "$actual" == "$expected" ]] \
            || fail "Checksum mismatch for ${asset}: expected ${expected}, got ${actual}. It was not installed."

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
            && rm -rf "${release_dir:?}" && mv "${work_dir}/release" "$release_dir" \
            || fail "Cannot install to ${release_dir}"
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
