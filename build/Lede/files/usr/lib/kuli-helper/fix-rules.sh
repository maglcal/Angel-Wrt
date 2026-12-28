#!/bin/sh
# =============================================================================
# fix-rules.sh — kuli-helper 接管策略路由幂等修复（修复版内置，2026-12-28 v2）
# -----------------------------------------------------------------------------
# 背景：
#   二进制 src/proxy/firewall.rs 生成的接管脚本用 `ip rule add`（ip rule 没有
#   replace 子命令，天然不幂等）。规则已存在时报 "RTNETLINK answers: File
#   exists" → 返回非零 → 日志 WARN「网络接管脚本返回非零」。
#
# 本脚本做什么（对齐"期望状态"，而不是只加不删）：
#   期望存在（proxy_enabled=true 且无 openclash 链 且增强模式 且无编号冲突）时，
#   幂等确保：
#     IPv4 table 100: local 0.0.0.0/0 dev lo + throw 列表（与插件 table 419 对齐）
#     IPv4 ip rule : fwmark 0x1a3 → table 100 (pref 100)
#     IPv6（仅 enable_ipv6=true）: local ::/0 + 同标记规则
#   【2026-12-28 真机实测修正】不再添加 pref 101 (to 198.18.0.0/16 → table 100)：
#     插件本身没有这条 ip rule，fake-ip 由 nft nat redirect / tproxy 处理；
#     多出的 pref 101 会把 198.18.0.0/16 判为 local，导致路由器本机访问任何
#     走代理的域名 1ms 连接失败且 nat_out redirect 完全不触发。清理分支仍会
#     删除旧版残留的 pref 101（v4/v6）。
#   期望不存在（代理关闭 / openclash 链存在 / --cleanup）时，只删除本脚本
#   自己的规则（按 pref+选择器精确删，不碰任何别人的规则）。
#
# 安全边界：
#   - 编号冲突（table 100 / pref 100 已被别的程序占用）→ 只告警，不写任何东西
#   - 检测到 openclash 链时与二进制行为一致：跳过（让位 OpenClash）
#   - 不动防火墙 nft、不动 dnsmasq、不动 AGH、不碰插件自己的路由表
#   - 幂等：重复执行零副作用；所有失败只记一次日志，不刷屏
#
# 用法：fix-rules.sh            对齐期望状态
#       fix-rules.sh --cleanup 强制删除本脚本的规则（init.d stop 时调用）
#       fix-rules.sh --diag     采集诊断到 /tmp/kuli-fix-diag.txt（定位接管失效根因）
# 调用方：/etc/init.d/kuli-helper
# =============================================================================

TABLE=100
FWMARK=0x1a3
FAKEIP=198.18.0.0/16
FAKEIP6=fdfe:dcba:9876::/64
PREF_MARK=100
PREF_FAKEIP=101
# throw 列表与插件 table 419 完全对齐（2026-12-28 真机诊断实锤）
THROW_NETS="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16"
SETTINGS=/etc/mihomo/helper_settings.json
TAG=kuli-helper-fix
DIAG=/tmp/kuli-fix-diag.txt

MODE="${1:-}"

# ---------- 日志（每种只记一次，/tmp 重启即清） ----------
log_once() {
	[ -f "/tmp/.kuli-fix-$1" ] && return 0
	touch "/tmp/.kuli-fix-$1"
	shift
	logger -t "$TAG" -p user.warn "$*"
}
log_err_once() {
	[ -f "/tmp/.kuli-fix-$1" ] && return 0
	touch "/tmp/.kuli-fix-$1"
	shift
	logger -t "$TAG" -p user.err "$*"
}

# ---------- 规则查询（带词边界，避免 lookup 100 误匹配 lookup 1000） ----------
# 用法：rule_has <ip 参数，如 "" 或 "-6"> <ere>
rule_has() {
	ip $1 rule show 2>/dev/null | grep -qE "$2"
}
RE_MARK="fwmark $FWMARK lookup $TABLE([^0-9]|$)"
RE_FAKEIP="to $FAKEIP lookup $TABLE([^0-9]|$)"
RE_MARK6="fwmark $FWMARK lookup $TABLE([^0-9]|$)"
RE_FAKEIP6="to $FAKEIP6 lookup $TABLE([^0-9]|$)"
# 本脚本自己写入 table 100 的路由（用于判断该表是否被别人占用）
RE_OWN4="local (0\\.0\\.0\\.0/0|default)|throw (0\\.0\\.0\\.0/8|10\\.0\\.0\\.0/8|100\\.64\\.0\\.0/10|127\\.0\\.0\\.0/8|169\\.254\\.0\\.0/16|172\\.16\\.0\\.0/12|192\\.168\\.0\\.0/16)"
RE_OWN6="local (::/0|default)"

