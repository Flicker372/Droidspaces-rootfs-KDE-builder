#!/usr/bin/env bash
# 安装原生 ARM64 Steam 客户端本体（Public Beta），并创建开始菜单入口与图标。
set -euo pipefail

readonly DEFAULT_STEAM_MANIFEST_URL="https://client-update.fastly.steamstatic.com/steam_client_publicbeta_linuxarm64"
readonly DEFAULT_STEAM_CDN="https://client-update.steamstatic.com"

STEAM_MANIFEST_URL="${STEAM_MANIFEST_URL:-$DEFAULT_STEAM_MANIFEST_URL}"
STEAM_CDN="${STEAM_CDN:-$DEFAULT_STEAM_CDN}"
TARGET_USER="${USERNAME:-}"
WORK_DIR=""

log() {
    printf '[install-steam] %s\n' "$*"
}

die() {
    printf '[install-steam] error: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR" || true
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: install-steam --user USERNAME

Install the native ARM64 Steam client (client binary only, Public Beta) and
create a start menu launcher with icon.
EOF
}

parse_arguments() {
    while (($#)); do
        case "$1" in
            --user)
                (($# >= 2)) || die "--user requires a value"
                TARGET_USER="$2"
                shift 2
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

    [[ -n "$TARGET_USER" ]] || die "--user USERNAME is required"
    [[ "$TARGET_USER" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,31}$ ]] || \
        die "invalid username: $TARGET_USER"
}

check_architecture() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        aarch64|arm64) ;;
        *) die "unsupported architecture: $arch (ARM64 required)" ;;
    esac
}

install_runtime_dependencies() {
    local ID='' libvpx_pkg=''
    [[ -r /etc/os-release ]] || die "missing /etc/os-release"
    # shellcheck disable=SC1091
    source /etc/os-release

    case "${ID:-}" in
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            libvpx_pkg="$(apt-cache search --names-only '^libvpx[0-9]+$' 2>/dev/null | \
                awk '{print $1}' | sort -V | tail -n 1 || true)"
            local -a pkgs=(
                ca-certificates curl python3 xdg-utils
                libsdl2-2.0-0 libsdl2-mixer-2.0-0
            )
            [[ -z "$libvpx_pkg" ]] || pkgs+=("$libvpx_pkg")
            if ! apt-get install -y --no-install-recommends "${pkgs[@]}"; then
                # 兜底适配仅提供 sdl2-compat-shim 的发行版
                local -a fallback_pkgs=(ca-certificates curl python3 xdg-utils libsdl2-mixer-2.0-0)
                [[ -z "$libvpx_pkg" ]] || fallback_pkgs+=("$libvpx_pkg")
                apt-get install -y --no-install-recommends "${fallback_pkgs[@]}" libsdl2-compat-shim
            fi
            ;;
        fedora)
            local -a pkgs=(ca-certificates curl python3 xdg-utils libvpx SDL2_mixer)
            if ! dnf install -y --setopt=install_weak_deps=False "${pkgs[@]}" SDL2; then
                dnf install -y --setopt=install_weak_deps=False "${pkgs[@]}" sdl2-compat
            fi
            ;;
        arch|archarm|archlinux)
            local -a pkgs=(ca-certificates curl python xdg-utils libvpx sdl2_mixer)
            if ! pacman -S --noconfirm --needed "${pkgs[@]}" sdl2; then
                pacman -S --noconfirm --needed "${pkgs[@]}" sdl2-compat
            fi
            ;;
        *)
            die "unsupported distribution: ${ID:-unknown}"
            ;;
    esac
}

