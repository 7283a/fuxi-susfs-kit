#!/usr/bin/env bash
# =============================================================================
# fuxi (Xiaomi 13) GKI 5.15.167 内核构建 —— 自写脚本
#
# 只使用官方来源：
#   AOSP ACK    https://android.googlesource.com/kernel/manifest
#   SukiSU Nova https://github.com/SukiSU-Nova/SukiSU-Nova  (builtin-new)
#   SUSFS       https://gitlab.com/simonpunk/susfs4ksu
# 不注入 KernelPatch/KPM，不包含社区仓库的构建脚本。
#
# 下列隐藏层修补为本脚本自行编写（只针对目标设备隐藏目的，非上游代码）：
#   - UTS_RELEASE 固定为原厂串，避免 /proc/version 暴露自编译内核
#   - 屏蔽 DirtySepolicy 探测的 4 组规则对，并把 app uid 的 /access seqno 固定为 1
#   - KSU 假 status 页保持上游对 5.15 的 0/0 基线（检测器按内核版本校验该基线）
#
# 产物：out/Image、out/boot-fuxi-*.img、out/BUILD_INFO.txt、out/SHA256SUMS
# =============================================================================
set -euo pipefail

MAIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$MAIN_DIR/work}"
OUT="${OUT:-$MAIN_DIR/out}"

AOSP_MANIFEST="https://android.googlesource.com/kernel/manifest"
AOSP_COMMIT="bf0a81a7f319a3fa67af9729fe36783ffb1f5e7d"
MANIFEST_REF="${MANIFEST_REF:-}"

KSU_REPO="https://github.com/SukiSU-Nova/SukiSU-Nova"
KSU_BRANCH="builtin-new"
KSU_COMMIT="5a3ec4145059ed2c4f22c70a16a28a616e104c33"
KSU_VERSION="${KSU_VERSION:-35000}"
KSU_PACKAGE="${KSU_PKG:-com.sukisu.nova}"

SUSFS_REPO="https://gitlab.com/simonpunk/susfs4ksu"
SUSFS_BRANCH="gki-android13-5.15"
SUSFS_COMMIT="c5bef918803b70f1852cdd954665cddc1d8d7c6e"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '\n[FATAL] %s\n' "$*" >&2; exit 1; }

mkdir -p "$OUT"

clone_commit() {  # $1=url $2=branch $3=commit $4=dir
  local url=$1 branch=$2 commit=$3 dir=$4
  rm -rf "$dir"
  git clone --quiet --depth 1 --branch "$branch" "$url" "$dir" ||
    die "git clone 失败：$url"
  if [ "$(git -C "$dir" rev-parse HEAD)" != "$commit" ]; then
    git -C "$dir" fetch --quiet --depth 1 origin "$commit" ||
      die "拉取 commit 失败：$url $commit"
    git -C "$dir" checkout --quiet FETCH_HEAD
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] ||
    die "commit 校验失败：$url（期望 $commit）"
  log "已获取 $url @ $commit"
}

# ---- 1. AOSP 内核源码 --------------------------------------------------------
if [ ! -d "$WORK/.repo" ]; then
  mkdir -p "$WORK"
  # 日期化 manifest（common-android13-5.15-2024-11）引用的 project 分支
  # android13-5.15-2024-11 已被 Google 移除（只剩 tag 和 deprecated 分支），
  # 因此默认使用 android13-5.15 的 LTS manifest，随后强制 checkout 固定 commit。
  ref="${MANIFEST_REF:-common-android13-5.15}"
  log "repo init（ref=$ref）"
  ( cd "$WORK" &&
    repo init -q -u "$AOSP_MANIFEST" -b "$ref" --no-repo-verify )

  sync_repo() {
    ( cd "$WORK" && repo sync -c -j"$(nproc)" --no-clone-bundle --retry-fetches=3 )
  }

  if ! sync_repo; then
    if [ "$ref" != "common-android13-5.15" ]; then
      log "repo sync 失败，回退到 common-android13-5.15"
      ( cd "$WORK" &&
        repo init -q -u "$AOSP_MANIFEST" -b common-android13-5.15 --no-repo-verify )
      sync_repo || die "repo sync 失败"
    else
      die "repo sync 失败"
    fi
  fi
fi

KERNEL_DIR="$WORK/common"
[ -d "$KERNEL_DIR" ] || die "缺少 $KERNEL_DIR（repo sync 不完整）"
git -C "$KERNEL_DIR" checkout -q "$AOSP_COMMIT" ||
  die "无法 checkout AOSP commit $AOSP_COMMIT"
