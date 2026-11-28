#!/usr/bin/env bash
# ==============================================================================
# remove_old_kernels.sh
# 兼容 Debian / Ubuntu / Proxmox VE 的旧内核、旧 Headers 及 DKMS 模块清理脚本
#
# 用法:
#   bash remove_old_kernels.sh             # 交互式清理（默认）
#   bash remove_old_kernels.sh -y          # 自动确认清理旧内核/Headers/DKMS（不删除 iwlwifi）
#   bash remove_old_kernels.sh --dry-run   # 仅预览将要清理的项目，不执行实际删除
# ==============================================================================

set -uo pipefail

AUTO_YES=0
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    -y|--yes)
      AUTO_YES=1
      ;;
    -n|--dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      cat <<'EOF'
用法: remove_old_kernels.sh [选项]
  -y, --yes       自动确认清理旧内核、旧 Headers、旧 DKMS 模块（不会自动删除 iwlwifi 固件）
  -n, --dry-run   仅预览检测结果，不执行任何删除操作
  -h, --help      显示此帮助信息
EOF
      exit 0
      ;;
    *)
      echo "未知参数: $arg (使用 -h 查看帮助)" >&2
      exit 1
      ;;
  esac
done

# 仅支持 Debian / Ubuntu / Proxmox VE (dpkg/apt)
if ! command -v dpkg-query >/dev/null 2>&1 || ! command -v apt-get >/dev/null 2>&1; then
  echo "错误：此脚本仅支持基于 dpkg/apt 的系统（Debian / Ubuntu / Proxmox VE）。" >&2
  exit 1
fi

# 自动适配 root 与 sudo 环境（Proxmox VE 默认无 sudo）
SUDO=""
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    echo "错误：请使用 root 权限运行此脚本（当前非 root 且未安装 sudo）。" >&2
    exit 1
  fi
fi

# 交互确认函数（支持 curl ... | bash 管道执行时从 /dev/tty 读取输入）
confirm_action() {
  local prompt="$1"
  local default="${2:-n}"
  local reply=""

  if [[ "$AUTO_YES" -eq 1 && "$default" != "force-ask" ]]; then
    return 0
  fi

  if [[ -r /dev/tty ]]; then
    read -r -p "${prompt} " reply </dev/tty || reply=""
  elif [[ -t 0 ]]; then
    read -r -p "${prompt} " reply || reply=""
  else
    reply="$default"
  fi

  case "$reply" in
    [yY]|[yY][eE][sS]) return 0 ;;
    *) return 1 ;;
  esac
}

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "  [DRY-RUN] $*"
  else
    "$@"
  fi
}

# 获取当前运行内核版本、主次系列号（如 7.0）及基础版本号（去掉常见 flavor 后缀，保护 Ubuntu/Debian 公共 headers）
CURRENT_KERNEL="$(uname -r)"
CURRENT_SERIES="$(echo "$CURRENT_KERNEL" | grep -oE '^[0-9]+\.[0-9]+' || true)"
CURRENT_BASE_VER="$(echo "$CURRENT_KERNEL" | sed -E 's/-(generic|lowlatency|virtual|kvm|azure|aws|gcp|oracle|oem|hwe|cloud-amd64|rt-amd64|amd64|arm64|pve)$//')"

# 安全的 apt purge：执行前用 --simulate 检测是否会意外触发新装包（如旧系列元包拉回替代内核）
safe_apt_purge() {
  local pkgs=("$@")
  local sim_out=""
  local unexpected_inst=""

  sim_out="$(apt-get -s purge --no-install-recommends "${pkgs[@]}" 2>&1 || true)"
  unexpected_inst="$(echo "$sim_out" | awk '/^Inst / { print $2 }')"

  if [[ -n "$unexpected_inst" ]]; then
    echo "警告：检测到卸载以下包会导致 APT 反向新装其他包，已自动拦截！" >&2
    echo "  待卸载: ${pkgs[*]}" >&2
    echo "  将被新装: $(echo "$unexpected_inst" | tr '\n' ' ')" >&2
    echo "  提示：通常是旧系列元包（如 proxmox-kernel-X.Y）存在 OR 依赖，请先一并移除对应元包。" >&2
    return 1
  fi

  run_cmd $SUDO env DEBIAN_FRONTEND=noninteractive apt-get purge -y --no-install-recommends "${pkgs[@]}"
}

echo "========================================"
echo "当前正在使用的内核版本: ${CURRENT_KERNEL}"
[[ "$DRY_RUN" -eq 1 ]] && echo "当前运行模式: DRY-RUN（仅预览，不执行删除）"
echo "========================================"
echo ""

