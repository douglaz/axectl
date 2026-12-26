#!/usr/bin/env bash
set -euo pipefail

# Configuration
REPO="douglaz/axectl"
BINARY_NAME="axectl"
DEFAULT_INSTALL_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/${BINARY_NAME}/bin"
INSTALL_DIR="${AXECTL_INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}"
INSTALLED_BINARY="${INSTALL_DIR}/${BINARY_NAME}"
# SHA-256 of the release archive the installed binary came from. The release tag
# cannot tell builds apart: latest-master keeps its name when it is rebuilt.
DIGEST_FILE="${INSTALL_DIR}/.${BINARY_NAME}.sha256"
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

# -f: the body of an HTTP error page must never pass for a download
fetch() {
    curl -fsSL --connect-timeout 10 "$@"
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

# Get latest release version from GitHub
get_latest_version() {
    # Get the latest release (including pre-releases since they pass CI)
    local releases=$(fetch "https://api.github.com/repos/$REPO/releases" 2>/dev/null)
    
    # Check if jq is available for proper JSON parsing
    if command -v jq >/dev/null 2>&1; then
        # Check if the response is an array (successful) or an object (error/rate limit)
        local is_array=$(echo "$releases" | jq -r 'if type == "array" then "yes" else "no" end' 2>/dev/null)
        if [[ "$is_array" == "yes" ]]; then
            local latest_version=$(echo "$releases" | jq -r '.[0].tag_name // empty' 2>/dev/null)
            if [[ -n "$latest_version" ]]; then
                echo "$latest_version"
                return
            fi
        fi
    else
        # Fallback to grep-based parsing (less reliable but works without jq)
        # Get the first tag_name from the JSON response
        local tag_name=$(echo "$releases" | grep -m1 '"tag_name":' | sed 's/.*"tag_name": *"\([^"]*\)".*/\1/')
        if [[ -n "$tag_name" ]]; then
            echo "$tag_name"
            return
        fi
    fi
    
    # Fall back to latest-master if API call fails or no releases found
    echo "latest-master"
}

would_overwrite_wrapper() {
    local target_path="$1"

    if [[ -z "$SCRIPT_PATH" || ! -e "$SCRIPT_PATH" || ! -e "$target_path" ]]; then
        return 1
    fi

    [[ "$target_path" -ef "$SCRIPT_PATH" ]]
}

# Print the digest that checksums file $1 gives for release file $2
published_digest() {
    local digest name
    while read -r digest name; do
        if [[ "${name#\*}" == "$2" ]]; then
            echo "$digest"
            return
        fi
    done < "$1"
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
    version=$(get_latest_version)
    base_url="https://github.com/${REPO}/releases/download/${version}"

    mkdir -p "$INSTALL_DIR" || fail "Cannot create ${INSTALL_DIR}"
    # Inside the install directory, so that the final mv is atomic
    work_dir=$(mktemp -d "${INSTALL_DIR}/.update.XXXXXX") || fail "Cannot write to ${INSTALL_DIR}"
    trap 'rm -rf "${work_dir:?}"' EXIT

    fetch -o "${work_dir}/checksums.txt" "${base_url}/checksums.txt" \
        || fail "Failed to download the checksums of ${BINARY_NAME} ${version}"
    expected=$(published_digest "${work_dir}/checksums.txt" "$asset")
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
        || fail "${BINARY_NAME} ${version} has no SHA-256 checksum for ${asset}"

    if [[ -f "$INSTALLED_BINARY" && "$(cat "$DIGEST_FILE" 2>/dev/null)" == "$expected" ]]; then
        exit 0
    fi

    echo "Downloading ${BINARY_NAME} ${version} for ${platform}..." >&2
    fetch -o "${work_dir}/${asset}" "${base_url}/${asset}" || fail "Failed to download ${asset}"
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
    mv -f "$new_binary" "$INSTALLED_BINARY" || fail "Cannot install to ${INSTALLED_BINARY}"
    # Written last: if this is interrupted, the next check installs again
    echo "$expected" > "$DIGEST_FILE" || fail "Cannot write ${DIGEST_FILE}"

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
        if update_binary "$platform"; then
            schedule_next_check 86400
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
