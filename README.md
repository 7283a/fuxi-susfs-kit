# fuxi GKI 5.15.167 构建套件（SukiSU Nova builtin-new + SUSFS）

针对 **Xiaomi 13 (fuxi) / HyperOS 2 (Android 15) / 内核 5.15.167-android13-8**
（AOSP ACK commit `bf0a81a7f319a3fa67af9729fe36783ffb1f5e7d`）。

在 GitHub Actions 上把 **SukiSU Nova 官方 `builtin-new` 分支** 和 **SUSFS 官方
`susfs4ksu` 补丁** 编进内核，产出 `boot-fuxi-*.img`（boot header v4、无 ramdisk，
可直接 `fastboot flash boot` 到当前槽）。

## 来源（全部锁定，仅官方来源）

| 组件 | 来源 | 锁定 |
|---|---|---|
| AOSP GKI 内核 + 构建系统 | `android.googlesource.com/kernel/manifest`（Google 官方） | commit `bf0a81a7f319…` |
| SukiSU Nova 内核代码 | `https://github.com/SukiSU-Nova/SukiSU-Nova` `builtin-new`（官方） | commit `5a3ec4145059ed2c4f22c70a16a28a616e104c33` |
| SUSFS 内核补丁 | `https://gitlab.com/simonpunk/susfs4ksu` `gki-android13-5.15`（SUSFS 官方项目） | commit `c5bef918803b70f1852cdd954665cddc1d8d7c6e` |
| GitHub Actions | `actions/checkout`、`actions/upload-artifact`（GitHub 官方） | 锁定 commit SHA |

**不含社区仓库的脚本或代码**。`scripts/build.sh`、`scripts/install-deps.sh`、
`.github/workflows/build-fuxi.yml`、`configs/fuxi-susfs.config` 为本套件自写，
仅执行“取官方源码 → 打官方补丁 → 用 AOSP 官方构建 → 打包 boot”。

## 隐藏层自检修补（本脚本自写，不属于上游）

`scripts/build.sh` 编译前会做四处针对目标设备的隐藏修补：

1. **内核发行串**：改写 `scripts/setlocalversion`，固定输出原厂后缀
   `-android13-8-00014-gbf0a81a7f319-ab13297889`，使
   `5.15.167-android13-8` 的 `uname` 与 `/proc/version` 均为原厂串
   （不再依赖 SUSFS 的 uname 伪装来掩盖 `/proc/version`）。
2. **SELinux DirtySepolicy 侧信道**：在 SUSFS 的
   `susfs_sel_write_access()` 里，对 app uid 的以下 4 组探测强制 `allowed=0`：
   `shell→su`、`kernel→adb_data_file`、`zygote→adb_data_file`、
   `untrusted_app→ksu`；同时把返回的 `avd.seqno` 固定为 `1`。
3. **KSU SELinux 隐藏计时日志**：SukiSU `selinux_hide` 在每次隐藏上下文写入时
   都调用 `pr_info` 打印，dmesg 会被写满，且 DuckDetector 的 KSU context timing
   正据此判为计时侧信道。这里把 `setprocattr` / `inode_setxattr` /
   `selinux_transaction_write` / `sel_open_handle_status` 及 `slow_avc_audit`
   的热路径 `pr_info` 降为 `pr_debug`，不改逻辑。
4. **SUSFS KSU 挂载组 ID**：SUSFS 会给 ksu 域创建的挂载分配
   `DEFAULT_KSU_MNT_GROUP_ID=200000` 的 peer group。app 的 mountinfo 里出现
   `master:200000`，NativeTest 旧的 peer-group-gap 启发式会算成
   `200000-84=199916 missing > 1 allowed` 而报 mount DANGER。这里把该起点改为
   `1`（仍由内核 IDA 保证唯一，不冲突），只改组 ID；SUSFS 用于隐藏挂载的
   `DEFAULT_KSU_MNT_ID=2000000000` 阈值保持不变。

> KSU 的假 status 页**保持上游 0/0 基线不动**。DirtySepolicy 会按内核版本校验：
> `<6.10` 应为 `sequence=0/policyload=0`，`>=6.10` 才是 `4/1`；fuxi 5.15 若改成
> 4/1 会被判成“状态页计数异常”。
>
> 这些只是几行逻辑，用于绕过 Duck Detector/Maple/春秋 的同步 SELinux/mount 判据；
> 如检测器日后更新判据，可能需要继续跟进。

