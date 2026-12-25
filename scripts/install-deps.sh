#!/usr/bin/env bash
# 安装 AOSP GKI 内核构建依赖（Ubuntu 22.04/24.04 或 GitHub Actions）
set -euo pipefail

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo"; fi

$SUDO apt-get update
$SUDO apt-get install -y --no-install-recommends \
  git curl ca-certificates python3 bc bison build-essential flex \
  libelf-dev libssl-dev libncurses-dev rsync unzip zip lz4 ccache \
  xz-utils cpio kmod patch

mkdir -p "$HOME/bin"
if [ ! -x "$HOME/bin/repo" ]; then
  curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "$HOME/bin/repo"
  chmod +x "$HOME/bin/repo"
fi

echo "[install-deps] done"
