#!/bin/sh
######################################################################
# healthcheck.sh - Link_NN6000V2 固件层体检（H1-H6）
#
# 用法（本机执行，管道送进设备）:
#   ssh -i ~/.ssh/id_ed25519 -p 223 root@10.0.0.1 'sh -s' \
#       < nn6000v2/scripts/healthcheck.sh
#
# 退出码: 0=无 FAIL；1=存在 FAIL（便于脚本化/监控）
#         WARN 不影响退出码，但会在汇总行计数
#
# 目标为 busybox ash（无 find -newermt / ls --time-style / netstat -i /
# cat -A / pgrep -c / ps -o / ps -a / stat / od），本脚本已规避这些坑。
#
# 路径与判据可用环境变量覆盖（自测 / 失败路径演示用）:
#   APK_DB APK_WORLD APK_CACHE PPE_OFFLOAD PPE_DRV_DIR FOS ROM EMMC_CNT
#   PSTORE HWCLK DATA_MNT DATA_DEV DMESG_CMD AUDIT_CMD X_MAX
#   OVL_WARN(85) OVL_FAIL(95) IDX_MAX_AGE(30)
#   EXPECT_REV EXPECT_FILE EXPECT_SHA256
#   BUILDINFO(/etc/nn6000v2-buildinfo) EXPECT_CONFIG_SHA256 EXPECT_COMMIT   # H5 构建指纹
#   IRQ_FILE(/proc/interrupts) STAT_FILE(/proc/stat) IRQ_SECS(1)   # H2b 中断倾斜
#   e.g. APK_WORLD=/etc/hostname sh healthcheck.sh   # 人为制造 db!=world → 必须 FAIL 且 rc=1
#        DMESG_CMD='echo EXT4-fs (sda1): recovery complete' sh healthcheck.sh  # 伪造非正常关机签名
#        IRQ_FILE=/tmp/fake_irq STAT_FILE=/tmp/fake_stat sh healthcheck.sh   # H2b 失败路径演示
#        PPE_OFFLOAD=/etc/hostname sh healthcheck.sh   # H2 失败路径演示（缺 PPE 计数 → FAIL）
#        AUDIT_CMD="printf 'X usr/lib/foo\n'" sh healthcheck.sh  # H1b 失败路径演示
#        EXPECT_CONFIG_SHA256=deadbeef BUILDINFO=/etc/hostname sh healthcheck.sh  # H5 buildinfo 失败路径演示
######################################################################

APK_DB=${APK_DB:-/lib/apk/db/installed}
APK_WORLD=${APK_WORLD:-/etc/apk/world}
APK_CACHE=${APK_CACHE:-/var/cache/apk}
AUDIT_CMD=${AUDIT_CMD:-"apk audit --system"}
X_MAX=${X_MAX:-0}
# PPE-only 固件（上游 qca_edma + qca_ppe，无 NSS/ECM）
PPE_OFFLOAD=${PPE_OFFLOAD:-/sys/kernel/debug/3a000000.ppe/offload}
PPE_DRV_DIR=${PPE_DRV_DIR:-/sys/bus/platform/drivers}
FOS=${FOS:-/etc/init.d/fix_overlay_shadow}
ROM=${ROM:-/rom}
EMMC_CNT=${EMMC_CNT:-/etc/emmc_health.count}
PSTORE=${PSTORE:-/sys/fs/pstore}
HWCLK=${HWCLK:-/sys/kernel/debug/clk/clk_summary}
DATA_MNT=${DATA_MNT:-/mnt/data_sda2}
DATA_DEV=${DATA_DEV:-/dev/sda2}
DMESG_CMD=${DMESG_CMD:-dmesg}

OVL_WARN=${OVL_WARN:-85}
OVL_FAIL=${OVL_FAIL:-95}
IDX_MAX_AGE=${IDX_MAX_AGE:-30}

