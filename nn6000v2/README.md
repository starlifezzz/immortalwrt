# Link NN6000 v2 设备层（随官方 immortalwrt fork 分发）

本目录 + `.github/workflows/nn6000v2-release.yml` 全部为**纯新增文件**，不修改上游
`immortalwrt/immortalwrt` 任何已跟踪文件 → 在 fork 仓库点击 **Sync fork** 合并上游时
不会产生冲突（当前 `test` 分支相对上游 master：ahead 6 / behind 0，91 个文件全为 added）。

当前发布线为 `test` 分支的 **PPE-only** 方案：直接使用上游 `immortalwrt/immortalwrt`
master 自带的 `qca_edma` + `qca_ppe` 驱动（`ipq60xx/config-default` 中的
`CONFIG_QCOM_EDMA=y` / `CONFIG_QCOM_80211AX_PPE=y`）与上游 dts，**不含 NSS/ECM 栈**
（`package/qca-nss`、nss-overlay、ath11k-firmware-ddwrt 覆盖均已移除）。

## 目录

| 路径 | 内容 |
| :--- | :--- |
| `nn6000v2/configs/` | 构建配置：`link_nn6000v2_ppe.config`（主配置）、`docker_deps.config` |
| `nn6000v2/patches/` | 首启 uci-defaults（`990`/`991`/`992`/`994`）、运行期 init 脚本（`fix_overlay_shadow`、`fix_firewall_harden`、`system_tune`、`ssh_harden`、`fix_luci_rpcd`、`smp_affinity`、`emmc_health`）、`sysctl_custom.conf`、`nginx.config`、`uwsgi.init`、`overlay-backup.sh`、`51-miniupnpd_wan_restart`（hotplug）、`miniupnpd-050-*.patch`、`luci_diag`、`cpuusage`、`tempinfo`、`wwan.js` |
| `nn6000v2/scripts/` | 构建脚本：`build.sh`（入口）、`update.sh`（编排）、`system.sh`（编译期 fix）、`packages.sh`（第三方钉版包 clone）、`feeds.sh`、`general.sh`；设备侧体检 `healthcheck.sh`（H1–H6，管道送进路由器执行） |
| `nn6000v2/ci/` | CI 辅助脚本（`init_build_environment.sh`，sha256 已在 workflow 中钉死） |
| `nn6000v2/packages/libffi/` | 本地 vendored libffi 包（上游 core 缺 libffi 时兜底注入，见 `system.sh` 的 `fix_libffi_missing`） |

## 构建流程

CI：`.github/workflows/nn6000v2-release.yml`（`DEVICE_MODEL=link_nn6000v2_ppe`、`REPO_BRANCH=test`、`BUILD_DIR=imm-ppe`）

- 触发：push 到 `test`、手动 `workflow_dispatch`（可填 PPPoE 账号密码，留空为占位符 `-`）、
  每周 cron（UTC 周日 20:17 = 北京周一 04:17）。
- CI 把 fork 仓库自身 clone 到 `action_build`，随后执行 `nn6000v2/scripts/build.sh`：
  1. `update.sh`：clone/清理 → feeds → 第三方钉版包 clone → 各编译期 fix 与运行期脚本安装
     （`fix_default_set` 装 uci-defaults/sysctl/wwan.js、`install_tuning_scripts` 装加固/调优脚本、
     `install_overlay_shadow`、`install_emmc_health`、`set_nginx_default_config` 等）；
  2. `build.sh`：应用 `.config` → netfilter workaround → 内核分区 12MB（`modify_kernel_size`）→
     `restrict_to_link_nn6000` → `make defconfig` + 关键符号断言（`CONFIG_OPENSSL_KTLS`、
     `kmod-nft-offload`、`kmod-tcp-bbr`、`CONFIG_QCOM_EDMA`、`CONFIG_QCOM_80211AX_PPE`）→
     写构建指纹 `/etc/nn6000v2-buildinfo`（上游 commit / config sha256）→ 编译 WiFi 版 →
     自动接续编译 nowifi 版（从 `DEFAULT_PACKAGES`/`DEVICE_PACKAGES` 摘除 wpad、ath11k 与
     ipq-wifi BDF）→ 产物输出到 `firmware/`。
- 发布：GitHub Release，tag `<BUILD_DATE>_link_nn6000v2_ppe`，保留最近 30 个。
- 变体：WiFi 版与 nowifi 版版本串相同，只能按 `/rom` 内容区分
  （无 `usr/sbin/wpad*`、`hostapd*` 且无 `lib/firmware/ath11k/` = nowifi）。

## 本地使用

```sh
# 在 fork 仓库根目录执行（会自行 clone 上游到 imm-ppe；一次构建自动产出 WiFi + nowifi 双版本）
./nn6000v2/scripts/build.sh link_nn6000v2_ppe

# 仅校验 .config 求值（跑完 defconfig 即退出，不编译）
./nn6000v2/scripts/build.sh link_nn6000v2_ppe debug

# 刷机后设备侧体检（H1-H6，FAIL 时 rc=1）
ssh -i ~/.ssh/id_ed25519 -p 223 root@10.0.0.1 'sh -s' < nn6000v2/scripts/healthcheck.sh
```
