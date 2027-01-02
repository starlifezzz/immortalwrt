#!/usr/bin/env bash
set -e
set -o errexit
set -o errtrace

error_handler() {
    echo "Error occurred in script at line: ${BASH_LINENO[0]}, command: '${BASH_COMMAND}'"
}

trap 'error_handler' ERR

REPO_URL=$1
REPO_BRANCH=$2
BUILD_DIR=$3
COMMIT_HASH=$4

# Convert BUILD_DIR to absolute path
if [[ "$BUILD_DIR" != /* ]]; then
    BUILD_DIR="$(pwd)/$BUILD_DIR"
fi

FEEDS_CONF="feeds.conf.default"
GOLANG_REPO="https://github.com/sbwml/packages_lang_golang"
GOLANG_BRANCH="27.x"
THEME_SET="argon"
LAN_ADDR="10.0.0.1"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
BASE_PATH=${BASE_PATH:-$(dirname "$SCRIPT_DIR")}

source "$SCRIPT_DIR/general.sh"
source "$SCRIPT_DIR/feeds.sh"
source "$SCRIPT_DIR/packages.sh"
source "$SCRIPT_DIR/system.sh"


main() {
    clone_repo
    clean_up
    reset_feeds_conf
    # ppe-only 实验分支：不应用任何 NSS overlay / 设备层 dts 覆盖，直接使用
    # 上游 immortalwrt/immortalwrt master 自带的 qca_edma + qca_ppe 驱动与
    # ipq6000-link.dtsi / ipq6000-nn6000-v2.dts（&swport1..5 + &edma + &switch PPE）
    fix_libffi_missing
    update_feeds
    fix_miniupnpd_patches
    quiet_miniupnpd_warning
    update_golang
    clone_quickfile
    fix_quickfile_rust
    clone_lucky
    install_extra_feed_deps
    clone_easytier
    clone_luci_tailscale
    install_feeds
    # 2027-01-02 清理(C3): fix_smartdns_makefile / install_pbr_isp / fix_pbr_ip_forward 已删除
    #   —— smartdns 与 pbr 在 .config 均为 =n（零使用件），对应函数与 patches/pbr.user.isp 一并移除
    remove_tweaked_packages
    dedupe_feed_packages
    fix_default_set
    fix_mk_def_depends
    fix_uwsgi_start_priority
    update_default_lan_addr
    update_affinity_script
    install_luci_rpcd_fix
    # 2026-12-30 方案1：移除 install_istorex_fixes（iStoreX/quickstart 全家桶已裁掉），
    # 改为安装 overlay 备份小脚本
    install_overlay_backup
    # 2026-12-28 切 immortalwrt master 后以下三项不再需要（master 已含）:
    #   openssl 3.5.10 / dropbear 2026.95 / dnsmasq 安全补丁（上游已在主仓库）
    #   内核已为 6.18.68（ppe-only 分支已删除旧 patches/kernel 素材及升级/补丁函数）
    # 2027-01-02 清理(C1): 未调用的 install_upstream_security_fixes / restore_rust_feed
    #   函数与 patches/upstream/ 素材一并删除（死代码 + 死素材）
    fix_nn6000_gpio_conflict
    install_tuning_scripts
    install_overlay_shadow
    install_emmc_health
    update_dnsmasq_conf
    change_cpuusage
    set_custom_task
    add_backup_info_to_sysupgrade
    remove_attendedsysupgrade
    fix_rust_compile_error
    fix_kconfig_recursive_dependency
    set_nginx_default_config
    update_nginx_ubus_module
    update_uwsgi_limit_as
}

main "$@"