ensure_libvpx_symlink() {
    local dir candidate target
    for dir in /usr/lib/aarch64-linux-gnu /usr/lib64 /usr/lib; do
        [[ -d "$dir" ]] || continue
        [[ ! -e "$dir/libvpx.so.6" ]] || return 0
        candidate="$(find "$dir" -maxdepth 1 \( -type f -o -type l \) -name 'libvpx.so.[0-9]*' ! -name 'libvpx.so.6' | sort -V | tail -n 1 || true)"
        if [[ -n "$candidate" ]]; then
            target="$(basename "$candidate")"
            ln -sfn "$target" "$dir/libvpx.so.6"
            log "已创建兼容软链接: $dir/libvpx.so.6 -> $target"
            return 0
        fi
    done
    log "warning: 未找到 libvpx.so.*，跳过 libvpx.so.6 软链接创建"
}

download_and_extract_steam() {
    local user_home="$1" user_uid="$2" user_gid="$3"
    local manifest_file archive_file steam_root
    local target_file target_size target_sha2 actual_size actual_sha2

    WORK_DIR="$(mktemp -d -t install-steam.XXXXXXXX)"
    chmod 0700 "$WORK_DIR"
    manifest_file="$WORK_DIR/manifest.vdf"
    archive_file="$WORK_DIR/bins_linuxarm64_linuxarm64.zip"

    log "正在拉取 Steam ARM64 Public Beta 清单..."
    curl -fsSL --retry 3 --connect-timeout 20 --max-time 60 \
        "$STEAM_MANIFEST_URL" -o "$manifest_file" || \
        die "failed to fetch Steam manifest: $STEAM_MANIFEST_URL"

    read -r target_file target_size target_sha2 < <(
        awk '
            /"bins_linuxarm64_linuxarm64"/ { in_block=1; next }
            in_block && /\}/ { exit }
            in_block && /"file"/ { gsub(/"/, "", $2); f=$2 }
            in_block && /"size"/ { gsub(/"/, "", $2); s=$2 }
            in_block && /"sha2"/ { gsub(/"/, "", $2); h=$2 }
            END { print f, s, h }
        ' "$manifest_file"
    )

    [[ "$target_file" =~ ^bins_linuxarm64_linuxarm64\.zip\.[0-9A-Fa-f]+$ ]] || \
        die "unexpected client archive in manifest: ${target_file:-empty}"
    [[ "$target_size" =~ ^[0-9]+$ ]] || die "invalid archive size in manifest: ${target_size:-empty}"
    [[ "$target_sha2" =~ ^[0-9A-Fa-f]{64}$ ]] || die "invalid sha2 in manifest: ${target_sha2:-empty}"

    log "正在下载 Steam ARM64 客户端本体: $target_file ($target_size 字节)..."
    curl -fSL --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 900 -C - \
        "$STEAM_CDN/$target_file" -o "$archive_file" || \
        die "failed to download Steam client archive: $STEAM_CDN/$target_file"

    actual_size="$(stat -c '%s' "$archive_file")"
    [[ "$actual_size" -eq "$target_size" ]] || \
        die "downloaded archive size mismatch: got $actual_size expected $target_size"
    actual_sha2="$(sha256sum "$archive_file" | awk '{print tolower($1)}')"
    [[ "$actual_sha2" == "${target_sha2,,}" ]] || \
        die "downloaded archive SHA-256 mismatch: got $actual_sha2 expected ${target_sha2,,}"

    steam_root="$user_home/.local/share/Steam"
    install -d -m 0755 "$user_home/.local" "$user_home/.local/share" "$steam_root" "$steam_root/package"
    rm -rf -- "$steam_root/steamrtarm64"

    # 规范化 zip 内的 Windows 反斜杠并保留符号链接与可执行权限。
    python3 - "$archive_file" "$steam_root" <<'PY'
import os
import posixpath
import shutil
import stat
import sys
import zipfile

archive_path, dest_root = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(archive_path, "r") as zf:
    for info in zf.infolist():
        rel = info.filename.replace("\\", "/").lstrip("/")
        rel = posixpath.normpath(rel)
        if not rel or rel == "." or rel.startswith("../") or rel == "..":
            raise ValueError(f"unsafe zip path: {info.filename!r}")
        out_path = os.path.join(dest_root, rel)
        mode = (info.external_attr >> 16) & 0o177777
        if info.is_dir() or stat.S_ISDIR(mode):
            os.makedirs(out_path, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        if stat.S_ISLNK(mode):
            target = zf.read(info).decode("utf-8")
            if os.path.lexists(out_path):
                os.unlink(out_path)
            os.symlink(target, out_path)
        else:
            with zf.open(info, "r") as src, open(out_path, "wb") as dst:
                shutil.copyfileobj(src, dst)
            perm = mode & 0o777
            os.chmod(out_path, perm if perm else 0o644)
PY

    [[ -f "$steam_root/steamrtarm64/steam" ]] || \
        die "extracted Steam client binary is missing at $steam_root/steamrtarm64/steam"
    chmod -R u+rwx "$steam_root/steamrtarm64"
    [[ -x "$steam_root/steamrtarm64/steam" ]] || \
        die "extracted Steam client binary is not executable at $steam_root/steamrtarm64/steam"
    printf 'publicbeta\n' > "$steam_root/package/beta"
    chmod 0644 "$steam_root/package/beta"

    chown "$user_uid:$user_gid" "$user_home/.local" "$user_home/.local/share"
    chown -R "$user_uid:$user_gid" "$steam_root"

    install -d -m 0755 -o "$user_uid" -g "$user_gid" "$user_home/.steam"
    ln -sfn "$steam_root" "$user_home/.steam/steam"
    ln -sfn "$steam_root" "$user_home/.steam/root"
    chown -h "$user_uid:$user_gid" "$user_home/.steam/steam" "$user_home/.steam/root"
    if [[ -d "$steam_root/linuxarm64" ]]; then
        ln -sfn "$steam_root/linuxarm64" "$user_home/.steam/sdkarm64"
        chown -h "$user_uid:$user_gid" "$user_home/.steam/sdkarm64"
    fi
}

install_launcher_and_menu_entry() {
    local icon_dir="/usr/share/icons/hicolor/scalable/apps"
    local pixmaps_dir="/usr/share/pixmaps"

    install -d -m 0755 "$icon_dir" "$pixmaps_dir" /usr/share/applications /usr/local/bin

    cat > "$icon_dir/steam.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256">
  <defs>
    <linearGradient id="steamBg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#111d2e"/>
      <stop offset="55%" stop-color="#0b2447"/>
      <stop offset="100%" stop-color="#1387b8"/>
    </linearGradient>
  </defs>
  <circle cx="128" cy="128" r="120" fill="url(#steamBg)"/>
  <path fill="#ffffff" d="M167.5 64a41.5 41.5 0 1 0 38.4 57.1l-33 24.4a30 30 0 0 1-56.8-8.2L51.5 110.2a120.5 120.5 0 0 0-8.9 35.6l50.6 20.9a31.5 31.5 0 1 0 61.1 10.7l37.9-27.1A41.5 41.5 0 0 0 167.5 64zm0 17.5a24 24 0 1 1 0 48 24 24 0 0 1 0-48zm0 9a15 15 0 1 0 0 30 15 15 0 0 0 0-30zm-62.5 55a21.5 21.5 0 1 1 0 43 21.5 21.5 0 0 1 0-43zm0 8.5a13 13 0 1 0 0 26 13 13 0 0 0 0-26z"/>
</svg>
EOF
    chmod 0644 "$icon_dir/steam.svg"
    cp -f "$icon_dir/steam.svg" "$pixmaps_dir/steam.svg"
    chmod 0644 "$pixmaps_dir/steam.svg"

    cat > /usr/local/bin/steam <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

steam_root="${HOME}/.local/share/Steam"
steam_dir="${steam_root}/steamrtarm64"

if [[ ! -x "${steam_dir}/steam" ]]; then
    printf 'steam: client binary not found at %s/steam\n' "$steam_dir" >&2
    exit 1
fi

mkdir -p "${steam_root}/package" "${HOME}/.steam"
if [[ ! -f "${steam_root}/package/beta" ]]; then
    printf 'publicbeta\n' > "${steam_root}/package/beta"
fi
if [[ ! -e "${HOME}/.steam/steam" ]]; then
    ln -sfn "$steam_root" "${HOME}/.steam/steam"
fi
if [[ ! -e "${HOME}/.steam/root" ]]; then
    ln -sfn "$steam_root" "${HOME}/.steam/root"
fi
if [[ -d "${steam_root}/linuxarm64" && ! -e "${HOME}/.steam/sdkarm64" ]]; then
    ln -sfn "${steam_root}/linuxarm64" "${HOME}/.steam/sdkarm64"
fi

xwayland_pid=""
cleanup_xwayland() {
    if [[ -n "$xwayland_pid" ]]; then
        kill "$xwayland_pid" 2>/dev/null || true
    fi
}
trap cleanup_xwayland EXIT

if [[ -z "${DISPLAY:-}" ]]; then
    for sock in /tmp/.X11-unix/X*; do
        if [[ -S "$sock" ]]; then
            export DISPLAY=":${sock##*/X}"
            break
        fi
    done
fi

if [[ -z "${DISPLAY:-}" && -n "${WAYLAND_DISPLAY:-}" ]] && command -v Xwayland >/dev/null 2>&1; then
    disp_num=0
    while [[ -e "/tmp/.X${disp_num}-lock" || -S "/tmp/.X11-unix/X${disp_num}" ]]; do
        disp_num=$((disp_num + 1))
    done
    Xwayland ":${disp_num}" -nolisten tcp >"${XDG_RUNTIME_DIR:-/tmp}/steam-xwayland.log" 2>&1 &
    xwayland_pid=$!
    for _ in $(seq 1 30); do
        if [[ -S "/tmp/.X11-unix/X${disp_num}" ]]; then
            export DISPLAY=":${disp_num}"
            break
        fi
        sleep 0.1
    done
fi

cd "$steam_dir"
if [[ -n "$xwayland_pid" ]]; then
    ./steam "$@"
else
    exec ./steam "$@"
fi
EOF
    chmod 0755 /usr/local/bin/steam

    cat > /usr/share/applications/steam.desktop <<'EOF'
[Desktop Entry]
Name=Steam
Comment=Application for managing and playing games on Steam (ARM64 Beta)
Comment[zh_CN]=Steam ARM64 客户端（测试版）
Exec=/usr/local/bin/steam %U
Icon=steam
Terminal=false
Type=Application
Categories=Network;FileTransfer;Game;
MimeType=x-scheme-handler/steam;x-scheme-handler/steamlink;
StartupNotify=true
StartupWMClass=steam
EOF
    chmod 0644 /usr/share/applications/steam.desktop

    if command -v desktop-file-validate >/dev/null 2>&1; then
        desktop-file-validate /usr/share/applications/steam.desktop
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
    fi
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
    fi
}

main() {
    local passwd_entry='' user_uid='' user_gid='' user_home=''

    parse_arguments "$@"
    (( EUID == 0 )) || die "must run as root"
    check_architecture

    passwd_entry="$(awk -F: -v user="$TARGET_USER" '$1 == user { print; exit }' /etc/passwd)"
    [[ -n "$passwd_entry" ]] || die "target user does not exist: $TARGET_USER"
    IFS=: read -r _ _ user_uid user_gid _ user_home _ <<< "$passwd_entry"
    [[ "$user_home" == /* && "$user_uid" =~ ^[0-9]+$ && "$user_gid" =~ ^[0-9]+$ ]] || \
        die "invalid passwd entry for $TARGET_USER"

    install_runtime_dependencies
    ensure_libvpx_symlink
    download_and_extract_steam "$user_home" "$user_uid" "$user_gid"
    install_launcher_and_menu_entry
    log "Steam ARM64 本体及开始菜单入口安装完成 (user=$TARGET_USER)"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