log "AOSP 内核源码 HEAD = $(git -C "$KERNEL_DIR" rev-parse HEAD)"

# ---- 2. SukiSU Nova 官方 builtin-new -----------------------------------------
log "获取 SukiSU Nova $KSU_BRANCH"
clone_commit "$KSU_REPO" "$KSU_BRANCH" "$KSU_COMMIT" "$WORK/ksu-src"

log "集成 drivers/kernelsu"
rm -rf "$KERNEL_DIR/drivers/kernelsu"
mkdir -p "$KERNEL_DIR/drivers/kernelsu"
cp -a "$WORK/ksu-src/kernel/." "$KERNEL_DIR/drivers/kernelsu/"

if [ ! -d "$KERNEL_DIR/drivers/kernelsu/include/uapi" ] && [ -d "$WORK/ksu-src/uapi" ]; then
  cp -a "$WORK/ksu-src/uapi" "$KERNEL_DIR/drivers/kernelsu/include/uapi"
fi
[ -d "$KERNEL_DIR/drivers/kernelsu/include/uapi" ] || die "缺少 KSU uapi 头文件"

grep -q 'kernelsu' "$KERNEL_DIR/drivers/Makefile" ||
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KERNEL_DIR/drivers/Makefile"
grep -q 'drivers/kernelsu/Kconfig' "$KERNEL_DIR/drivers/Kconfig" ||
  printf '\nsource "drivers/kernelsu/Kconfig"\n' >> "$KERNEL_DIR/drivers/Kconfig"

# 固定 KSU_VERSION/KSU_PACKAGE_NAME，并移除 Makefile 里构建期访问网络的行
python3 - "$KERNEL_DIR/drivers/kernelsu/Makefile" "$KSU_VERSION" "$KSU_PACKAGE" "$KSU_COMMIT" <<'PY'
import re, sys
path, version, package, commit = sys.argv[1:5]
s = open(path, encoding="utf-8").read()
s = re.sub(r"(?m)^KSU_VERSION\s*:=.*$", f"KSU_VERSION := {version}", s)
s = re.sub(r"(?m)^KSU_VERSION_FULL\s*:=.*$",
           f"KSU_VERSION_FULL := v3.0.0-{commit[:8]}@builtin-new", s)
s = re.sub(r"(?m)^KSU_GITHUB_VER\s*:=.*$", "KSU_GITHUB_VER := 3.0.0", s)
s = re.sub(r"(?m)^GITHUB_COMMITS\s*:=.*$", "GITHUB_COMMITS :=", s)
s = re.sub(r"(?m)^LOCAL_COUNT\s*:=.*$", "LOCAL_COUNT :=", s)
s = re.sub(r"(?m)^.*fetch --unshallow.*$", "", s)
s = re.sub(r"(?m)^KSU_PACKAGE_NAME\s*:=.*$", f"KSU_PACKAGE_NAME := {package}", s)
open(path, "w", encoding="utf-8").write(s)
t = open(path, encoding="utf-8").read()
assert f"KSU_VERSION := {version}" in t, "KSU_VERSION 未写入"
assert f"KSU_PACKAGE_NAME := {package}" in t, "KSU_PACKAGE_NAME 未写入"
print(f"[ksu] KSU_VERSION={version} package={package}")
PY

# ---- 3. SUSFS 官方补丁 -------------------------------------------------------
log "获取 susfs4ksu $SUSFS_BRANCH"
clone_commit "$SUSFS_REPO" "$SUSFS_BRANCH" "$SUSFS_COMMIT" "$WORK/susfs4ksu"

SUSFS_PATCH="$WORK/susfs4ksu/kernel_patches/50_add_susfs_in_${SUSFS_BRANCH}.patch"
[ -f "$SUSFS_PATCH" ] || die "找不到 $SUSFS_PATCH"
cp -a "$WORK/susfs4ksu/kernel_patches/fs/." "$KERNEL_DIR/fs/"
cp -a "$WORK/susfs4ksu/kernel_patches/include/linux/." "$KERNEL_DIR/include/linux/"
if ! patch -p1 --batch -d "$KERNEL_DIR" < "$SUSFS_PATCH"; then
  log "SUSFS 补丁有 hunk 未应用，检查是否为已知的 5.15.167 上下文差异"
  rej="$(cd "$KERNEL_DIR" && find . -name '*.rej' | sort)"
  printf '%s\n' "$rej" | grep -qx '\./fs/namespace\.c\.rej' ||
    die "缺少预期的 namespace.c.rej"
  printf '%s\n' "$rej" | grep -qx '\./fs/proc/task_mmu\.c\.rej' ||
    die "缺少预期的 task_mmu.c.rej"
  unexpected="$(printf '%s\n' "$rej" |
    grep -vE '^\./fs/(namespace\.c|proc/task_mmu\.c)\.rej$' || true)"
  [ -z "$unexpected" ] || die "SUSFS 有意外未应用的 hunk：$unexpected"
  python3 - "$KERNEL_DIR" <<'PY'