run() {
	"$@" 2>/dev/null || log_err_once "cmdfail" "命令执行失败: $*"
}

# ---------- 冲突检查：table 100 / pref 100 是否已被别人占用 ----------
# 返回 0 = 无冲突
no_conflict() {
	# pref 100 上如果有规则，必须恰好是本脚本自己的
	line=$(ip rule show 2>/dev/null | grep -E "^$PREF_MARK:")
	[ -z "$line" ] || echo "$line" | grep -qE "$RE_MARK" || return 1
	# table 100 里不能有别人的路由
	foreign=$(ip route show table "$TABLE" 2>/dev/null | grep -vE "$RE_OWN4" | grep -v "^[[:space:]]*$")
	[ -z "$foreign" ] || return 1
	return 0
}

no_conflict6() {
	line=$(ip -6 rule show 2>/dev/null | grep -E "^$PREF_MARK:")
	[ -z "$line" ] || echo "$line" | grep -qE "$RE_MARK6" || return 1
	foreign=$(ip -6 route show table "$TABLE" 2>/dev/null | grep -vE "$RE_OWN6" | grep -v "^[[:space:]]*$")
	[ -z "$foreign" ] || return 1
	return 0
}

# ---------- 删除本脚本自己的规则（精确匹配，不碰别人的） ----------
remove_rules() {
	removed=0
	rule_has "" "$RE_MARK" && { run ip rule del pref "$PREF_MARK" fwmark "$FWMARK" lookup "$TABLE"; removed=1; }
	rule_has "" "$RE_FAKEIP" && { run ip rule del pref "$PREF_FAKEIP" to "$FAKEIP" lookup "$TABLE"; removed=1; }
	# 路由只在存在时才删（避免本来就没有时误报失败）
	ip route show table "$TABLE" 2>/dev/null | grep -qE "local (0\\.0\\.0\\.0/0|default).*dev lo" \
		&& run ip route del local 0.0.0.0/0 dev lo table "$TABLE"
	for net in $THROW_NETS; do
		ip route show table "$TABLE" 2>/dev/null | grep -q "throw $net" && run ip route del throw "$net" table "$TABLE"
	done
	# IPv6（无论 enable_ipv6 当前为何值，都把自己的 v6 规则清掉）
	rule_has "-6" "$RE_MARK6" && { run ip -6 rule del pref "$PREF_MARK" fwmark "$FWMARK" lookup "$TABLE"; removed=1; }
	rule_has "-6" "$RE_FAKEIP6" && { run ip -6 rule del pref "$PREF_FAKEIP" to "$FAKEIP6" lookup "$TABLE"; removed=1; }
	ip -6 route show table "$TABLE" 2>/dev/null | grep -qE "local (::/0|default).*dev lo" \
		&& run ip -6 route del local ::/0 dev lo table "$TABLE"
	[ "$removed" = "1" ] && logger -t "$TAG" "已移除本脚本的接管策略路由 (table $TABLE)"
	return 0
}