# 获取所有已安装（状态为 install ok installed）的包列表
get_installed_pkgs() {
  dpkg-query -W -f='${Status}\t${Package}\n' 2>/dev/null \
    | awk -F'\t' '$1 == "install ok installed" { print $2 }'
}

# 从内核包名提取内核版本字符串（尽量还原为 uname -r 格式，用于匹配 DKMS 与关联包）
extract_kver_from_pkg() {
  local pkg="$1"
  local ver=""
  case "$pkg" in
    proxmox-kernel-*-signed)
      ver="${pkg#proxmox-kernel-}"
      ver="${ver%-signed}"
      ;;
    proxmox-kernel-*)
      ver="${pkg#proxmox-kernel-}"
      ;;
    pve-kernel-*)
      ver="${pkg#pve-kernel-}"
      ;;
    linux-image-unsigned-*)
      ver="${pkg#linux-image-unsigned-}"
      ;;
    linux-image-*)
      ver="${pkg#linux-image-}"
      ;;
  esac
  echo "$ver"
}

# 判断某版本对应的包是否属于当前运行内核（受保护）
is_current_kernel_pkg() {
  local pkg="$1"
  if [[ "$pkg" == *"$CURRENT_KERNEL"* ]]; then
    return 0
  fi
  if [[ "$pkg" == "linux-headers-${CURRENT_BASE_VER}" || "$pkg" == "linux-headers-${CURRENT_BASE_VER}-common" ]]; then
    return 0
  fi
  return 1
}

# 清理指定内核版本的 DKMS 模块
cleanup_dkms_for_kernel() {
  local kver="$1"
  if ! command -v dkms >/dev/null 2>&1 || [[ -z "$kver" ]]; then
    return 0
  fi

  local dkms_entries=""
  dkms_entries="$(dkms status 2>/dev/null | awk -F'[,:/ ]+' -v kv="$kver" '$3 == kv { print $1 " " $2 }' | sort -u || true)"
  if [[ -z "$dkms_entries" ]]; then
    return 0
  fi

  echo "  发现内核 ${kver} 关联的 DKMS 模块："
  while read -r mod ver; do
    [[ -z "$mod" || -z "$ver" ]] && continue
    echo "    - ${mod}/${ver} (${kver})"
    run_cmd $SUDO dkms remove -m "$mod" -v "$ver" -k "$kver" || true
  done <<< "$dkms_entries"
}

ALL_INSTALLED_PKGS="$(get_installed_pkgs)"

# 1. 识别已安装的旧内核镜像（仅匹配带 3 段数字版本号的具体包，排除 metapackage 与当前内核）
mapfile -t OLD_KERNEL_PKGS < <(
  echo "$ALL_INSTALLED_PKGS" \
    | grep -E '^(linux-image-(unsigned-)?|proxmox-kernel-|pve-kernel-)[0-9]+\.[0-9]+\.[0-9]+' \
    | grep -Fv "$CURRENT_KERNEL" \
    | sort -V || true
)

REMOVED_ANY=0
KEPT_KERNEL_VERS=("$CURRENT_KERNEL")
KEPT_SERIES=()
[[ -n "$CURRENT_SERIES" ]] && KEPT_SERIES+=("$CURRENT_SERIES")
[[ -n "$CURRENT_BASE_VER" && "$CURRENT_BASE_VER" != "$CURRENT_KERNEL" ]] && KEPT_KERNEL_VERS+=("$CURRENT_BASE_VER")

echo ">>> [1/5] 检查旧内核镜像"
if [[ "${#OLD_KERNEL_PKGS[@]}" -eq 0 ]]; then
  echo "未发现可清理的旧内核镜像。"