EXPECT_REV=${EXPECT_REV:-}
EXPECT_FILE=${EXPECT_FILE:-}
EXPECT_SHA256=${EXPECT_SHA256:-}
BUILDINFO=${BUILDINFO:-/etc/nn6000v2-buildinfo}
EXPECT_CONFIG_SHA256=${EXPECT_CONFIG_SHA256:-}
EXPECT_COMMIT=${EXPECT_COMMIT:-}

FAIL=0
WARN=0

# dmesg 统一入口：默认 applet，可用 DMESG_CMD 覆盖（失败路径演示）
dmesg_read() { sh -c "$DMESG_CMD" 2>/dev/null; }

# dmesg 可读性前置探测：不可读时相关检查必须 FAIL，不得用"0 命中"冒充通过（fail-safe）
DMESG_OK=1
dmesg_read >/dev/null 2>&1 || DMESG_OK=0
ok()   { echo "  [OK]   $*"; }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL + 1)); }
warn() { echo "  [WARN] $*"; WARN=$((WARN + 1)); }
info() { echo "  [info] $*"; }

echo "===== 0. 环境 ====="
info "uptime:  $(cut -d' ' -f1 /proc/uptime)s"
info "loadavg: $(cut -d' ' -f1-3 /proc/loadavg)"
info "kernel:  $(uname -r)"
info "mem:     $(awk '/MemTotal/{printf "%.0f MB", $2/1024}' /proc/meminfo) (swap $(awk '/SwapTotal/{printf "%.0f MB", $2/1024}' /proc/meminfo))"

echo "===== H1 apk db/world 一致性 ====="
# 行数用 awk NR：world 缺尾换行时 wc -l 会少算 1（P12）
if [ ! -r "$APK_WORLD" ]; then
    bad "$APK_WORLD 不可读"
    wn=""
else
    wn=$(awk 'END{print NR}' "$APK_WORLD" 2>/dev/null)
fi
dbn=$(grep -c '^P:' "$APK_DB" 2>/dev/null)
info "db(P:)=$dbn  world=$wn"
if [ -n "$dbn" ] && [ -n "$wn" ] && [ "$dbn" = "$wn" ]; then
    ok "db==world ($dbn)"
else
    bad "db($dbn) != world($wn)"
fi
apk add --simulate luci >/dev/null 2>&1
[ $? -eq 0 ] && ok "apk add --simulate luci rc=0" || bad "apk add --simulate luci rc!=0"
apk fix --simulate >/dev/null 2>&1
[ $? -eq 0 ] && ok "apk fix --simulate rc=0" || bad "apk fix --simulate rc!=0"

# 仓库索引可解析性：模拟安装一个"未安装"的包（已安装包会短路过索引，P6）
# 2026-12-16: 无索引缓存时 apk 不会自动拉索引，`apk add --simulate` 必 rc=1
#   （设备实测: 空 /var/cache/apk + 未跑 apk update → 本项 FAIL 误报；
#    apk update 后同一命令 rc=0）。故先判缓存是否存在，无缓存直接跳过，
#    由下方"无本地 APKINDEX 缓存"的 WARN 提示先 apk update。
probe=""
for p in nmap nano rsync htop vim; do
    if ! apk info -e "$p" >/dev/null 2>&1; then probe=$p; break; fi
done
if [ -z "$probe" ]; then
    info "仓库解析探测跳过（候选包均已安装）"
elif ! ls "$APK_CACHE"/APKINDEX.* >/dev/null 2>&1; then
    info "仓库解析探测跳过（无本地索引缓存，先 apk update）"
elif apk add --simulate "$probe" >/dev/null 2>&1; then
    ok "apk add --simulate $probe rc=0（本地索引可解析）"
else
    bad "apk add --simulate $probe rc!=0（本地索引异常）"
fi

# 索引新鲜度：只反映"最后一次 apk update 距今多久"，不代表镜像可达
newest=""
for f in "$APK_CACHE"/APKINDEX.*; do
    [ -e "$f" ] || continue
    t=$(date -r "$f" +%s 2>/dev/null)
    [ -n "$t" ] || continue
    if [ -z "$newest" ]; then newest=$t; elif [ "$t" -gt "$newest" ]; then newest=$t; fi
