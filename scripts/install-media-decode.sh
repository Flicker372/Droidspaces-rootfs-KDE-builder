#!/usr/bin/env bash
# 从 Flicker372/droidspaces-media-decode Release 安装或更新 msm_drm_drv_video.so。
set -euo pipefail

readonly DEFAULT_MEDIA_DECODE_REPOSITORY="Flicker372/droidspaces-media-decode"
readonly DEFAULT_MEDIA_DECODE_TAG="latest"
readonly MEDIA_DRIVER_NAME="msm_drm_drv_video.so"
readonly MEDIA_CHECKSUMS_NAME="SHA256SUMS"
readonly COMPONENT_STATE_DIR="/var/lib/droidspaces-tui/components"
readonly GITHUB_API_URL="https://api.github.com"
readonly GH_PROXY_PREFIX="https://gh-proxy.com/"
readonly MAX_MEDIA_DRIVER_BYTES=$((16 * 1024 * 1024))
readonly MAX_CHECKSUMS_BYTES=$((1024 * 1024))

MEDIA_REPO="${MEDIA_DECODE_REPOSITORY:-$DEFAULT_MEDIA_DECODE_REPOSITORY}"
MEDIA_TAG="${MEDIA_DECODE_TAG:-$DEFAULT_MEDIA_DECODE_TAG}"
DOWNLOAD_MODE="github"
WORK_DIR=""
DRIVER_TEMP_FILE=""

log() {
    printf '[install-media-decode] %s\n' "$*"
}

die() {
    printf '[install-media-decode] error: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$DRIVER_TEMP_FILE" && -e "$DRIVER_TEMP_FILE" ]]; then
        rm -f -- "$DRIVER_TEMP_FILE" || true
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR" || true
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: install-media-decode [OPTIONS]

Install msm_drm_drv_video.so from Flicker372/droidspaces-media-decode Releases.

Options:
  --repo OWNER/REPO   Override GitHub repository (default: Flicker372/droidspaces-media-decode)
  --tag TAG           Install a specific release tag (default: latest)
  -1, --1             Download directly from GitHub (default)
  -2, --2             Download release assets via gh-proxy.com
  -h, --help          Show this help message
EOF
}

parse_arguments() {
    while (($#)); do
        case "$1" in
            --repo)
                (($# >= 2)) || die "--repo requires a value"
                MEDIA_REPO="$2"
                shift 2
                ;;
            --tag)
                (($# >= 2)) || die "--tag requires a value"
                MEDIA_TAG="$2"
                shift 2
                ;;
            -1|--1)
                DOWNLOAD_MODE="github"
                shift
                ;;
            -2|--2)
                DOWNLOAD_MODE="gh-proxy"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "unsupported argument: $1"
                ;;
        esac
    done

    [[ "$MEDIA_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || \
        die "invalid repository slug: $MEDIA_REPO"
    [[ "$MEDIA_TAG" == "latest" || "$MEDIA_TAG" =~ ^[A-Za-z0-9._+-]+$ ]] || \
        die "invalid release tag: $MEDIA_TAG"
}

check_requirements() {
    local arch cmd
    arch="$(uname -m)"
    case "$arch" in
        aarch64|arm64) ;;
        *) die "unsupported architecture: $arch (ARM64 required)" ;;
    esac

    for cmd in awk chmod curl install jq mktemp mv od rm sha256sum stat tr; do
        command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
    done
}

detect_driver_dir() {
    local ID=''
    [[ -r /etc/os-release ]] || die "missing /etc/os-release"
    # shellcheck disable=SC1091
    source /etc/os-release
    case "${ID:-}" in
        debian|ubuntu)
            printf '%s\n' "/usr/lib/aarch64-linux-gnu/dri"
            ;;
        fedora)
            printf '%s\n' "/usr/lib64/dri"
            ;;
        arch|archarm|archlinux)
            printf '%s\n' "/usr/lib/dri"
            ;;
        *)
            die "unsupported distribution: ${ID:-unknown}"
            ;;
    esac
}