import sys
root = sys.argv[1]


def read(p):
    return open(p, encoding="utf-8", errors="surrogateescape").read()


def write(p, s):
    open(p, "w", encoding="utf-8", errors="surrogateescape").write(s)


p = root + "/fs/namespace.c"
s = read(p)
if "linux/susfs_def.h" not in s:
    for a in ("#include <linux/mnt_idmapping.h>\n",
              "#include <linux/shmem_fs.h>\n",
              "#include <linux/fs_context.h>\n"):
        if a in s:
            s = s.replace(a, a + "#ifdef CONFIG_KSU_SUSFS\n"
                          "#include <linux/susfs_def.h>\n"
                          "#endif\n", 1)
            break
    else:
        raise SystemExit("namespace.c: 未找到 include 锚点")
if "#define CL_COPY_MNT_NS" not in s:
    anchor = "/* Maximum number of mounts in a mount namespace */\n"
    if anchor not in s:
        raise SystemExit("namespace.c: 未找到 mounts 注释锚点")
    s = s.replace(anchor,
        "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
        "extern bool susfs_is_current_ksu_domain(void);\n"
        "extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;\n\n"
        "#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */\n"
        "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n\n" + anchor, 1)
write(p, s)

p = root + "/fs/proc/task_mmu.c"
s = read(p)
if "linux/susfs_def.h" not in s:
    for a in ("#include <linux/pkeys.h>\n", "#include <linux/uaccess.h>\n"):
        if a in s:
            s = s.replace(a, a +
                "#if defined(CONFIG_KSU_SUSFS_SUS_KSTAT) || defined(CONFIG_KSU_SUSFS_SUS_MAP) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)\n"
                "#include <linux/susfs_def.h>\n"
                "#endif\n", 1)
            break
    else:
        raise SystemExit("task_mmu.c: 未找到 include 锚点")
write(p, s)
print("[susfs] 已补齐 2 个 include/宏 hunk（5.15.167 无 trace/hooks 头）")
PY
  rm -f "$KERNEL_DIR/fs/namespace.c.rej" "$KERNEL_DIR/fs/proc/task_mmu.c.rej"
fi

# ---- 3.5 隐藏层自检修补（自写） ---------------------------------------------
# 目的：消除第三方检测器对 SELinux 侧信道、计时侧信道、mount 启发式与自编译内核串的命中。
#  1) /sys/fs/selinux/access 对 app uid 屏蔽 4 组 root 规则对，并把返回的
#     seqno 固定为 1（DirtySepolicy 兼容性判据要求 avdSeqNo=1）；
#  2) scripts/setlocalversion 固定输出原厂内核后缀，/proc/version 不再是自编译串；
#  3) 把 KSU selinux_hide 热路径的 pr_info 降为 pr_debug，消除 DuckDetector 的
#     KSU context timing 侧信道（pr_info 在每次隐藏上下文写入时同步打印，dmesg 已堆到 2 万+ 条）；
#  4) 把 SUSFS 的 KSU 挂载组 ID 起点 200000 改为 1，避免 NativeTest peer-group gap
#     启发式（mountinfo 出现 master:200000，missing=200000-84 远超 allowance）。
#     只改组 ID，SUSFS 用于隐藏挂载的 mnt_id 阈值（DEFAULT_KSU_MNT_ID）保持不变。
# 注意：KSU 假 status 页不能改成 4/1。DirtySepolicy 会按内核版本校验基线：
#   <6.10 必须 sequence=0/policyload=0，>=6.10 才是 4/1；fuxi 5.15 必须保持 0/0。
python3 - "$KERNEL_DIR" <<'PY'
import sys

root = sys.argv[1]


def read(p):
    return open(p, encoding="utf-8", errors="surrogateescape").read()


