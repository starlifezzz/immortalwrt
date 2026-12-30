#!/bin/sh
######################################################################
# vim: set ft=sh
# overlay-backup.sh - sysupgrade 配置备份 + /overlay/upper 整盘归档
#
# 背景: 2026-12-30 test 分支「方案1」移除了 iStoreX/quickstart 全家桶，
#   备份不再依赖 iStore 的 /usr/libexec/istore/backup；改用:
#     - 原生 `sysupgrade -b` 配置档（仅 sysupgrade.conf + keep.d 白名单）
#     - 本脚本归档整个 /overlay/upper（含运行期安装的包、/etc 改动、/usr 覆盖）
#
# 目标目录必须位于已挂载的非 rootfs/overlay 分区（默认 /mnt/data_sda2/backup），
# 避免把大归档写进 overlay 自身（递归 / 写满）。
#
# 用法:
#   overlay-backup.sh [-d DIR] [-k N] [-c]
#     -d DIR  备份输出目录（默认 /mnt/data_sda2/backup）
#     -k N    每种归档保留最近 N 份（默认 5；旧备份自动清理）
#     -c      仅生成 sysupgrade -b 配置档（不归档 /overlay/upper）
#     -h      显示帮助
#
# 恢复（文档，不自动执行）:
#   配置档: sysupgrade -r <sysupgrade-config_xxx.tar.gz>   （或 LuCI 备份/升级→恢复）
#   overlay: tar -C / -xzf <overlay-upper_xxx.tar.gz> && reboot
#   注: 恢复 overlay 会整体覆盖当前 overlay 内容，恢复前请先备份当前状态。
######################################################################

DIR_DEFAULT="/mnt/data_sda2/backup"
KEEP_DEFAULT=5
BACKUP_DIR="$DIR_DEFAULT"
KEEP="$KEEP_DEFAULT"
CONFIG_ONLY=0

usage() {
    cat <<'EOF'
用法: overlay-backup.sh [-d DIR] [-k N] [-c]
  -d DIR  备份输出目录（默认 /mnt/data_sda2/backup，须位于已挂载数据分区）
  -k N    每种归档保留最近 N 份（默认 5）
  -c      仅生成 sysupgrade -b 配置档（不归档 /overlay/upper）
  -h      显示本帮助
恢复:
  配置档: sysupgrade -r sysupgrade-config_<ts>.tar.gz
  overlay: tar -C / -xzf overlay-upper_<ts>.tar.gz && reboot
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -d) BACKUP_DIR="$2"; shift ;;
        -k) KEEP="$2"; shift ;;
        -c) CONFIG_ONLY=1 ;;
        -h|--help) usage ;;
        *) echo "错误: 未知参数 $1（-h 查看用法）" >&2; exit 2 ;;
    esac
    shift
done

case "$KEEP" in
    ''|*[!0-9]*) echo "错误: -k 需为正整数" >&2; exit 2 ;;
esac
if [ "$KEEP" -lt 1 ] 2>/dev/null; then
    echo "错误: -k 需 >= 1" >&2; exit 2
fi

# 先定位最近的存在父目录并校验挂载点，再 mkdir（避免被拒绝时在 overlay 上留下空目录）
probe="$BACKUP_DIR"
while [ ! -d "$probe" ] && [ "$probe" != "/" ] && [ -n "$probe" ]; do
    probe=$(dirname "$probe")
done
mnt=$(df -P "$probe" 2>/dev/null | awk 'NR==2{print $6}')
if [ -z "$mnt" ]; then
    echo "错误: 无法确定 $BACKUP_DIR 的挂载点（df 失败）" >&2; exit 1
fi
case "$mnt" in
    /|/overlay|/rom)
        echo "错误: $BACKUP_DIR 位于 $mnt（rootfs/overlay），拒绝备份；请挂载数据盘后用 -d /mnt/data_sda2/backup" >&2
        exit 1
        ;;
esac
mkdir -p "$BACKUP_DIR" 2>/dev/null || {
    echo "错误: 无法创建备份目录 $BACKUP_DIR" >&2; exit 1
}

if [ "$CONFIG_ONLY" != "1" ] && [ ! -d /overlay/upper ]; then
    echo "错误: /overlay/upper 不存在（当前非 squashfs+overlay 运行态？）" >&2
    exit 1
fi

ts=$(date +%Y%m%d-%H%M%S)
n=0

if [ "$CONFIG_ONLY" != "1" ]; then
    out="$BACKUP_DIR/overlay-upper_${ts}.tar.gz"
    echo "归档 /overlay/upper -> $out ..."
    if ! tar -C / -czf "$out" overlay/upper; then
        rm -f "$out"
        echo "错误: tar 归档 /overlay/upper 失败" >&2
        exit 1
    fi
    n=$((n + 1))
fi

if command -v sysupgrade >/dev/null 2>&1; then
    out="$BACKUP_DIR/sysupgrade-config_${ts}.tar.gz"
    if sysupgrade -b "$out"; then
        n=$((n + 1))
    else
        rm -f "$out"
        echo "警告: sysupgrade -b 失败（跳过配置档）" >&2
    fi
else
    echo "警告: 未找到 sysupgrade，跳过配置档" >&2
fi

if [ "$n" -eq 0 ]; then
    echo "错误: 未生成任何备份" >&2
    exit 1
fi

# 按同名模式保留最近 $KEEP 份（ls -1t：新 → 旧）
prune() {
    pat="$1"; i=0
    for f in $(ls -1t "$BACKUP_DIR"/$pat 2>/dev/null); do
        i=$((i + 1))
        if [ "$i" -gt "$KEEP" ]; then
            rm -f "$f" && echo "清理旧备份: $f"
        fi
    done
}
prune 'overlay-upper_*.tar.gz'
prune 'sysupgrade-config_*.tar.gz'

ls -lh "$BACKUP_DIR"/*_"$ts".tar.gz 2>/dev/null
echo "备份完成（每类保留最近 $KEEP 份）: $BACKUP_DIR"