rewrite_download_url() {
    local url="$1"
    if [[ "$DOWNLOAD_MODE" == "gh-proxy" && "$url" == https://github.com/* ]]; then
        printf '%s%s\n' "$GH_PROXY_PREFIX" "$url"
    else
        printf '%s\n' "$url"
    fi
}

download_file() {
    local url="$1" output="$2"
    curl -fsSL --retry 3 --connect-timeout 20 --max-time 180 "$url" -o "$output"
}

validate_aarch64_shared_object() {
    local file="$1" elf_identity elf_type_and_machine
    elf_identity="$(od -An -tx1 -N6 "$file" | tr -d '[:space:]')" || return 1
    elf_type_and_machine="$(od -An -tx1 -j16 -N4 "$file" | tr -d '[:space:]')" || return 1
    [[ "$elf_identity" == "7f454c460201" && "$elf_type_and_machine" == "0300b700" ]]
}

record_video_version() {
    local version="$1" digest="$2" state_file="$COMPONENT_STATE_DIR/video.version" tmp
    if ! mkdir -p -- "$COMPONENT_STATE_DIR"; then
        log "warning: unable to create $COMPONENT_STATE_DIR"
        return 0
    fi
    tmp="$(mktemp "$state_file.tmp.XXXXXXXX")" || return 0
    if printf '%s\nsha256=%s\n' "$version" "$digest" > "$tmp" && \
       chmod 0644 "$tmp" && mv -f -- "$tmp" "$state_file"; then
        return 0
    fi
    rm -f -- "$tmp" || true
}

main() {
    local driver_dir install_path api_url metadata_file checksums_file driver_file
    local release_tag driver_url driver_size driver_api_digest
    local checksums_url checksums_size checksums_api_digest
    local actual_checksum manifest_digest manifest_count

    parse_arguments "$@"
    (( EUID == 0 )) || die "must run as root"
    check_requirements

    driver_dir="$(detect_driver_dir)"
    install_path="$driver_dir/$MEDIA_DRIVER_NAME"

    WORK_DIR="$(mktemp -d -t install-media-decode.XXXXXXXX)"
    chmod 0700 "$WORK_DIR"
    metadata_file="$WORK_DIR/release.json"
    checksums_file="$WORK_DIR/$MEDIA_CHECKSUMS_NAME"
    driver_file="$WORK_DIR/$MEDIA_DRIVER_NAME"

    if [[ "$MEDIA_TAG" == "latest" ]]; then
        api_url="$GITHUB_API_URL/repos/$MEDIA_REPO/releases/latest"
    else
        api_url="$GITHUB_API_URL/repos/$MEDIA_REPO/releases/tags/$MEDIA_TAG"
    fi

    log "正在获取 $MEDIA_REPO ($MEDIA_TAG) 发布元数据..."
    download_file "$api_url" "$metadata_file" || \
        die "failed to query GitHub release metadata: $api_url"

    release_tag="$(jq -r '.tag_name // empty' "$metadata_file")"
    [[ -n "$release_tag" ]] || die "release metadata missing tag_name"

    driver_url="$(jq -r --arg name "$MEDIA_DRIVER_NAME" '.assets[] | select(.name == $name) | .browser_download_url' "$metadata_file" | head -n 1)"
    driver_size="$(jq -r --arg name "$MEDIA_DRIVER_NAME" '.assets[] | select(.name == $name) | .size' "$metadata_file" | head -n 1)"
    driver_api_digest="$(jq -r --arg name "$MEDIA_DRIVER_NAME" '.assets[] | select(.name == $name) | (.digest // "")' "$metadata_file" | head -n 1)"
    checksums_url="$(jq -r --arg name "$MEDIA_CHECKSUMS_NAME" '.assets[] | select(.name == $name) | .browser_download_url' "$metadata_file" | head -n 1)"
    checksums_size="$(jq -r --arg name "$MEDIA_CHECKSUMS_NAME" '.assets[] | select(.name == $name) | .size' "$metadata_file" | head -n 1)"
    checksums_api_digest="$(jq -r --arg name "$MEDIA_CHECKSUMS_NAME" '.assets[] | select(.name == $name) | (.digest // "")' "$metadata_file" | head -n 1)"

    [[ -n "$driver_url" && -n "$checksums_url" ]] || \
        die "release $release_tag does not contain both $MEDIA_DRIVER_NAME and $MEDIA_CHECKSUMS_NAME"
    [[ "$driver_size" =~ ^[0-9]+$ && "$driver_size" -le "$MAX_MEDIA_DRIVER_BYTES" ]] || \
        die "unexpected $MEDIA_DRIVER_NAME asset size: $driver_size"
    [[ "$checksums_size" =~ ^[0-9]+$ && "$checksums_size" -le "$MAX_CHECKSUMS_BYTES" ]] || \
        die "unexpected $MEDIA_CHECKSUMS_NAME asset size: $checksums_size"

    log "正在下载 $MEDIA_DRIVER_NAME ($release_tag)..."
    download_file "$(rewrite_download_url "$checksums_url")" "$checksums_file" || \
        die "failed to download $MEDIA_CHECKSUMS_NAME"
    [[ "$(stat -c '%s' "$checksums_file")" -eq "$checksums_size" ]] || \
        die "downloaded $MEDIA_CHECKSUMS_NAME size mismatch"
    if [[ "$checksums_api_digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
        actual_checksum="$(sha256sum "$checksums_file" | awk '{print tolower($1)}')"
        [[ "$actual_checksum" == "${BASH_REMATCH[1],,}" ]] || \
            die "$MEDIA_CHECKSUMS_NAME failed GitHub API SHA-256 verification"
    fi

    manifest_count="$(awk -v name="$MEDIA_DRIVER_NAME" '$2 == name { count++ } END { print count + 0 }' "$checksums_file")"
    [[ "$manifest_count" == "1" ]] || \
        die "$MEDIA_CHECKSUMS_NAME must contain exactly one entry for $MEDIA_DRIVER_NAME"
    manifest_digest="$(awk -v name="$MEDIA_DRIVER_NAME" 'length($1) == 64 && $1 ~ /^[0-9A-Fa-f]+$/ && $2 == name { print tolower($1) }' "$checksums_file")"
    [[ "$manifest_digest" =~ ^[0-9a-f]{64}$ ]] || \
        die "invalid SHA-256 digest for $MEDIA_DRIVER_NAME in $MEDIA_CHECKSUMS_NAME"

    download_file "$(rewrite_download_url "$driver_url")" "$driver_file" || \
        die "failed to download $MEDIA_DRIVER_NAME"
    [[ "$(stat -c '%s' "$driver_file")" -eq "$driver_size" ]] || \
        die "downloaded $MEDIA_DRIVER_NAME size mismatch"

    actual_checksum="$(sha256sum "$driver_file" | awk '{print tolower($1)}')"
    [[ "$actual_checksum" == "$manifest_digest" ]] || \
        die "$MEDIA_DRIVER_NAME failed SHA256SUMS verification"
    if [[ "$driver_api_digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
        [[ "$actual_checksum" == "${BASH_REMATCH[1],,}" ]] || \
            die "$MEDIA_DRIVER_NAME failed GitHub API SHA-256 verification"
    fi

    validate_aarch64_shared_object "$driver_file" || \
        die "$MEDIA_DRIVER_NAME is not a valid ARM64 ELF shared object"

    install -d -m 0755 "$driver_dir"
    DRIVER_TEMP_FILE="$(mktemp "$install_path.tmp.XXXXXXXX")"
    install -m 0644 "$driver_file" "$DRIVER_TEMP_FILE"
    mv -f -- "$DRIVER_TEMP_FILE" "$install_path"
    DRIVER_TEMP_FILE=""

    if command -v ldconfig >/dev/null 2>&1; then
        ldconfig || true
    fi

    record_video_version "$release_tag" "$actual_checksum"
    log "已安装媒体解码驱动: $install_path ($release_tag, sha256=${actual_checksum:0:12})"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
