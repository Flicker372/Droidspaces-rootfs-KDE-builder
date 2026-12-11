#!/usr/bin/env bash
set -euo pipefail

# 将发行版默认官方软件源替换为中国大陆镜像源（中科大 USTC），
# 保留 PPA、Google Chrome、Dart 等第三方外部源不变。

rootfs="${ROOTFS_DIR:-}"
os_release="$rootfs/etc/os-release"

[[ -r "$os_release" ]] || {
    echo "缺少 os-release 文件：$os_release" >&2
    exit 1
}

# shellcheck disable=SC1090
source "$os_release"

configure_ubuntu_mirror() {
    local file
    local -a targets=()

    for file in \
        "$rootfs/etc/apt/sources.list" \
        "$rootfs"/etc/apt/sources.list.d/ubuntu*.sources \
        "$rootfs"/etc/apt/sources.list.d/ubuntu*.list; do
        [[ -f "$file" ]] && targets+=("$file")
    done

    (( ${#targets[@]} > 0 )) || return 0

    for file in "${targets[@]}"; do
        sed -i -E \
            -e 's#https?://ports\.ubuntu\.com/ubuntu-ports/?#https://mirrors.ustc.edu.cn/ubuntu-ports/#g' \
            -e 's#https?://(archive|security)\.ubuntu\.com/ubuntu/?#https://mirrors.ustc.edu.cn/ubuntu/#g' \
            "$file"
    done
}

configure_debian_mirror() {
    local file
    local -a targets=()

    for file in \
        "$rootfs/etc/apt/sources.list" \
        "$rootfs"/etc/apt/sources.list.d/debian*.sources \
        "$rootfs"/etc/apt/sources.list.d/debian*.list; do
        [[ -f "$file" ]] && targets+=("$file")
    done

    (( ${#targets[@]} > 0 )) || return 0

    for file in "${targets[@]}"; do
        sed -i -E \
            -e 's#https?://(deb\.debian\.org|security\.debian\.org)/debian-security/?#https://mirrors.ustc.edu.cn/debian-security/#g' \
            -e 's#https?://deb\.debian\.org/debian/?#https://mirrors.ustc.edu.cn/debian/#g' \
            "$file"
    done
}

configure_fedora_mirror() {
    local file
    local -a targets=(
        "$rootfs/etc/yum.repos.d/fedora.repo"
        "$rootfs/etc/yum.repos.d/fedora-updates.repo"
        "$rootfs/etc/yum.repos.d/fedora-updates-testing.repo"
    )

    for file in "${targets[@]}"; do
        [[ -f "$file" ]] || continue
        sed -i -E \
            -e 's@^metalink=@#metalink=@' \
            -e 's@^#?[[:space:]]*baseurl=https?://[^/]+/pub/fedora/linux/@baseurl=https://mirrors.ustc.edu.cn/fedora/@' \
            "$file"
    done
}

configure_arch_mirror() {
    local mirrorlist="$rootfs/etc/pacman.d/mirrorlist"
    local ustc_line='Server = https://mirrors.ustc.edu.cn/archlinuxarm/$arch/$repo'
    local tmp

    [[ -f "$mirrorlist" ]] || return 0

    tmp="$(mktemp "${mirrorlist}.XXXXXX")"
    {
        printf '%s\n' "$ustc_line"
        sed -E \
            -e '\|mirrors\.ustc\.edu\.cn/archlinuxarm|d' \
            -e 's|^[[:space:]]*Server[[:space:]]*=|# &|' \
            "$mirrorlist"
    } > "$tmp"
    chmod 0644 "$tmp"
    mv -fT "$tmp" "$mirrorlist"
}

case "${ID:-}" in
    ubuntu)
        configure_ubuntu_mirror
        ;;
    debian)
        configure_debian_mirror
        ;;
    fedora)
        configure_fedora_mirror
        ;;
    arch|archarm|archlinux)
        configure_arch_mirror
        ;;
    *)
        echo "configure-cn-mirror 不支持当前发行版：${ID:-unknown}" >&2
        exit 1
        ;;
esac

echo "--> [开启] 已将 ${ID} 默认软件源切换为中科大镜像源 (mirrors.ustc.edu.cn)"