> ⚠️ SUSFS 是 **SUSFS 项目官方**（`simonpunk/susfs4ksu`），不是 SukiSU Nova 官方；
> 它是“隐藏”功能的代码来源。如果你要求“只含 SukiSU Nova 官方”，那就没有 SUSFS。

## 固定参数

```
KSU_VERSION = 35000        # = SukiSU Nova 管理器 v3.0.0 的 versionCode
KSU_PKG     = com.sukisu.nova
```

内核配置追加（`configs/fuxi-susfs.config`）：

```
CONFIG_KSU=y
CONFIG_KSU_SUSFS=y / CONFIG_KSU_SUSFS_INLINE_HOOK=y
CONFIG_KSU_SUSFS_SUS_PATH / SUS_MOUNT / SUS_KSTAT / SPOOF_UNAME /
ENABLE_LOG / HIDE_KSU_SUSFS_SYMBOLS / SPOOF_CMDLINE_OR_BOOTCONFIG /
OPEN_REDIRECT / SUS_MAP / PRIORITY_UID_FILTER = y
```

官方文档指出 `builtin-new` 分支在 `CONFIG_KSU_SUSFS=y` 时走 SUSFS inline hook，
**不需要手动 hook 补丁**（因此没有 hook 脚本，也没有 `apply_hooks` 这类社区工具）。

## 用法

1. GitHub 新建 **Public** 仓库（public runner 4C/16G）。
2. 把本目录**里面的文件**（`.github/`、`scripts/`、`configs/`、`README.md`）
   上传到仓库根目录，保留 `.github/workflows/build-fuxi.yml` 路径。
3. 仓库 → **Actions** → `Build fuxi GKI 5.15.167 (SukiSU Nova builtin-new + SUSFS)`
   → **Run workflow**。
4. 约 30–60 分钟（超时上限 5 小时）。完成后下载 artifact `fuxi-gki-kernel-susfs`，
   解压得到 `boot-fuxi-*.img`、`Image`、`BUILD_INFO.txt`、`SHA256SUMS`、
   `.config`、`System.map`、`Module.symvers`、`build.log`。
5. 核对 `BUILD_INFO.txt`：
   - `sukisu_branch=builtin-new`、`sukisu_commit=5a3ec4145059…`
   - `susfs_commit=c5bef918803b…`
   - `ksu_version=35000`、`ksu_package=com.sukisu.nova`
   - `aosp_commit=bf0a81a7f319…`
6. `sha256sum -c SHA256SUMS` 校验。

## SukiSU Nova 管理器

- APK：`SukiSU_Nova_v3.0.0_35000-arm64-v8a-release.apk`
- 下载：<https://github.com/SukiSU-Nova/SukiSU-Nova/releases/download/v3.0.0/SukiSU_Nova_v3.0.0_35000-arm64-v8a-release.apk>
- SHA-256：`1202adb835a64d8b3df703da7884a2966f8728c131cffb29fb5f48d31d81ac85`
- 不要自动升级管理器（`ksuVersion` 必须与内核精确相等）。

## 刷机前准备

- 备份当前设备的原厂 `boot.img`、`init_boot.img`、`vendor_boot.img`。
- 先确认当前槽：`fastboot getvar current-slot`；只刷当前槽，另一槽保留原厂镜像。
- 不要动 `vbmeta`，不要重新上锁。

## 回滚

```powershell
# <slot> 为当前槽（a 或 b）
fastboot flash boot_<slot>       boot.img
fastboot flash init_boot_<slot>  init_boot.img
fastboot flash vendor_boot_<slot> vendor_boot.img
fastboot reboot
```

数据不受影响。若只是模块问题：开机第一屏后连续按音量下 >3 次进入 KernelSU 安全模式。

## 已知风险

- SUSFS 的 `gki-android13-5.15` 补丁面向较新的 5.15.x，对 5.15.167 可能出现 hunk
  对不上而失败（脚本会停在该步，不会产出错误内核），届时需要手工调整上下文。
- 自定义内核可能导致个别厂商模块/功能异常；刷后用
  `dmesg | grep -iE "version magic|Unknown symbol|module_layout"` 检查，
  并实测 WiFi、相机、指纹、声音、触控、SIM。
- SUSFS / SukiSU Nova 源码本身仍是第三方项目代码，锁定 commit 只是把内容固定在
  你本次审查的版本。