done
if [ -z "$newest" ]; then
    warn "无本地 APKINDEX 缓存（$APK_CACHE）：仓库可用性未验证"
else
    idx_days=$(( ( $(date +%s) - newest ) / 86400 ))
    if [ "$idx_days" -ge "$IDX_MAX_AGE" ]; then
        warn "APKINDEX 最新缓存 ${idx_days} 天前（≥${IDX_MAX_AGE} 天），建议 apk update"
    else
        ok "APKINDEX 缓存年龄 ${idx_days} 天"
    fi
fi

# world 令牌合法性：禁空白/空行/非法起始字符/重名（C6：'pkg><Q1...=' 属合法）
if [ -r "$APK_WORLD" ]; then
    wtok=$(awk '
        {
            if ($0 ~ /^[[:space:]]*$/) { print NR ":empty"; next }
            if ($0 ~ /[[:space:]]/)    { print NR ":space"; next }
            if ($0 !~ /^[!]?[A-Za-z0-9][A-Za-z0-9._+-]*([<>=].*)?$/) \
                                       { print NR ":badstart"; next }
            n = $0
            sub(/^!/, "", n)
            sub(/[<>=].*$/, "", n)
            c[n]++
        }
        END { for (k in c) if (c[k] > 1) print "dup:" k "(" c[k] ")" }
    ' "$APK_WORLD" 2>/dev/null)
    if [ -z "$wtok" ]; then
        ok "world 令牌合法（无空白/空行/重名）"
    else
        bad "world 存在非法/重复令牌: $(echo "$wtok" | tr '\n' ' ')"
    fi
    info "world 中 '><' pin 令牌行数: $(grep -c '><' "$APK_WORLD" 2>/dev/null)（合法语法）"
fi

# H1b: db 登记文件缺失（apk audit --system 的 'X' 行）
#   2027-01-01 设备实测: db==world 与 apk fix --simulate rc=0 全过，但该命令报
#   360 条 X（533 条 db 登记路径不存在）→ H1 旧判据对「文件缺失」是假绿灯。
#   注意: 检出缺失时该命令仍返回 rc=0，只能数 'X ' 行；/etc/uci-defaults/ 下的
#   X 属首启脚本已消费的正常残留，不计；/etc/localtime（符号链接，目标
#   /tmp/localtime 本镜像不生成）与 /rom/note（base-files 收录项，本镜像无此
#   文件）为已知良性，亦不计；/usr/share/openclash/ui/zashboard/ 下为
#   OpenClash 面板自更新替换的资产（db 记旧哈希名，文件为新哈希名，UI 正常），
#   亦不计。
if ! command -v apk >/dev/null 2>&1; then
    bad "apk 不可用，无法执行 H1b"
else
    x_out=$($AUDIT_CMD 2>/dev/null); x_rc=$?
    if [ "$x_rc" -ne 0 ]; then
        bad "apk audit 执行失败 rc=$x_rc（fail-safe 按失败处理）"
    else
        x_n=$(printf '%s\n' "$x_out" | awk '/^X / && $0 !~ /etc\/uci-defaults\// && $0 !~ /^X etc\/localtime$/ && $0 !~ /^X rom\/note$/ && $0 !~ /^X usr\/share\/openclash\/ui\/zashboard\// {c++} END{print c+0}')
        if [ "$x_n" -eq 0 ]; then
            ok "apk audit --system 无缺失文件（已排除 uci-defaults / localtime / rom/note / openclash 面板资产）"
        elif [ "$x_n" -le "$X_MAX" ]; then
            ok "apk audit 缺失 $x_n（<= X_MAX=$X_MAX）"
        else
            bad "apk audit 检出 $x_n 条 db 登记文件缺失（>X_MAX=$X_MAX；查: apk audit --system | grep '^X '）"
        fi
    fi
fi

echo "===== H2 PPE offload（上游 qca_ppe + qca_edma） ====="
# PPE/EDMA 驱动为 built-in（不在 lsmod），用 platform driver 目录判存在
for d in qca-ppe qca-edma; do
    if [ -d "$PPE_DRV_DIR/$d" ]; then ok "驱动 $PPE_DRV_DIR/$d 存在"; else bad "缺少驱动目录 $PPE_DRV_DIR/$d"; fi
done
# PPE-only 固件不应加载任何 NSS/ECM 模块
for m in qca_nss_drv qca_nss_dp qca_ssdk ecm; do
    if lsmod | grep -qE "^${m}[[:space:]]"; then
        warn "NSS 模块 $m 意外存在（PPE-only 固件预期无）"
    else
        ok "无 NSS 模块 $m（预期）"
    fi
done
# PPE offload 计数（debugfs 每行 "key value"）
if [ -r "$PPE_OFFLOAD" ]; then
    for k in offloaded live_entries xmit_drop table_full hardware_op_failed; do
        v=$(awk -v k="$k" '$1==k{print $2; exit}' "$PPE_OFFLOAD" 2>/dev/null)
        case "$v" in
            ''|*[!0-9]*)
                warn "ppe/$k 不可读（值 '$v'）" ;;
            0)
                if [ "$k" = offloaded ] || [ "$k" = live_entries ]; then
                    warn "ppe/$k = 0（单次采样；持续为 0 = offload 失效）"
                else
                    ok "ppe/$k = 0"
                fi ;;
            *)
                ok "ppe/$k = $v" ;;
        esac
    done
