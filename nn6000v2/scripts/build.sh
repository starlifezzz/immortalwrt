#!/usr/bin/env bash

set -e

# Determine nn6000v2 path
if [ -d "nn6000v2" ]; then
    NN6000V2_PATH="nn6000v2"
elif [ -d "../nn6000v2" ]; then
    NN6000V2_PATH="../nn6000v2"
else
    echo "Error: nn6000v2 directory not found!"
    exit 1
fi

BASE_PATH=$(cd "$NN6000V2_PATH" && pwd)

Dev=$1
Build_Mod=$2

CONFIG_FILE="$BASE_PATH/configs/$Dev.config"

if [[ ! -f $CONFIG_FILE ]]; then
    echo "Config not found: $CONFIG_FILE"
    exit 1
fi

# R2 (2027-01-02): 「仅 nowifi」用法（Dev 名含 nowifi）从未实现 —— 旧逻辑中
# make / nowifi 后处理段都被 `!= *"nowifi"*` 门控跳过，脚本 rc=0 且 0 产物（静默空跑）。
# 本仓库变体由一次构建自动产出（WiFi 版 + 接续 nowifi 版），故对该用法显式报错退出。
if [[ "$Dev" == *"nowifi"* ]]; then
    echo "错误: Dev 名 '$Dev' 含 nowifi —— 「仅 nowifi」构建路径未实现（旧行为是静默空跑、无产物）。" >&2
    echo "      请用 configs/ 下不带 nowifi 的配置名（如 link_nn6000v2_ppe）；一次构建会自动产出 WiFi + nowifi 双版本。" >&2
    exit 1
fi