else
  echo "发现以下旧内核镜像（已排除当前内核 ${CURRENT_KERNEL} 及当前系列元包）："
  printf '  - %s\n' "${OLD_KERNEL_PKGS[@]}"
  echo ""

  for kpkg in "${OLD_KERNEL_PKGS[@]}"; do
    # 刷新已安装包列表，避免跳过已被同组清理的包
    ALL_INSTALLED_PKGS="$(get_installed_pkgs)"
    if ! echo "$ALL_INSTALLED_PKGS" | grep -Fxq "$kpkg"; then
      continue
    fi

    kver="$(extract_kver_from_pkg "$kpkg")"
    kseries="$(echo "$kver" | grep -oE '^[0-9]+\.[0-9]+' || true)"

    # 收集同版本的关联包（modules / modules-extra / headers）
    related_pkgs=("$kpkg")
    if [[ -n "$kver" ]]; then
      kver_re="${kver//./\\.}"
      while read -r rpkg; do
        [[ -z "$rpkg" ]] && continue
        if ! is_current_kernel_pkg "$rpkg"; then
          related_pkgs+=("$rpkg")
        fi
      done < <(
        echo "$ALL_INSTALLED_PKGS" \
          | grep -E "^(linux-modules(-extra)?|linux-headers|proxmox-headers|pve-headers)-${kver_re}$" || true
      )
    fi

    # 若属于旧大版本系列（如当前在 7.0，清理 6.14），一并纳入旧系列元包（如 proxmox-kernel-6.14 / proxmox-headers-6.14）
    # 防止 APT 为满足旧系列元包的 OR 依赖而反向新装 -signed 内核
    if [[ -n "$kseries" && "$kseries" != "$CURRENT_SERIES" ]]; then
      kseries_re="${kseries//./\\.}"
      while read -r mpkg; do
        [[ -z "$mpkg" ]] && continue
        related_pkgs+=("$mpkg")
      done < <(
        echo "$ALL_INSTALLED_PKGS" \
          | grep -E "^(proxmox|pve)-(kernel|headers)-${kseries_re}$" || true
      )
    fi

    echo "待清理内核包组（版本 ${kver:-未知}）："
    printf '  * %s\n' "${related_pkgs[@]}"

    if confirm_action "是否删除以上内核包及对应 DKMS 模块？(y/N):" "n"; then
      cleanup_dkms_for_kernel "$kver"
      if safe_apt_purge "${related_pkgs[@]}"; then
        REMOVED_ANY=1
        echo "已删除 ${kpkg}。"
      else
        echo "已跳过 ${kpkg}（安全拦截）。"
        [[ -n "$kver" ]] && KEPT_KERNEL_VERS+=("$kver")
        [[ -n "$kseries" ]] && KEPT_SERIES+=("$kseries")
      fi
    else
      echo "跳过 ${kpkg}。"
      [[ -n "$kver" ]] && KEPT_KERNEL_VERS+=("$kver")
      [[ -n "$kseries" ]] && KEPT_SERIES+=("$kseries")
      base_v="$(echo "$kver" | sed -E 's/-(generic|lowlatency|virtual|kvm|azure|aws|gcp|oracle|oem|hwe|cloud-amd64|rt-amd64|amd64|arm64|pve)$//')"
      [[ -n "$base_v" && "$base_v" != "$kver" ]] && KEPT_KERNEL_VERS+=("$base_v")
    fi
    echo ""
  done
fi

# 2. 检查残留的旧内核 Headers 及旧系列元包（包括内核已删但 headers/元包仍残留的情况）
echo ">>> [2/5] 检查旧内核 Headers 及旧系列元包"
ALL_INSTALLED_PKGS="$(get_installed_pkgs)"

is_kept_header() {
  local hpkg="$1"
  local kv=""
  for kv in "${KEPT_KERNEL_VERS[@]}"; do
    if [[ "$hpkg" == *"$kv"* ]]; then
      return 0
    fi
  done
  return 1
}

is_kept_series_meta() {
  local mpkg="$1"
  local s=""
  for s in "${KEPT_SERIES[@]}"; do
    if [[ "$mpkg" =~ -(kernel|headers)-${s}$ ]]; then
      return 0
    fi
  done
  return 1
}

OLD_HEADER_PKGS=()
while read -r hpkg; do
  [[ -z "$hpkg" ]] && continue
  if ! is_kept_header "$hpkg"; then
    OLD_HEADER_PKGS+=("$hpkg")
  fi
done < <(
  echo "$ALL_INSTALLED_PKGS" \
    | grep -E '^(linux-headers-|proxmox-headers-|pve-headers-)[0-9]+\.[0-9]+\.[0-9]+' \
    | sort -V || true
)

while read -r mpkg; do
  [[ -z "$mpkg" ]] && continue
  if ! is_kept_series_meta "$mpkg"; then
    OLD_HEADER_PKGS+=("$mpkg")
  fi
done < <(
  echo "$ALL_INSTALLED_PKGS" \
    | grep -E '^(proxmox|pve)-(kernel|headers)-[0-9]+\.[0-9]+$' \
    | sort -V || true
)

if [[ "${#OLD_HEADER_PKGS[@]}" -eq 0 ]]; then
  echo "未发现残留的旧内核 Headers 或旧系列元包。"