else
    bad "$PPE_OFFLOAD 不可读（PPE debugfs 缺失）"
fi
# nft flowtable 必须带 flags offload（NAT 加速入口）
if command -v nft >/dev/null 2>&1; then
    if nft list table inet fw4 2>/dev/null | grep -A6 'flowtable ' | grep -q 'flags offload'; then
        ok "nft flowtable flags offload 已启用"
    else
        bad "未在 inet fw4 找到 flowtable flags offload（检查 firewall flow_offloading_hw）"
    fi
else
    warn "nft 命令不可用，无法检查 flowtable offload"
fi

echo "===== H2b EDMA 中断倾斜 ====="
# 适配 PPE-only：原 nss_queue* 中断改为 edma_txcmpl*/edma_rxdesc*（数据面中断）。
# 判据 = 「单核占 edma 数据面中断增量 >=90%」且「该核 softirq 占其 CPU 时间 >=30%」且
#        「采样窗内该核中断增量 >=500」——三条同时成立才 WARN，避免空闲时误报。
# 注: 本机 smp_affinity 的 nss_queue 行在 PPE-only 为不匹配空操作；EDMA 中断由
#     驱动默认每队列一核（txcmpl0/1/2/3 → CPU0/1/2/3），正常时不应倾斜。
IRQ_FILE=${IRQ_FILE:-/proc/interrupts}
STAT_FILE=${STAT_FILE:-/proc/stat}
IRQ_SECS=${IRQ_SECS:-1}

irq_snap() {
    awk '
        $NF ~ /^edma_(txcmpl|rxdesc)/ {
            c = 0
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^[0-9]+$/) { c++; s[c] += $i } else break
            }
        }
        END { if (c == 0) exit; for (i = 1; i <= c; i++) printf "%s ", s[i]; printf "\n" }
    ' "$1" 2>/dev/null
}

stat_snap() {
    awk '/^cpu[0-9]/ {
            tot = $2+$3+$4+$5+$6+$7+$8
            printf "%s:%s:%s ", $1, tot, $8
         }
         END { print "" }' "$1" 2>/dev/null
}

if [ ! -r "$IRQ_FILE" ] || [ ! -r "$STAT_FILE" ]; then
    warn "无法读取 $IRQ_FILE 或 $STAT_FILE，跳过中断倾斜判定"