# ---------- 诊断采集（代理运行起来之后才采，采一次即止） ----------
diag() {
	[ -d /tmp/mihomo ] || return 1
	{
		echo "== time =="; date
		echo "== ip rule =="; ip rule show 2>&1
		echo "== ip -6 rule =="; ip -6 rule show 2>&1
		for t in 100 419 354; do echo "== ip route show table $t =="; ip route show table $t 2>&1; done
		echo "== mihomo routing-mark / fake-ip（只取这两项，不含节点信息）=="
		grep -rhn "routing-mark\|fake-ip-range" /tmp/mihomo /etc/mihomo 2>/dev/null | grep -v "^Binary" | head -10
		echo "== fw4 include =="; head -60 /var/etc/kuli-helper.include 2>&1
		echo "== 候选拦截脚本 =="
		for f in /tmp/mihomo/*.sh /var/etc/kuli*sh /etc/mihomo/*.sh; do
			[ -f "$f" ] || continue
			echo "--- $f"; head -120 "$f"
		done
		echo "== 相关日志 =="; logread 2>/dev/null | grep -i "kuli\|mihomo\|接管" | tail -60
	} > "$DIAG" 2>&1
	chmod 600 "$DIAG" 2>/dev/null
	logger -t "$TAG" "诊断信息已写入 $DIAG"
	return 0
}

# ---------- 主流程 ----------
case "$MODE" in
--diag) diag; exit $? ;;
--help|-h) sed -n '2,30p' "$0"; exit 0 ;;
--cleanup|"") ;;
*) logger -t "$TAG" -p user.err "未知参数: $MODE"; exit 1 ;;
esac

# openclash 链存在时，二进制会静默跳过接管；本脚本同样让位（并清掉自己已有的规则）
openclash=0
if command -v nft >/dev/null 2>&1 && nft list chain inet fw4 openclash >/dev/null 2>&1; then
	openclash=1
	log_once oc "检测到 openclash 链：二进制接管会静默跳过(nft 层未写入)，本脚本同样让位不写规则"
fi

# 运行模式判断（真机配置实锤：字段为 "tun_mode": "enhanced" / "routing_mode": "rule"）
# 仅增强模式适用本脚本；TUN / 混合模式走虚拟网卡，让位不写策略路由。
tun_mode=0
if [ -f "$SETTINGS" ]; then
	if grep -qE '"(tun|mixed)"[[:space:]]*:[[:space:]]*true' "$SETTINGS" 2>/dev/null; then
		tun_mode=1
	elif grep -qE '"tun_mode"[[:space:]]*:[[:space:]]*"' "$SETTINGS" 2>/dev/null \
		&& ! grep -qE '"tun_mode"[[:space:]]*:[[:space:]]*"enhanced"' "$SETTINGS" 2>/dev/null; then
		tun_mode=1
	fi
	[ "$tun_mode" = "1" ] && log_once tun "检测到 TUN/混合运行模式：流量走虚拟网卡，本脚本让位不写策略路由"
fi

want=0
[ "$MODE" = "--cleanup" ] && want=0
if [ "$MODE" = "" ] && [ "$openclash" = "0" ] && [ "$tun_mode" = "0" ] && [ -f "$SETTINGS" ] \
	&& grep -q '"proxy_enabled"[[:space:]]*:[[:space:]]*true' "$SETTINGS" 2>/dev/null; then
	want=1
fi
want6=0
[ "$want" = "1" ] && grep -q '"enable_ipv6"[[:space:]]*:[[:space:]]*true' "$SETTINGS" 2>/dev/null && want6=1

if [ "$want" = "0" ]; then
	remove_rules
	exit 0
fi

# ---- 期望存在：先查冲突，再幂等写入 ----
if ! no_conflict; then
	log_once conflict "table $TABLE 或 pref $PREF_MARK 已被其他程序占用，为避免干扰已跳过策略路由修复"
	remove_rules
	exit 0
fi
if [ "$want6" = "1" ] && ! no_conflict6; then
	log_once conflict6 "IPv6 table $TABLE 或 pref $PREF_MARK 已被其他程序占用，已跳过 IPv6 规则修复"
	want6=0
fi

# 清掉旧版残留的 pref 101（真机实测会破坏路由器本机 fake-ip 连接）
rule_has "" "$RE_FAKEIP" && run ip rule del pref "$PREF_FAKEIP" to "$FAKEIP" lookup "$TABLE"
rule_has "-6" "$RE_FAKEIP6" && run ip -6 rule del pref "$PREF_FAKEIP" to "$FAKEIP6" lookup "$TABLE"

changed=0
run ip route replace local 0.0.0.0/0 dev lo table "$TABLE"
for net in $THROW_NETS; do
	run ip route replace throw "$net" table "$TABLE"
done
rule_has "" "$RE_MARK" || { run ip rule add fwmark "$FWMARK" lookup "$TABLE" pref "$PREF_MARK" && changed=1; }

if [ "$want6" = "1" ]; then
	run ip -6 route replace local ::/0 dev lo table "$TABLE"
	rule_has "-6" "$RE_MARK6" || { run ip -6 rule add fwmark "$FWMARK" lookup "$TABLE" pref "$PREF_MARK" && changed=1; }
fi

[ "$changed" = "1" ] && logger -t "$TAG" "接管策略路由已补齐 (table $TABLE)"
exit 0