# Use environment variables or defaults for repo config
# 上游为官方 immortalwrt/immortalwrt master（apk 体系、内核 6.18.68）；
# ppe-only 实验分支：使用上游自带的 qca_edma + qca_ppe（PPE）路径，不注入 NSS overlay
REPO_URL=${REPO_URL:-https://github.com/immortalwrt/immortalwrt.git}
REPO_BRANCH=${REPO_BRANCH:-master}

BUILD_DIR=${BUILD_DIR:-imm-ppe}
COMMIT_HASH=${COMMIT_HASH:-none}

# 给固件文件添加版本号后缀
# 用法: rename_firmware <目录> [后缀]
# 例: rename_firmware ./firmware _nowifi
rename_firmware() {
    local dir="$1"
    local suffix="${2:-}"
    local ver="${VERSION:-$(date +%y.%m.%d)}"
    [ -d "$dir" ] || return 0
    find "$dir" -maxdepth 1 -type f \( -name "*.bin" -o -name "*.itb" -o -name "*.fip" -o -name "*.ubi" -o -name "*.img.gz" \) | while read -r f; do
        local base=$(basename "$f")
        local name="${base%.*}"
        local ext="${base##*.}"
        # 已有版本号的不重复添加
        if echo "$name" | grep -qE '[0-9]{2}\.[0-9]{2}\.[0-9]{2}'; then
            continue
        fi
        local newname="${name}_${ver}${suffix}.${ext}"
        mv -f "$f" "$dir/$newname"
        echo "Rename: $base -> $newname"
    done
}

remove_uhttpd_dependency() {
    local config_path="$BASE_PATH/../$BUILD_DIR/.config"
    local luci_makefile_path="$BASE_PATH/../$BUILD_DIR/feeds/luci/collections/luci/Makefile"

    if grep -q "CONFIG_PACKAGE_luci-app-quickfile=y" "$config_path"; then
        if [ -f "$luci_makefile_path" ]; then
            # M6: 只删 +luci-light token，不再删整行 —— 旧行为 `/luci-light/d`
            # 会把任何含该串的行（若上游把 DEPENDS 合并成单行则含全部依赖）连带删除。
            sed -i 's/+luci-light//g' "$luci_makefile_path"
            echo "Removed uhttpd (luci-light) dependency token as luci-app-quickfile (nginx) is enabled."
        fi
    fi
}

apply_config() {
    \cp -f "$CONFIG_FILE" "$BASE_PATH/../$BUILD_DIR/.config"
}

fix_netfilter_kmod_clash() {
    local include_netfilter_mk="$BASE_PATH/../$BUILD_DIR/include/netfilter.mk"
    local netfilter_mk="$BASE_PATH/../$BUILD_DIR/package/kernel/linux/modules/netfilter.mk"
    local changed=0

    if [ ! -f "$include_netfilter_mk" ]; then
        echo "Netfilter include file not found: $include_netfilter_mk" >&2
        return 1
    fi

    if [ ! -f "$netfilter_mk" ]; then
        echo "Netfilter makefile not found: $netfilter_mk" >&2
        return 1
    fi

    # 2026-12-28 切 immortalwrt master 后: master 的 include/netfilter.mk 已自带
    # 双 LEGACY 映射（NF_IPT/CONFIG_IP_NF_IPTABLES_LEGACY 与
    # NF_IPT6/CONFIG_IP6_NF_IPTABLES_LEGACY，无条件行、无 ge 6.12 版本后缀），
    # 且 modules/netfilter.mk 的 AddDepends/ipt 已改为 +kmod-ipt-core（无
    # kmod-iptables 旧 DEPENDS 串）→ 只需确认前者在位即可。
    if grep -q 'CONFIG_IP_NF_IPTABLES_LEGACY, $(P_V4)ip_tables' "$include_netfilter_mk" && \
       grep -q 'CONFIG_IP6_NF_IPTABLES_LEGACY, $(P_V6)ip6_tables' "$include_netfilter_mk" && \
       ! grep -q 'DEPENDS:=+!LINUX_6_12:kmod-iptables' "$netfilter_mk"; then
        echo "Netfilter kmod clash 已由上游 master 处理（LEGACY 映射在位），无需 workaround"
        return 0
    fi

    if grep -q '$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT,CONFIG_IP_NF_IPTABLES, $(P_V4)ip_tables),))' "$include_netfilter_mk"; then
        echo "Updating NF_IPT mapping for Linux 6.12/6.18..."
        sed -i 's@$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT,CONFIG_IP_NF_IPTABLES, $(P_V4)ip_tables),))@$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT,CONFIG_IP_NF_IPTABLES, $(P_V4)ip_tables, lt 6.12),))@' "$include_netfilter_mk"
        sed -i '/CONFIG_IP_NF_IPTABLES, $(P_V4)ip_tables, lt 6\.12)/a$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT,CONFIG_IP_NF_IPTABLES_LEGACY, $(P_V4)ip_tables, ge 6.12),))' "$include_netfilter_mk"
        changed=1
    fi

    if grep -q '$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_CORE,CONFIG_IP_NF_IPTABLES, xt_standard ipt_icmp xt_tcp xt_udp xt_comment xt_set xt_SET)))' "$include_netfilter_mk"; then
        echo "Updating IPT_CORE userland mapping for Linux 6.12/6.18..."
        sed -i 's@$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_CORE,CONFIG_IP_NF_IPTABLES, xt_standard ipt_icmp xt_tcp xt_udp xt_comment xt_set xt_SET)))@$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_CORE,CONFIG_IP_NF_IPTABLES, xt_standard ipt_icmp xt_tcp xt_udp xt_comment xt_set xt_SET, lt 6.12)))@' "$include_netfilter_mk"
        sed -i '/CONFIG_IP_NF_IPTABLES, xt_standard ipt_icmp xt_tcp xt_udp xt_comment xt_set xt_SET, lt 6\.12))/a$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_CORE,CONFIG_IP_NF_IPTABLES_LEGACY, xt_standard ipt_icmp xt_tcp xt_udp xt_comment xt_set xt_SET, ge 6.12)))' "$include_netfilter_mk"
        changed=1
    fi

    if grep -q '$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT6,CONFIG_IP6_NF_IPTABLES, $(P_V6)ip6_tables),))' "$include_netfilter_mk"; then
        echo "Updating NF_IPT6 mapping for Linux 6.12/6.18..."
        sed -i 's@$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT6,CONFIG_IP6_NF_IPTABLES, $(P_V6)ip6_tables),))@$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT6,CONFIG_IP6_NF_IPTABLES, $(P_V6)ip6_tables, lt 6.12),))@' "$include_netfilter_mk"
        sed -i '/CONFIG_IP6_NF_IPTABLES, $(P_V6)ip6_tables, lt 6\.12)/a$(eval $(if $(NF_KMOD),$(call nf_add,NF_IPT6,CONFIG_IP6_NF_IPTABLES_LEGACY, $(P_V6)ip6_tables, ge 6.12),))' "$include_netfilter_mk"
        changed=1
    fi

    if grep -q '$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_IPV6,CONFIG_IP6_NF_IPTABLES, ip6t_icmp6)))' "$include_netfilter_mk"; then
        echo "Updating IPT_IPV6 userland mapping for Linux 6.12/6.18..."
        sed -i 's@$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_IPV6,CONFIG_IP6_NF_IPTABLES, ip6t_icmp6)))@$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_IPV6,CONFIG_IP6_NF_IPTABLES, ip6t_icmp6, lt 6.12)))@' "$include_netfilter_mk"
        sed -i '/CONFIG_IP6_NF_IPTABLES, ip6t_icmp6, lt 6\.12))/a$(eval $(if $(NF_KMOD),,$(call nf_add,IPT_IPV6,CONFIG_IP6_NF_IPTABLES_LEGACY, ip6t_icmp6, ge 6.12)))' "$include_netfilter_mk"
        changed=1
    fi

    if grep -q 'DEPENDS:=+!LINUX_6_12:kmod-iptables' "$netfilter_mk"; then
        echo "Applying netfilter kmod clash workaround for Linux 6.12/6.18..."
        sed -i 's/DEPENDS:=+!LINUX_6_12:kmod-iptables/DEPENDS:=+(!(LINUX_6_12||LINUX_6_18)):kmod-iptables/' "$netfilter_mk"
        changed=1
        return 0
    fi

    # M8: 只有实际改动过才算成功 —— 所有模式都不匹配 = 上游又变了，
    # 旧版无条件打印 "applied successfully" 属假成功。
    if [ "$changed" = "1" ]; then
        echo "Netfilter kmod clash workaround applied successfully"
    else
        echo "警告: netfilter workaround 未匹配任何已知模式（上游结构可能已变化），请人工核对 include/netfilter.mk 与 package/kernel/linux/modules/netfilter.mk" >&2
    fi
}

if [[ -d action_build ]]; then
    BUILD_DIR="action_build"
fi

"$BASE_PATH/scripts/update.sh" "$REPO_URL" "$REPO_BRANCH" "$BUILD_DIR" "$COMMIT_HASH"

# 清理 gettext 缓存和构建文件
if [ -d "$BASE_PATH/../$BUILD_DIR/build_dir/hostpkg/gettext-1.0" ]; then
    echo "清理旧的 gettext 构建文件..."
    rm -rf "$BASE_PATH/../$BUILD_DIR/build_dir/hostpkg/gettext-1.0"
    rm -f "$BASE_PATH/../$BUILD_DIR/staging_dir/hostpkg/stamp/.package_*.gettext*"
fi

apply_config
fix_netfilter_kmod_clash
remove_uhttpd_dependency

# Modify kernel size to 12MB for ipq60xx devices
# modify_kernel_size() {
#     local ipq60xx_mk_path="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/image/ipq60xx.mk"
    
#     if [ -f "$ipq60xx_mk_path" ]; then
#         # Change KERNEL_SIZE from 6144k to 12288k for link_nn6000 devices
#         sed -i '/link_nn6000-common/,/endef/{s/KERNEL_SIZE := 6144k/KERNEL_SIZE := 12288k/g}' "$ipq60xx_mk_path"
#         echo "Updated KERNEL_SIZE to 12288k (12MB) for link_nn6000 devices"
#     fi
# }

# 适配imwrt官方
modify_kernel_size() {
    local ipq60xx_mk_path="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/image/ipq60xx.mk"
    
    if [ -f "$ipq60xx_mk_path" ]; then
        # 更灵活的正则，处理 endef 前可能有空格的情况
        sed -i '/define Device\/link_nn6000-v[12]/,/^[[:space:]]*endef[[:space:]]*$/{s/KERNEL_SIZE := 6144k/KERNEL_SIZE := 12288k/}' "$ipq60xx_mk_path"
        
        # 验证修改是否成功
        if grep -q "link_nn6000-v[12]" "$ipq60xx_mk_path" && grep -q "KERNEL_SIZE := 12288k" "$ipq60xx_mk_path"; then
            echo "✓ Updated KERNEL_SIZE to 12288k (12MB) for link_nn6000 devices"
        else
            echo "✗ Warning: KERNEL_SIZE update may have failed, please verify manually"
        fi
    else
        echo "✗ Error: ipq60xx.mk not found at $ipq60xx_mk_path"
        return 1
    fi
}

modify_kernel_size

# 仅保留 link_nn6000-v2，禁用 VIKINGYFY 其余 ipq60xx 设备的 DTB/镜像编译
# 背景: 本 .config 仅显式声明 link_nn6000-v2=y，未对 VIKINGYFY 其余 31 个
#       ipq60xx 设备写 =n。实际构建中观察到 glinet_gl-ax1800 的 DTS 被编译，
#       且 VIKINGYFY main 近期与 upstream/master 合并后 ipq60xx.mk/多个 dts
#       存在冲突（见 VIKINGYFY main 最新 merge commit），其 dts include 链
#       解析失败导致 dtc phandle_references 报错。
#       为避免依赖上游合并状态，这里显式裁剪：只保留 link_nn6000-v2，
#       其余设备无论因何被 defconfig 选中一律置 n（自愈式，上游新增设备也安全）。
# 注意: make defconfig 后必须再调用一次（defconfig 会补齐缺失符号默认值）。
restrict_to_link_nn6000() {
    local device_line
    # 1. 将所有 ipq60xx 设备的 DEVICE_*=y 行全部置 n（含 link_nn6000-v1/v2）
    grep -E '^CONFIG_TARGET_DEVICE_qualcommax_ipq60xx_DEVICE_.+=y$' .config | while IFS= read -r device_line; do
        sed -i "s|^${device_line%=y}=y$|${device_line%=y}=n|" .config
    done
    # 2. 把 link_nn6000-v2 恢复为 y
    sed -i 's/^CONFIG_TARGET_DEVICE_qualcommax_ipq60xx_DEVICE_link_nn6000-v2=n$/CONFIG_TARGET_DEVICE_qualcommax_ipq60xx_DEVICE_link_nn6000-v2=y/' .config
}

cd "$BASE_PATH/../$BUILD_DIR"
make defconfig
restrict_to_link_nn6000
make defconfig

# defconfig 后置校验：确认 .config 里「必须由 .config 显式开启」的关键符号真的生效。
# 背景: 上游曾用 Config.in 的 default 隐式开启 OPENSSL_KTLS，2026-10 改成无 default 裸 bool，
#       system.sh 的 sed workaround 因此静默失效（已删除）。这里做兜底告警，避免再次静默降级。
for sym in CONFIG_OPENSSL_KTLS CONFIG_PACKAGE_kmod-nft-offload CONFIG_PACKAGE_kmod-tcp-bbr; do
    if ! grep -q "^${sym}=y$" .config; then
        echo "警告: ${sym} 在 defconfig 后未生效（上游符号改名/移除 或 .config 缺项），相关功能会静默降级" >&2
    fi
done

# PPE/EDMA 内核符号（本 ppe-only 线的核心能力）不在 .config，直接核对源树
# target/linux/qualcommax/ipq60xx/config-default（上游若改成 not set，硬件卸载
# 会静默消失 —— 运行时由 healthcheck H2 兜底）。
qca_default_cfg="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/ipq60xx/config-default"
if [ -f "$qca_default_cfg" ]; then
    for sym in CONFIG_QCOM_EDMA CONFIG_QCOM_80211AX_PPE; do
        if ! grep -q "^${sym}=y$" "$qca_default_cfg"; then
            echo "警告: ${sym} 未在 ipq60xx/config-default 启用（上游内核配置已变），PPE/EDMA 硬件卸载可能静默失效" >&2
        fi
    done
else
    echo "警告: 未找到 $qca_default_cfg，无法核对 PPE/EDMA 内核符号" >&2
fi

# 构建指纹（R3, 2027-01-02）: 写入 rootfs /etc/nn6000v2-buildinfo，刷机后用
# healthcheck.sh H5 可核对镜像来自哪个上游 commit / 哪个 config 哈希。
# 必须在第一次 make 之前写（base-files 包只在首次安装时打包进 rootfs）；WiFi 与
# nowifi 两变体共用同一份指纹（变体仍按 /rom 内容判定，见体检 H5）。
write_buildinfo() {
    local info_file="$BASE_PATH/../$BUILD_DIR/package/base-files/files/etc/nn6000v2-buildinfo"
    local up_commit config_sha
    up_commit=$(git -C "$BASE_PATH/../$BUILD_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
    # CONFIG_SHA256 = configs/$Dev.config 源文件哈希（defconfig 前的输入）
    config_sha=$(sha256sum "$CONFIG_FILE" 2>/dev/null | awk '{print $1}')
    mkdir -p "$(dirname "$info_file")"
    cat > "$info_file" <<EOF
# nn6000v2 构建指纹（build.sh 生成，勿手改；刷机后供 healthcheck.sh H5 核对）
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
DEVICE_MODEL=$Dev
TARGET_PLATFORM=qualcommax/ipq60xx
UPSTREAM_REPO=$REPO_URL
UPSTREAM_BRANCH=$REPO_BRANCH
UPSTREAM_COMMIT=$up_commit
CONFIG_NAME=$Dev.config
CONFIG_SHA256=${config_sha:-unknown}
EOF
    echo "已写入构建指纹: $info_file (upstream=${up_commit:0:12} config_sha=${config_sha:0:12})"
}
write_buildinfo

if [[ $Build_Mod == "debug" ]]; then
    exit 0
fi

TARGET_DIR="$BASE_PATH/../$BUILD_DIR/bin/targets"
if [[ -d $TARGET_DIR && "$Dev" != *"nowifi"* ]]; then
    find "$TARGET_DIR" -type f \( -name "*.bin" -o -name "*.manifest" -o -name "*efi.img.gz" -o -name "*.itb" -o -name "*.fip" -o -name "*.ubi" -o -name "*rootfs.tar.gz" \) -exec rm -f {} +
fi

if [[ "$Dev" != *"nowifi"* ]]; then
    make download -j$(($(nproc) * 2))
    make -j$(($(nproc) + 1)) || make -j1 V=s
fi

# 2026-12-16: 移除两台变体之间的整树 `make clean`（原 CI 专用块）。
#   依据: nowifi 版与 WiFi 版的差异只有 kmod-ath* / wpad-mesh-openssl 的取舍
#   （见下方 nowifi 段），其余包完全相同；整树 clean 让第二遍从零重编。
#   ⚠ 时间收益为推断（未单独计时）: 需对比一次 CI 运行的前后耗时确认。
#   回归判据（必须核）: nowifi 产物的 /rom 无 usr/sbin/wpad*、usr/sbin/hostapd*，
#   且无 lib/firmware/ath11k/（即体检 H5 的变体判据）；.manifest 中不得出现
#   wpad/hostapd/ath11k 包。若出现残留，把本段恢复为:
#       if [[ -d action_build ]]; then make clean; fi
#   再做一次"只清受影响包"的定点清理:
#       make package/kernel/mac80211/clean package/network/services/hostapd/clean
# 人为强制整树重编时用环境变量 FULL_CLEAN=1。
if [[ "${FULL_CLEAN:-0}" = "1" && -d action_build ]]; then
    echo "FULL_CLEAN=1: 执行 make clean（两变体之间整树清理）"
    make clean
fi

# 如果是正常版本编译，完成后自动编译无 WiFi 版本
if [[ "$Dev" != *"nowifi"* ]]; then
    echo ""
    echo "=============================================="
    echo "  版本编译完成！"
    echo "  开始编译无 WiFi 版本..."
    echo "=============================================="
    echo ""
    
    # 先复制带 WiFi 版本到最终目录
    FIRMWARE_DIR="$BASE_PATH/../firmware"
    \rm -rf "$FIRMWARE_DIR"
    mkdir -p "$FIRMWARE_DIR"
    find "$TARGET_DIR" -type f \( -name "*.bin" -o -name "*.manifest" -o -name "*efi.img.gz" -o -name "*.itb" -o -name "*.fip" -o -name "*.ubi" -o -name "*rootfs.tar.gz" \) -exec cp -f {} "$FIRMWARE_DIR/" \;
    
    # 给 WiFi 版固件加版本号后缀
    rename_firmware "$FIRMWARE_DIR"
    
    # 生成 nowifi 版本的 .config（通过管道生成，不修改源配置，避免中途失败污染源文件）
    cd "$BASE_PATH/../$BUILD_DIR"
    
    echo "应用配置..."
    sed -e 's/^CONFIG_PACKAGE_kmod-ath=y$/CONFIG_PACKAGE_kmod-ath=n/' \
        -e 's/^CONFIG_PACKAGE_kmod-ath11k=y$/CONFIG_PACKAGE_kmod-ath11k=n/' \
        -e 's/^CONFIG_PACKAGE_kmod-ath11k-ahb=y$/CONFIG_PACKAGE_kmod-ath11k-ahb=n/' \
        -e 's/^CONFIG_PACKAGE_kmod-ath11k-pci=y$/CONFIG_PACKAGE_kmod-ath11k-pci=n/' \
        -e 's/^CONFIG_PACKAGE_ath11k-firmware-ipq6018=y$/CONFIG_PACKAGE_ath11k-firmware-ipq6018=n/' \
        -e 's/^CONFIG_PACKAGE_ath11k-firmware-ipq6018-ddwrt=y$/CONFIG_PACKAGE_ath11k-firmware-ipq6018-ddwrt=n/' \
        -e 's/^CONFIG_PACKAGE_ath11k-firmware-qcn9074=y$/CONFIG_PACKAGE_ath11k-firmware-qcn9074=n/' \
        -e 's/^CONFIG_PACKAGE_ath11k-firmware-qcn9074-ddwrt=y$/CONFIG_PACKAGE_ath11k-firmware-qcn9074-ddwrt=n/' \
        -e 's|^CONFIG_TARGET_DEVICE_PACKAGES_qualcommax_ipq60xx_DEVICE_link_nn6000-v2=.*|CONFIG_TARGET_DEVICE_PACKAGES_qualcommax_ipq60xx_DEVICE_link_nn6000-v2=""|' \
        "$CONFIG_FILE" > .config

    # 上面最后一行: 板级 BDF 的 .config 侧路径 = DEVICE_EXTRA_PACKAGES
    # （image.mk:571 读 CONFIG_TARGET_DEVICE_PACKAGES_* 字符串）。
    # 注意: 这只是**两条路径之一** —— 主源头是 ipq60xx.mk 的 DEVICE_PACKAGES
    # （元数据, image.mk:591-595 merge_packages 直装 rootfs, 不看 CONFIG_PACKAGE_），
    # 见下方 ipq60xx.mk 手术。2026-10-22 首轮实测教训: 只置空本字符串，
    # board-2.bin 仍在镜像（当时注释误称"置空即除"，已修正）。
    # BDF 只供 ath11k 带 WiFi 时加载，nowifi 无驱动 → 纯死重，两条路径都要断。

    # 关键: wpad-openssl / kmod-ath11k* 位于 qualcommax/Makefile 的
    # DEFAULT_PACKAGES（第 14-16 行），而 DEFAULT_PACKAGES 优先级高于 .config
    # 的 =n —— 只改 .config 无法真正移除。必须从 target Makefile 直接删除，
    # nowifi 才能不含 WiFi 组件（否则 wpad 会拉起 hostapd/wpa_supplicant 空转、
    # ath11k 空包占 rootfs 空间）。
    # 仅影响本次 nowifi 构建（WiFi 版此前已构建完成）。
    qca_mk="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/Makefile"
    if [ -f "$qca_mk" ]; then
        # M7: 备份 Makefile 并注册 EXIT trap —— nowifi 的 sed 是对共享源码树的
        # 持久修改，若构建中断或本地目录复用，下次 WiFi 版构建会拿到被改过的
        # DEFAULT_PACKAGES（静默丢失 wpad/ath11k）。构建结束/中断均恢复原文件。
        cp -f "$qca_mk" "$qca_mk.nowifi.bak"
        trap 'if [ -f "$qca_mk.nowifi.bak" ]; then mv -f "$qca_mk.nowifi.bak" "$qca_mk"; fi' EXIT
        # 注意: 名称必须是 wpad-mesh-openssl —— system.sh 的 fix_mk_def_depends
        # 已把默认的 wpad-openssl 替换成 wpad-mesh-openssl（真机包名证实），
        # 只写 wpad-openssl 不会匹配，nowifi 仍会带上 wpad。
        sed -i 's/\bwpad-mesh-openssl\b//g; s/\bwpad-openssl\b//g; s/\bkmod-ath11k-ahb\b//g; s/\bkmod-ath11k-pci\b//g; s/\bkmod-ath11k\b//g' "$qca_mk"
        echo "✓ nowifi: 已从 DEFAULT_PACKAGES 移除 wpad-mesh-openssl / kmod-ath11k*"
    fi

    # 2026-12-28 切 immortalwrt master 增补: master 的 ipq60xx/target.mk 有
    #   DEFAULT_PACKAGES += ath11k-firmware-ipq6018（本 ppe-only 分支用上游默认名），
    #   同为 DEFAULT_PACKAGES 优先级高于 .config =n，不删则 nowifi 仍带
    #   ath11k 固件（lib/firmware/ath11k/，体检 H5 变体判据失败）。同款备份 + EXIT trap。
    tgt_mk="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/ipq60xx/target.mk"
    if [ -f "$tgt_mk" ]; then
        cp -f "$tgt_mk" "$tgt_mk.nowifi.bak"
        trap 'if [ -f "$qca_mk.nowifi.bak" ]; then mv -f "$qca_mk.nowifi.bak" "$qca_mk"; fi; if [ -f "$img_mk.nowifi.bak" ]; then mv -f "$img_mk.nowifi.bak" "$img_mk"; fi; if [ -f "$tgt_mk.nowifi.bak" ]; then mv -f "$tgt_mk.nowifi.bak" "$tgt_mk"; fi' EXIT
        sed -i 's/ath11k-firmware-ipq6018-ddwrt//g; s/ath11k-firmware-ipq6018//g' "$tgt_mk"
        echo "✓ nowifi: 已从 ipq60xx/target.mk DEFAULT_PACKAGES 移除 ath11k-firmware-ipq6018(-ddwrt)"
    fi

    # 板级 BDF 主源头手术（2026-10-22 源码实证 + 首轮实测失败后的修正）:
    #   per-device rootfs 包集 = DEVICE_PACKAGES（本文件元数据）+ DEVICE_EXTRA_PACKAGES
    #   （.config 字符串, 上方 sed 已断），在 image.mk:591-595 merge_packages 合并后
    #   直装 rootfs，**不看 CONFIG_PACKAGE_*** → 只改 .config 无法移除。
    #   故与 qca_mk 同款: 备份 + EXIT trap，仅影响本次 nowifi 构建（WiFi 版已先完成）。
    img_mk="$BASE_PATH/../$BUILD_DIR/target/linux/qualcommax/image/ipq60xx.mk"
    if [ -f "$img_mk" ]; then
        cp -f "$img_mk" "$img_mk.nowifi.bak"
        trap 'if [ -f "$qca_mk.nowifi.bak" ]; then mv -f "$qca_mk.nowifi.bak" "$qca_mk"; fi; if [ -f "$img_mk.nowifi.bak" ]; then mv -f "$img_mk.nowifi.bak" "$img_mk"; fi; if [ -f "$tgt_mk.nowifi.bak" ]; then mv -f "$tgt_mk.nowifi.bak" "$tgt_mk"; fi' EXIT
        # 只动 DEVICE_PACKAGES 行（ipq60xx.mk:156 v1/v2 公共块），误伤面最小
        sed -i '/DEVICE_PACKAGES/ s/\bipq-wifi-link_nn6000\b//g' "$img_mk"
        echo "✓ nowifi: 已从 ipq60xx.mk DEVICE_PACKAGES 移除 ipq-wifi-link_nn6000"
    fi

    make defconfig
    restrict_to_link_nn6000
    make defconfig
    # 自检（失败路径已验: 注入 ipq-wifi 值必须告警）: 最终 .config 若仍含 ipq-wifi ——
    # sed 符号名失配（上游改名）或 Kconfig 把 DEVICE_PACKAGES 默认值回填，BDF 会再次进镜像。
    if grep -q '^CONFIG_TARGET_DEVICE_PACKAGES_qualcommax_ipq60xx_DEVICE_link_nn6000-v2=".*ipq-wifi' .config; then
        echo "⚠ nowifi: DEVICE_PACKAGES 仍含 ipq-wifi，BDF(board-2.bin) 将进入镜像（核对 build.sh 的 sed 符号名）" >&2
    fi
    if grep -qE '^CONFIG_PACKAGE_(kmod-ath11k(-ahb|-pci)?|ath11k-firmware-[a-z0-9-]+|wpad(-[a-z]+)?)=y$' .config; then
        echo "⚠ nowifi: defconfig 后 .config 仍含 WiFi 包（DEFAULT_PACKAGES 手术未生效/上游改名）:" >&2
        grep -E '^CONFIG_PACKAGE_(kmod-ath11k(-ahb|-pci)?|ath11k-firmware-[a-z0-9-]+|wpad(-[a-z]+)?)=y$' .config >&2
    fi

    echo "编译无 WiFi 版本..."
    make -j$(($(nproc) + 1)) || make -j1 V=s

    # 产物级真值自检（检查类, 失败路径已演示: 含 ipq-wifi 的 manifest 必告警）:
    #   manifest = 镜像实际装包清单；两变体版本串相同(C4.1) → TARGET_DIR 内
    #   同名 manifest 此刻已被 nowifi 构建覆盖。含 ipq-wifi = 手术失败或上游改名。
    #   2026-12-29 修正: 只查设备 manifest（immortalwrt-*.manifest）——原先 -name '*.manifest'
    #   会连 packages/Packages.manifest（apk 包索引，含历史构建的 ipq-wifi-link_nn6000 包名）
    #   一起 grep，run 52439874498 实测误报 ⚠（设备 manifest 实际正文无 ipq-wifi）。
    if find "$TARGET_DIR" -name 'immortalwrt-*.manifest' -exec grep -l 'ipq-wifi' {} \; 2>/dev/null | grep -q .; then
        echo "⚠ nowifi: manifest 仍含 ipq-wifi —— BDF(board-2.bin) 已入镜像（核对 ipq60xx.mk 手术/上游改名）" >&2
    fi
    # 2026-12-28 新增: nowifi 的 manifest 不得含 ath11k-firmware / wpad / hostapd
    # （对应体检 H5 变体判据: /rom 无 usr/sbin/wpad*、hostapd*，无 lib/firmware/ath11k/）
    if find "$TARGET_DIR" -name 'immortalwrt-*.manifest' -exec grep -lE '^(ath11k-firmware|wpad|hostapd)' {} \; 2>/dev/null | grep -q .; then
        echo "⚠ nowifi: manifest 仍含 ath11k-firmware/wpad/hostapd —— WiFi 组件已入镜像（核对 target.mk/qualcommax Makefile 手术）" >&2
    fi

    # M7: nowifi 编译完成，立即恢复共享源文件原状并解除 trap（三文件各自独立判断）
    if [ -f "$qca_mk.nowifi.bak" ]; then
        mv -f "$qca_mk.nowifi.bak" "$qca_mk"
        echo "✓ 已恢复 qualcommax/Makefile 原状（nowifi 后处理不再残留）"
    fi
    if [ -f "$img_mk.nowifi.bak" ]; then
        mv -f "$img_mk.nowifi.bak" "$img_mk"
        echo "✓ 已恢复 ipq60xx.mk 原状（nowifi 后处理不再残留）"
    fi
    if [ -f "$tgt_mk.nowifi.bak" ]; then
        mv -f "$tgt_mk.nowifi.bak" "$tgt_mk"
        echo "✓ 已恢复 ipq60xx/target.mk 原状（nowifi 后处理不再残留）"
    fi
    trap - EXIT

    echo "复制固件..."
    find "$TARGET_DIR" -type f \( -name "*.bin" -o -name "*.manifest" -o -name "*efi.img.gz" -o -name "*.itb" -o -name "*.fip" -o -name "*.ubi" -o -name "*rootfs.tar.gz" \) | while read -r file; do
        filename=$(basename "$file")
        new_filename=$(echo "$filename" | sed 's/\.\([^.]*\)$/_nowifi.\1/')
        echo "Copying: $filename -> $new_filename"
        cp -f "$file" "$FIRMWARE_DIR/$new_filename"
    done
    
    # 给 nowifi 版固件加版本号后缀
    rename_firmware "$FIRMWARE_DIR" ""
    
    echo ""
    echo "=============================================="
    echo "  双版本已编译完成！"
    echo "  输出目录：$FIRMWARE_DIR"
    echo "=============================================="
    echo ""
    
    if [[ -d action_build ]]; then
        make clean
    fi
    
    exit 0
fi