else
    irq1=$(irq_snap "$IRQ_FILE"); st1=$(stat_snap "$STAT_FILE")
    sleep "$IRQ_SECS"
    irq2=$(irq_snap "$IRQ_FILE"); st2=$(stat_snap "$STAT_FILE")
    if [ -z "$irq1" ]; then
        warn "无 edma_txcmpl/edma_rxdesc 中断（EDMA 未工作？）"
    else
        res=$(awk -v a="$irq1" -v b="$irq2" -v s1="$st1" -v s2="$st2" '
            BEGIN {
                n = split(a, A, " "); m = split(b, B, " ")
                tot = 0; max = 0; mi = 0
                for (i = 1; i <= m; i++) {
                    d = B[i] - A[i]; if (d < 0) d = 0
                    if (d > max) { max = d; mi = i }
                    tot += d
                }
                if (tot == 0) { print "0 0 0 0"; exit }
                nt = split(s1, T1, " "); mt = split(s2, T2, " ")
                soft = 0; all = 0
                want = mi - 1
                for (i = 1; i <= mt; i++) {
                    split(T1[i], x, ":"); split(T2[i], y, ":")
                    if (substr(x[1], 4) + 0 == want) { soft = y[3] - x[3]; all = y[2] - x[2] }
                }
                if (all <= 0) all = 1
                printf "%d %d %d %d\n", tot, max, want, int(100 * soft / all)
            }')
        set -- $res
        itot=$1; imax=$2; icpu=$3; isoft=$4
        if [ "${itot:-0}" -eq 0 ]; then
            info "采样 ${IRQ_SECS}s 内无 edma 数据面中断（无流量），跳过倾斜判定"
        else
            ishare=$((imax * 100 / itot))
            info "edma 数据面中断增量 ${itot}，最热 CPU${icpu} ${imax}（${ishare}%），该核 softirq ${isoft}%"
            if [ "$ishare" -ge 90 ] && [ "$isoft" -ge 30 ] && [ "$imax" -ge 500 ]; then
                warn "中断倾斜+软中断高: CPU${icpu} 承担 ${ishare}% edma 中断且 softirq ${isoft}%（考虑调整 smp_affinity 或分流）"
            else
                ok "中断倾斜未构成瓶颈（${ishare}% / softirq ${isoft}%）"
            fi
        fi
    fi
fi

echo "===== H3 存储/overlay/eMMC ====="
mline=$(mount | grep ' on /overlay ')
if [ -z "$mline" ]; then
    bad "/overlay 未挂载"
else
    echo "$mline" | grep -q '(rw' && ok "/overlay 已挂载且可写" || bad "/overlay 只读"
fi
df -h /overlay / 2>/dev/null | sed 's/^/  [info] /'
use=$(df -P /overlay 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')
case "$use" in
    ''|*[!0-9]*)
        warn "overlay 用量不可读（'$use'）" ;;
    *)
        if [ "$use" -ge "$OVL_FAIL" ]; then
            bad "overlay 用量 ${use}%（≥${OVL_FAIL}%）"
        elif [ "$use" -ge "$OVL_WARN" ]; then
            warn "overlay 用量 ${use}%（≥${OVL_WARN}%）"
        else
            ok "overlay 用量 ${use}%（<${OVL_WARN}%）"
        fi ;;
esac

# 数据盘（sda2）：与 overlay 同盘，overlay 在而它掉线即异常
if mount | grep -q " on ${DATA_MNT} "; then
    ok "${DATA_MNT} 已挂载"
else
    if [ -e "$DATA_DEV" ]; then
        bad "${DATA_DEV} 存在但未挂载到 ${DATA_MNT}"
    else
        warn "${DATA_DEV} 不存在，${DATA_MNT} 未挂载"
    fi
fi

cnt=$(cat "$EMMC_CNT" 2>/dev/null)
case "$cnt" in
    ''|*[!0-9]*) warn "eMMC 计数不可读/非数字: '$cnt'" ;;
    0)           ok "eMMC 健康计数 0" ;;
    *)           warn "eMMC 健康计数非 0: $cnt" ;;