def write(p, s):
    open(p, "w", encoding="utf-8", errors="surrogateescape").write(s)


# 1) SELinux access 侧信道
p = root + "/security/selinux/selinuxfs.c"
s = read(p)
if "hide KSU/DirtySepolicy probes" not in s:
    anchor = "susfs_security_compute_av_user(state, ssid, tsid, tclass, &avd);\n"
    if anchor not in s:
        raise SystemExit("selinuxfs.c: 找不到 suspfs access 锚点")
    block = anchor + (
        "\t/* hide KSU/DirtySepolicy probes for app uids */\n"
        "\tif ((!strcmp(scon, \"u:r:shell:s0\") && !strcmp(tcon, \"u:r:su:s0\")) ||\n"
        "\t    (!strcmp(scon, \"u:r:kernel:s0\") && !strcmp(tcon, \"u:object_r:adb_data_file:s0\")) ||\n"
        "\t    (!strcmp(scon, \"u:r:zygote:s0\") && !strcmp(tcon, \"u:object_r:adb_data_file:s0\")) ||\n"
        "\t    (!strcmp(scon, \"u:r:untrusted_app:s0\") && !strcmp(tcon, \"u:r:ksu:s0\")))\n"
        "\t\tavd.allowed = 0;\n"
        "\n"
        "\t/* DirtySepolicy baseline: avdSeqNo must be 1 */\n"
        "\tavd.seqno = 1;\n"
    )
    write(p, s.replace(anchor, block, 1))
    print("[hide] selinuxfs.c: masked DirtySepolicy probes + seqno=1")
else:
    print("[hide] selinuxfs.c: already patched")

# 2) /proc/version 伪装为原厂内核版本串
p = root + "/scripts/setlocalversion"
s = read(p)
if "KSU_UTS_RELEASE_FIXED" not in s:
    marker = "#!/bin/sh\n"
    if marker not in s:
        raise SystemExit("setlocalversion: 找不到 shebang")
    s = s.replace(
        marker,
        marker
        + "# KSU_UTS_RELEASE_FIXED: 固定输出原厂 fuxi 内核发行串\n"
        + "echo '-android13-8-00014-gbf0a81a7f319-ab13297889'\n"
        + "exit 0\n",
        1,
    )
    write(p, s)
    print("[hide] setlocalversion: release suffix fixed to stock")
else:
    print("[hide] setlocalversion: already patched")

# 3) 关闭 KSU selinux_hide 热路径日志（计时侧信道）
p = root + "/drivers/kernelsu/feature/selinux_hide.c"
s = read(p)
changed = 0
for old in (
    'pr_info("selinux_hide: setprocattr: destroy:',
    'pr_info("selinux_hide: inode_setxattr: destroy:',
    'pr_info("selinux_hide: selinux_transaction_write: destroy:',
    'pr_info("selinux_hide: sel_open_handle_status: served fake_page',
):
    if old in s:
        s = s.replace(old, old.replace("pr_info(", "pr_debug(", 1))
        changed += 1
    elif old.replace("pr_info(", "pr_debug(", 1) in s:
        changed += 1
if 'pr_info("selinux_hide: setprocattr: destroy:' in s:
    raise SystemExit("selinux_hide.c: setprocattr 日志仍未降级")
write(p, s)
print(f"[hide] selinux_hide.c: hot-path pr_info -> pr_debug ({changed} sites)")

p = root + "/drivers/kernelsu/downstream/slow_avc_audit_defs.h"
s = read(p)
old = 'pr_info("selinux_hide: slow_avc_audit: replace tsid:'
if old in s:
    write(p, s.replace(old, old.replace("pr_info(", "pr_debug(", 1)))
    print("[hide] slow_avc_audit_defs.h: replace-tsid log -> pr_debug")

# 4) SUSFS KSU 挂载组 ID 200000 -> 1（避开 NativeTest peer-group gap）
p = root + "/include/linux/susfs_def.h"
s = read(p)
old = "#define DEFAULT_KSU_MNT_GROUP_ID 200000"
new = "#define DEFAULT_KSU_MNT_GROUP_ID 1"
if old in s:
    write(p, s.replace(old, new, 1))
    print("[hide] susfs_def.h: DEFAULT_KSU_MNT_GROUP_ID 200000 -> 1")
elif new in s:
    print("[hide] susfs_def.h: group id already 1")
else:
    raise SystemExit("susfs_def.h: 找不到 DEFAULT_KSU_MNT_GROUP_ID")