else
  echo "发现以下旧内核 Headers / 旧系列元包："
  printf '  - %s\n' "${OLD_HEADER_PKGS[@]}"
  if confirm_action "是否删除以上旧内核 Headers / 旧系列元包？(y/N):" "n"; then
    if safe_apt_purge "${OLD_HEADER_PKGS[@]}"; then
      REMOVED_ANY=1
      echo "已删除旧内核 Headers / 旧系列元包。"
    fi
  else
    echo "跳过旧内核 Headers 清理。"
  fi
fi
echo ""

# 3. 检查孤立的 DKMS 模块与 /lib/modules 空残留目录
echo ">>> [3/5] 检查孤立的 DKMS 模块与 /lib/modules 残留目录"
if command -v dkms >/dev/null 2>&1; then
  while read -r mod ver kver; do
    [[ -z "$mod" || -z "$ver" || -z "$kver" ]] && continue
    kept=0
    for kv in "${KEPT_KERNEL_VERS[@]}"; do
      [[ "$kver" == "$kv" ]] && kept=1 && break
    done
    if [[ "$kept" -eq 0 ]]; then
      echo "发现孤立 DKMS 模块: ${mod}/${ver} (内核 ${kver})"
      if confirm_action "是否移除此孤立 DKMS 模块？(y/N):" "n"; then
        run_cmd $SUDO dkms remove -m "$mod" -v "$ver" -k "$kver" || true
      fi
    fi
  done < <(dkms status 2>/dev/null | awk -F'[,:/ ]+' 'NF>=3 { print $1 " " $2 " " $3 }' | sort -u || true)
fi

if [[ -d /lib/modules ]]; then
  for moddir in /lib/modules/*; do
    [[ -d "$moddir" ]] || continue
    dname="$(basename "$moddir")"
    kept=0
    for kv in "${KEPT_KERNEL_VERS[@]}"; do
      [[ "$dname" == "$kv" ]] && kept=1 && break
    done
    if [[ "$kept" -eq 0 ]]; then
      # 仅安全清理空目录
      if [[ -z "$(ls -A "$moddir" 2>/dev/null)" ]]; then
        echo "清理空残留模块目录: ${moddir}"
        run_cmd $SUDO rmdir "$moddir" || true
      fi
    fi
  done
fi
echo ""

# 4. 自动移除无用依赖并更新引导
echo ">>> [4/5] 清理无用依赖并更新引导"
if [[ "$REMOVED_ANY" -eq 1 ]]; then
  run_cmd $SUDO env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y
fi

if command -v proxmox-boot-tool >/dev/null 2>&1 && [[ -f /etc/kernel/proxmox-boot-uuids ]]; then
  echo "刷新 Proxmox 引导 (proxmox-boot-tool refresh)..."
  run_cmd $SUDO proxmox-boot-tool refresh
fi

if command -v update-grub >/dev/null 2>&1; then
  echo "更新 GRUB 引导..."
  run_cmd $SUDO update-grub
fi
echo ""

# 5. 系统清理（可选 iwlwifi 固件、日志、APT 缓存、SSD Trim）
echo ">>> [5/5] 系统常规清理"

shopt -s nullglob
IWLWIFI_FILES=(/lib/firmware/iwlwifi-*.ucode /lib/firmware/iwlwifi-*.ucode.zst)
shopt -u nullglob
if [[ "${#IWLWIFI_FILES[@]}" -gt 0 ]]; then
  echo "检测到 ${#IWLWIFI_FILES[@]} 个 Intel 无线网卡固件文件 (/lib/firmware/iwlwifi-*.ucode*)。"
  if confirm_action "是否删除这些 Intel 无线网卡固件？（使用 Wi-Fi 的设备请选 n）(y/N):" "force-ask"; then
    run_cmd $SUDO rm -f "${IWLWIFI_FILES[@]}"
    echo "已删除 iwlwifi 固件。"
  else
    echo "保留 iwlwifi 固件。"
  fi
fi

if command -v journalctl >/dev/null 2>&1; then
  echo "清除 1 天前的系统日志..."
  run_cmd $SUDO journalctl --vacuum-time=1d
fi

echo "清除 APT 缓存..."
run_cmd $SUDO apt-get clean

if command -v fstrim >/dev/null 2>&1; then
  echo "执行 SSD Trim 操作..."
  run_cmd $SUDO fstrim --all -v || true
fi

echo ""
echo "========================================"
echo "所有操作已完成。当前保留内核: ${CURRENT_KERNEL}"
echo "========================================"