esac
if [ "$DMESG_OK" = 1 ]; then
    ioerr=$(dmesg_read | grep -c 'mmcblk0.*error')
    [ "$ioerr" = "0" ] && ok "mmcblk0 无 I/O 错误" || warn "mmcblk0 I/O 错误计数: $ioerr"
    rec1=$(dmesg_read | grep -cE 'EXT4-fs \(sda1\): recovery complete')
    rec2=$(dmesg_read | grep -cE 'EXT4-fs \(sda2\): recovery complete')
    recf=$(dmesg_read | grep -cE 'f2fs_recover')
    rect=$((rec1 + rec2 + recf))
    if [ "$rect" -eq 0 ]; then
        ok "本次开机无非正常关机签名"
    else
        warn "本次开机有非正常关机签名: sda1=$rec1 sda2=$rec2 loop0-f2fs=$recf（C7.4）"
    fi
else
    bad "dmesg 不可读，无法检查 mmcblk0 I/O 与非正常关机签名"
fi

echo "===== H4 崩溃取证 ====="
# 目录不存在 = 内核未提供/未挂 pstore = 无持久化取证能力，不等于"无崩溃残留"（H4/C4.4）
if [ -d "$PSTORE" ]; then
    pn=$(ls -A "$PSTORE" 2>/dev/null | awk 'END{print NR}')
    if [ "$pn" = "0" ]; then
        info "$PSTORE 存在但为空"
    else
        warn "$PSTORE 有 $pn 项残留（检查崩溃现场）"
    fi
else
    info "$PSTORE 不存在：本机无持久化崩溃取证能力（≠ 无崩溃，C4.4）"
fi
if [ "$DMESG_OK" = 1 ]; then
    oops=$(dmesg_read | grep -iE 'oops|BUG:|kernel panic' | grep -vc ramoops)
    [ "$oops" = "0" ] && ok "dmesg 无 oops/BUG/panic" || bad "dmesg 命中 $oops 行"
else
    bad "dmesg 不可读，无法检查 oops/BUG/panic"
fi
dz=$(ps | grep -c '[d]efunct')
[ "$dz" = "0" ] && ok "无 defunct 进程" || warn "defunct 进程: $dz"

echo "===== H5 产物/内容核对 ====="
rev=$(grep -o "DISTRIB_REVISION='[^']*'" "$ROM/etc/openwrt_release" 2>/dev/null | cut -d"'" -f2)
info "revision: ${rev:-未知}"
if [ -n "$EXPECT_REV" ]; then
    if [ "$rev" = "$EXPECT_REV" ]; then ok "revision 与预期一致 ($rev)"; else bad "revision '$rev' != 预期 '$EXPECT_REV'"; fi
fi

# 构建指纹（R3, 2027-01-02）: build.sh 写入 /etc/nn6000v2-buildinfo。
# 旧镜像无此文件 → 只 WARN（不 FAIL，避免旧固件误报）。
if [ -r "$BUILDINFO" ]; then
    b_date=$(sed -n 's/^BUILD_DATE=//p' "$BUILDINFO" 2>/dev/null | head -1)
    b_commit=$(sed -n 's/^UPSTREAM_COMMIT=//p' "$BUILDINFO" 2>/dev/null | head -1)
    b_sha=$(sed -n 's/^CONFIG_SHA256=//p' "$BUILDINFO" 2>/dev/null | head -1)
    info "buildinfo: date=${b_date:-?} commit=${b_commit:-?} config_sha=${b_sha:-?}"
    if [ -n "$EXPECT_COMMIT" ]; then
        if [ "$b_commit" = "$EXPECT_COMMIT" ]; then ok "buildinfo commit 与预期一致 ($b_commit)"; else bad "buildinfo commit '$b_commit' != 预期 '$EXPECT_COMMIT'"; fi
    fi
    if [ -n "$EXPECT_CONFIG_SHA256" ]; then
        if [ "$b_sha" = "$EXPECT_CONFIG_SHA256" ]; then ok "buildinfo config_sha 与预期一致"; else bad "buildinfo config_sha '$b_sha' != 预期 '$EXPECT_CONFIG_SHA256'"; fi
    fi