PY

# ---- 4. 内核配置 -------------------------------------------------------------
cat "$MAIN_DIR/configs/fuxi-susfs.config" >> "$KERNEL_DIR/arch/arm64/configs/gki_defconfig"

# ---- 5. 编译 -----------------------------------------------------------------
BUILD_SH=""
for cand in "$WORK/build/build.sh" "$WORK/common/build/build.sh"; do
  [ -x "$cand" ] && { BUILD_SH="$cand"; break; }
done
[ -n "$BUILD_SH" ] || die "找不到 AOSP build.sh"

while IFS= read -r f; do
  case "$f" in
    *build.config*) sed -i 's/check_defconfig/true/g' "$f" ;;
  esac
done < <(grep -rl 'check_defconfig' "$WORK/common" "$WORK/build" 2>/dev/null || true)

log "开始编译（BUILD_CONFIG=common/build.config.gki.aarch64）"
( cd "$WORK" && BUILD_CONFIG=common/build.config.gki.aarch64 "$BUILD_SH" 2>&1 | tee "$OUT/build.log" )

IMAGE="$(find "$WORK/out" -path '*/dist/Image' -type f | head -n1 || true)"
[ -n "$IMAGE" ] || die "编译结束但找不到 dist/Image"
cp -f "$IMAGE" "$OUT/Image"
for f in .config System.map Module.symvers; do
  p="$(find "$WORK/out" -name "$f" | head -n1 || true)"
  [ -n "$p" ] && cp -f "$p" "$OUT/$f" || true
done

# ---- 6. 打包 boot.img（Android boot header v4，4096 页，无 ramdisk） ---------
BOOT_IMG="$OUT/boot-fuxi-$(date +%Y%m%d-%H%M).img"
python3 - "$OUT/Image" "$BOOT_IMG" <<'PY'
import os, struct, sys
kernel_path, out_path = sys.argv[1], sys.argv[2]
kernel = open(kernel_path, "rb").read()
if not kernel:
    sys.exit("empty kernel")
PAGE = 4096
HDR = 1584
h = bytearray(HDR)
struct.pack_into("<8s", h, 0, b"ANDROID!")
struct.pack_into("<I", h, 8, len(kernel))   # kernel_size
struct.pack_into("<I", h, 12, 0)            # ramdisk_size
struct.pack_into("<I", h, 16, 0)            # os_version
struct.pack_into("<I", h, 20, HDR)          # header_size
struct.pack_into("<I", h, 40, 4)            # header_version
struct.pack_into("<I", h, 1580, 0)          # signature_size
data = bytes(h) + b"\x00" * (PAGE - HDR) + kernel
data += b"\x00" * ((-len(kernel)) % PAGE)
open(out_path, "wb").write(data)
magic = data[:8]
ksize, rsize = struct.unpack_from("<II", data, 8)
hver, = struct.unpack_from("<I", data, 40)
assert magic == b"ANDROID!" and hver == 4 and rsize == 0 and ksize == len(kernel)
print(f"[pack] {out_path}: {os.path.getsize(out_path)} bytes, kernel={ksize}, ramdisk=0, header=v4")
PY
[ -s "$BOOT_IMG" ] || die "boot.img 打包失败"

# ---- 7. 构建信息与校验 -------------------------------------------------------
{
  echo "build_time=$(date -u +%FT%TZ)"
  echo "device=fuxi"
  echo "aosp_commit=$AOSP_COMMIT"
  echo "sukisu_repo=$KSU_REPO"
  echo "sukisu_branch=$KSU_BRANCH"
  echo "sukisu_commit=$KSU_COMMIT"
  echo "ksu_version=$KSU_VERSION"
  echo "ksu_package=$KSU_PACKAGE"
  echo "susfs_repo=$SUSFS_REPO"
  echo "susfs_branch=$SUSFS_BRANCH"
  echo "susfs_commit=$SUSFS_COMMIT"
  echo "kernel_release=$(strings "$OUT/Image" | grep -m1 'Linux version' || true)"
  echo "boot_img=$(basename "$BOOT_IMG") boot_img_size=$(stat -c%s "$BOOT_IMG")"
} > "$OUT/BUILD_INFO.txt"
( cd "$OUT" && sha256sum Image boot-fuxi-*.img > SHA256SUMS )
log "完成。产物："
ls -lh "$OUT" | head -n 20
cat "$OUT/BUILD_INFO.txt"