else
    warn "$BUILDINFO 不存在（旧镜像无构建指纹；含 buildinfo 的镜像由 build.sh 写入）"
fi

# 内核与模块目录必须同版本（内核升级但模块未跟 = 隐性坏包）
kr=$(uname -r)
if [ -d "/lib/modules/$kr" ]; then
    ok "模块目录与内核一致 (/lib/modules/$kr)"
else
    bad "内核 $kr 无对应 /lib/modules 目录"
fi

# 变体判据（C4.1 口径）：/rom 无 usr/sbin/wpad* / hostapd* 且无 lib/firmware/ath11k → nowifi。
# 只认文件内容，不看 apk db（手工 apk add wpad 会污染 db，导致误判）。
if [ ! -d "$ROM" ]; then
    warn "$ROM 不存在，无法按内容判定变体"
else
    wf=0
    for p in "$ROM"/usr/sbin/wpad* "$ROM"/usr/sbin/hostapd*; do
        [ -e "$p" ] && wf=$((wf + 1))
    done
    af=0
    [ -d "$ROM/lib/firmware/ath11k" ] && af=1
    if [ "$wf" -gt 0 ] || [ "$af" -gt 0 ]; then
        info "变体: WiFi（/rom 无线二进制 ${wf} 个，ath11k fw 目录 ${af}）"
    else
        info "变体: nowifi（/rom 无 wpad/hostapd，无 lib/firmware/ath11k）"
    fi
fi
nw=$(grep -cE '^P:.*(ath11k|wpad|hostapd)' "$APK_DB" 2>/dev/null)
info "  附: apk db 无线包命中 ${nw:-0}（仅参考，判据以 /rom 内容为准）"
if [ -f "$FOS" ]; then info "$(basename "$FOS") md5: $(md5sum "$FOS" | cut -d' ' -f1)"; else warn "$FOS 不存在"; fi

# 可选：与构建产物比对（不设变量则跳过；设备上无 manifest，故改为按文件校验）
if [ -n "$EXPECT_SHA256" ]; then
    if [ -z "$EXPECT_FILE" ] || [ ! -r "$EXPECT_FILE" ]; then
        bad "EXPECT_SHA256 已给出但 EXPECT_FILE 缺失/不可读"
    elif ! command -v sha256sum >/dev/null 2>&1; then
        warn "sha256sum 不可用，跳过校验"
    else
        got=$(sha256sum "$EXPECT_FILE" | cut -d' ' -f1)
        if [ "$got" = "$EXPECT_SHA256" ]; then ok "$EXPECT_FILE sha256 与预期一致"; else bad "$EXPECT_FILE sha256 '$got' != 预期 '$EXPECT_SHA256'"; fi
    fi
fi

echo "===== H6 温度/CPU ====="
if command -v tempinfo >/dev/null 2>&1; then
    printf '%s\n' "$(tempinfo 2>/dev/null)" | sed 's/^/  [info] /'
else
    info "tempinfo 不存在"
fi
# PPE-only 固件无 NSS（nss_freq / NSS clock sysctl 均不存在，见 2026-12-30 改动），
# 仅核对 CPU 调频 governor 与硬件时钟可读性（参考信息，不设固化温度阈值）。
info "PPE-only 固件：无 NSS 频率档（nss_freq 判定不适用）"
info "CPU governor = $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
hw=$(grep -E 'gcc_ubi0_core_clk' "$HWCLK" 2>/dev/null | awk '{print $5; exit}')
if [ -n "$hw" ]; then
    info "gcc_ubi0_core_clk = ${hw}Hz"
else
    info "硬件时钟不可读（$HWCLK）"
fi

echo "===== 汇总 ====="
echo "  FAIL=$FAIL  WARN=$WARN"
if [ "$FAIL" -gt 0 ]; then
    echo "  RESULT: FAIL"
    exit 1
fi
echo "  RESULT: PASS"
exit 0
