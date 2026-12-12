#!/bin/sh
# sing-box Merlin 插件运行时：converge 单入口 + 防火墙 + 状态采样 + WebUI 事件。
#
# 命名空间契约：mangle 表的 SINGBOX_* 链、nat 表的 SINGBOX_DNS/SINGBOX_DNS6 链、
# filter 表的 SINGBOX_DNS6_BLK 链、ipset SINGBOX_CLIENTS（IPv4）、SINGBOX_CLIENTS6（IPv6）
# 与 SINGBOX_MACS（MAC）、SINGBOX_CN4/6 及其 _NEW 暂存集、ip/ip -6 rule pref 1717 与路由表 1717、cru 任务 singbox_cron 属于本插件；

set -u

VERSION=1.0.0
ADDON_DIR=/jffs/addons/singbox
DATA_DIR=/opt/share/singbox
WEB_DIR=/tmp/var/wwwext/singbox
SETTINGS=/jffs/addons/custom_settings.txt
HELPER=/usr/sbin/helper.sh
RUN_DIR=/tmp/singbox

BIN=$DATA_DIR/bin/sing-box
CONFIG=$DATA_DIR/config.json
OVERRIDE_FILE=$DATA_DIR/override.json
LOG_FILE=$DATA_DIR/singbox.log
EVENT_LOG=$DATA_DIR/addon.log
UPLOAD_DIR=$DATA_DIR/upload
RULES_DIR=$DATA_DIR/rules
STAGE_DIR=$DATA_DIR/.stage
# 与 $BIN 同在 USB 盘：新程序改名到位是原子操作。
UPGRADE_DIR=$DATA_DIR/.upgrade
LATEST_FILE=$RUN_DIR/latest
RELEASE_API=https://api.github.com/repos/SagerNet/sing-box/releases/latest
PID_FILE=$RUN_DIR/sing-box.pid
LOADED_FILE=$RUN_DIR/loaded.sha
RMEM_SYSCTL=/proc/sys/net/core/rmem_default
RMEM_ORIGINAL=$RUN_DIR/rmem.original
LOCK_DIR=$RUN_DIR/lock
ERROR_FILE=$RUN_DIR/last_error
CN_RETRY_FILE=$RUN_DIR/cn.retry

# 标记只用 0xff0000 这 8 位。Broadcom 内核把 skb mark 的其他位当作硬件转发参数（低 5 位是发送队列号等）。
MARK_MASK=0xff0000
TPROXY_MARK=0x10000
ROUTE_TABLE=1717
RULE_PREF=1717
IPSET_NAME=SINGBOX_CLIENTS
IPSET6_NAME=SINGBOX_CLIENTS6
MAC_IPSET=SINGBOX_MACS
# 插件注入的入站，替换用户配置里的透明代理入站。Clash API 监听局域网地址并加 secret。
TPROXY_PORT=7893
TPROXY_PORT6=7894
TPROXY_LISTEN6=::1
DNS_PORT=7853
DNS_PORT6=7854
API_PORT=9090
API_SECRET_FILE=$DATA_DIR/api.secret
UI_DIR=$DATA_DIR/ui
RUN_CONFIG=$RUN_DIR/config.run.json
SBHELPER=$DATA_DIR/bin/sbhelper
PROC_DIR=/proc/
LEASES_FILE=/var/lib/misc/dnsmasq.leases
CRU_JOB=singbox_cron
MENU_TAB='sing-box'
PAGE_TAG='singbox-merlin-page:singbox'
# 不接管的目的地址：保留地址、局域网、组播、Tailscale CGNAT。
RESERVED_NETS="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4"
RESERVED_NETS6="::/128 ::1/128 ::ffff:0.0.0.0/96 100::/64 2001:db8::/32 fc00::/7 fe80::/10 ff00::/8"
TAILSCALE_NET6="fd7a:115c:a1e0::/48"

mkdir -p "$RUN_DIR" 2>/dev/null || :
ESC=$(printf '\033')

# BusyBox sed 不认十六进制转义，用变量带入 ESC。
strip_color() {
	sed "s/${ESC}\[[0-9;]*m//g"
}

# ------------------------------------------------------------------ 基础 --

# Merlin service-event 会传入 POSIX TZ，例如 GMT-8 或 EST5EDT,M3.2.0/2,M11.1.0/2。Go 无法解析会回退 UTC。
unset_posix_tz() {
	[ -r /etc/localtime ] || return 0
	case "${TZ:-}" in
		""|:*|*,*|/*|*..*) unset TZ ;;
		*)
			if [ ! -r "/rom/usr/share/zoneinfo/$TZ" ] && [ ! -r "/usr/share/zoneinfo/$TZ" ]; then
				unset TZ
			fi
			;;
	esac
}

sbh() (
	unset_posix_tz
	export SB_DATA_DIR="$DATA_DIR" SB_RUN_DIR="$RUN_DIR" SB_WEB_DIR="$WEB_DIR" SB_SETTINGS="$SETTINGS" \
		SB_PROC_DIR="$PROC_DIR" SB_LEASES="$LEASES_FILE" SB_API_PORT="$API_PORT" \
		SB_TPROXY_PORT="$TPROXY_PORT" SB_TPROXY_PORT6="$TPROXY_PORT6" SB_DNS_PORT="$DNS_PORT" SB_DNS_PORT6="$DNS_PORT6"
	exec "$SBHELPER" "$@"
)

log() {
	_ts=$(date '+%Y-%m-%d %H:%M:%S')
	printf '%s %s\n' "$_ts" "$*" >> "$EVENT_LOG" 2>/dev/null || :
	logger -t singbox "$*" 2>/dev/null || :
}

set_error() {
	printf '%s\n' "$*" > "$ERROR_FILE"
	log "错误：$*"
}

clear_error() {
	rm -f "$ERROR_FILE"
}

# custom_settings.txt 由 httpd 按页面快照整体重写，属于不可信输入：只读固定键，不 source。
setting_get() {
	[ -f "$SETTINGS" ] || return 0
	grep -E "^$1 " "$SETTINGS" | head -n 1 | cut -f2- -d ' '
}

rmem_target() {
	case "$(setting_get singbox_rmem)" in
		''|system) : ;;
		512k) echo 524288 ;;
		1m) echo 1048576 ;;
		2m) echo 2097152 ;;
		4m) echo 4194304 ;;
		*) set_error "未知的套接字接收缓冲区档位"; return 1 ;;
	esac
}

apply_rmem() (
	target=$1
	[ -n "$target" ] || [ -f "$RMEM_ORIGINAL" ] || return 0
	current=$(cat "$RMEM_SYSCTL" 2>/dev/null)
	case "$current" in ''|*[!0-9]*) set_error "无法读取 net.core.rmem_default"; return 1 ;; esac
	if [ -f "$RMEM_ORIGINAL" ]; then
		original=$(cat "$RMEM_ORIGINAL")
		case "$original" in ''|*[!0-9]*) set_error "接收缓冲区原值无效"; return 1 ;; esac
	else
		original=$current
		printf '%s\n' "$original" > "$RMEM_ORIGINAL.$$" && mv "$RMEM_ORIGINAL.$$" "$RMEM_ORIGINAL" ||
			{ set_error "无法保存接收缓冲区原值"; return 1; }
	fi
	value=${target:-$original}
	if [ "$current" != "$value" ]; then
		# 已有套接字保留旧值。中断后仍需重启进程。
		rm -f "$LOADED_FILE" && printf '%s\n' "$value" > "$RMEM_SYSCTL" &&
			[ "$(cat "$RMEM_SYSCTL")" = "$value" ] ||
			{ set_error "无法设置 net.core.rmem_default 为 $value"; return 1; }
	fi
	[ -n "$target" ] || rm -f "$RMEM_ORIGINAL" || { set_error "无法释放接收缓冲区原值"; return 1; }
)

rmem_ready() (
	target=$2
	if [ -n "$target" ]; then
		[ -f "$RMEM_ORIGINAL" ] && [ "$(cat "$RMEM_SYSCTL" 2>/dev/null)" = "$target" ] || return 1
	else
		[ ! -f "$RMEM_ORIGINAL" ] || return 1
	fi
	[ -r "$LOADED_FILE" ] && read -r pid sha loaded < "$LOADED_FILE" || return 1
	[ "$pid" = "$1" ] && [ -n "$sha" ] && [ "$sha" = "${3:-$sha}" ] && [ "$loaded" = "$target" ]
)

# 一次性键（上传分块、节点切换）读完立即删除，避免残留占用 8 KB 配额。
setting_take() {
	_take=$(setting_get "$1")
	if [ -f "$SETTINGS" ] && grep -q "^$1 " "$SETTINGS"; then
		_tmp_set="$SETTINGS.singbox.$$"
		(umask 077 && awk -v k="$1 " 'index($0, k) != 1' "$SETTINGS" > "$_tmp_set") &&
			mv "$_tmp_set" "$SETTINGS" || { rm -f "$_tmp_set"; return 1; }
	fi
	printf '%s' "$_take"
}

lock_acquire() {
	_wait=${1:-30}
	while ! mkdir "$LOCK_DIR" 2>/dev/null; do
		_owner=$(cat "$LOCK_DIR/pid" 2>/dev/null)
		if [ -n "$_owner" ] && ! kill -0 "$_owner" 2>/dev/null; then
			rm -f "$LOCK_DIR/pid"
			rmdir "$LOCK_DIR" 2>/dev/null
			continue
		fi
		[ "$_wait" -gt 0 ] || return 1
		_wait=$((_wait - 1))
		sleep 1
	done
	echo $$ > "$LOCK_DIR/pid"
}

lock_release() {
	[ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ] || return 0
	rm -f "$LOCK_DIR/pid"
	rmdir "$LOCK_DIR" 2>/dev/null || :
}

lan_if() {
	nvram get lan_ifname
}

is_ipv4() {
	printf '%s' "$1" | grep -Eq '^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$'
}

is_mac() {
	printf '%s' "$1" | grep -Eq '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$'
}

valid_clients() {
	setting_get singbox_clients | sbh clients | while IFS= read -r _line; do
		case "$_line" in
			'OK '*) printf '%s\n' "${_line#OK }" ;;
			'BAD '*) log "忽略非法设备地址：${_line#BAD }" ;;
		esac
	done
}

ipv6_enabled() {
	[ "$(setting_get singbox_ipv6)" = 1 ]
}

# IPv6 关闭或 DNS 劫持模式为 reject-local 时，运行配置不含对应的 IPv6 入站。
run_has_inbound() {
	[ -n "$(sbh cfg "$RUN_CONFIG" inbound "$1" 2>/dev/null)" ]
}

# 页面修改 secret：singbox_secret 为一次性键。sing-box 只在启动时读取 secret，所以要重启。
set_secret() {
	_s=$(setting_take singbox_secret)
	[ -n "$_s" ] || return 0
	printf '%s' "$_s" | grep -Eq '^[A-Za-z0-9._~-]{8,64}$' || { log "忽略非法的 Clash API secret"; return 0; }
	(umask 077 && printf '%s\n' "$_s" > "$API_SECRET_FILE.$$") && mv "$API_SECRET_FILE.$$" "$API_SECRET_FILE" ||
		{ log "错误：无法写入 Clash API secret"; return 1; }
	log "Clash API secret 已更新"
	if [ "$(setting_get singbox_enable)" = 1 ]; then
		restart
	fi
}

api_host() {
	nvram get lan_ipaddr
}

override_json() {
	_ovr_src=${1:-$OVERRIDE_FILE}
	{ _ovr_err=$(sbh override-json "$_ovr_src" 2>&1 >&3); } 3>&1 ||
		set_error "运行覆盖文件 $_ovr_src 非法（$_ovr_err），已禁用局域网代理"
	return 0
}

build_run_config_to() {
	_ui=
	[ -f "$UI_DIR/index.html" ] && _ui=$UI_DIR
	override_json "${4:-$OVERRIDE_FILE}" | sbh build-config "${5:-$CONFIG}" "$1" "$2" "$3" "$(api_host)" "$_ui"
}

# 检查 /proc/net/tcp 中 <lan_ip> 或 0.0.0.0 的 LISTEN 端口。排除当前 sing-box 进程占用的 socket。
port_occupied_tcp4() {
	_po_port=$1
	_po_lan=$2
	_po_hex=$(printf '%04X' "$_po_port")
	_po_lan_hex=$(printf '%s' "$_po_lan" | awk -F. '{ printf "%02X%02X%02X%02X", $4, $3, $2, $1 }')
	_po_pid=$(singbox_pid)
	_po_inodes=
	if [ -n "$_po_pid" ]; then
		_po_inodes=$(ls -l "/proc/$_po_pid/fd" 2>/dev/null | sed -n 's/.*socket:\[\([0-9][0-9]*\)\].*/\1/p' | tr '\n' ' ')
	fi
	awk -v ph="$_po_hex" -v lh="$_po_lan_hex" -v inodes="$_po_inodes" '
		BEGIN {
			n = split(inodes, ia, /[ \t]+/)
			for (i = 1; i <= n; i++) if (ia[i] != "") skip_ino[ia[i]] = 1
		}
		NR > 1 && $4 == "0A" {
			if ($2 == ("00000000:" ph) || $2 == (lh ":" ph)) {
				if ($10 in skip_ino) next
				found = 1
				exit 0
			}
		}
		END { exit !found }
	' /proc/net/tcp 2>/dev/null
}

# 共享 IPv6 预检：输出 "<ipv6> <dns6_mode>"。返回 2 表示前缀冲突，返回 1 表示探测失败。
resolve_ipv6_mode() {
	_r_cfg=$1
	if ! ipv6_enabled; then
		printf '0 disabled'
		return 0
	fi
	_r_fakeip6=$(sbh cfg "$_r_cfg" fakeip6 2>/dev/null)
	_r_bad_pfx=$(lan_ipv6_overlap "$_r_fakeip6")
	if [ -n "$_r_bad_pfx" ]; then
		echo "局域网 IPv6 前缀 $_r_bad_pfx 与 Fake-IP 网段 $_r_fakeip6 冲突"
		return 2
	fi
	_r_dns6_mode=$(ipv6_probe_caps) || {
		echo "IPv6 能力探测失败：$_r_dns6_mode"
		return 1
	}
	printf '1 %s' "$_r_dns6_mode"
	return 0
}

# 保存运行覆盖设置：singbox_ovr 为一次性键。校验与试运行通过后原子替换。
save_override_setting() {
	if ! _raw=$(setting_take singbox_ovr); then
		set_error "无法读取或清理运行覆盖设置"
		return 1
	fi
	[ -n "$_raw" ] || return 0
	_tmp_new=$OVERRIDE_FILE.new
	_tmp_cand=$RUN_CONFIG.ovr.$$
	if ! _ovr_err=$(printf '%s' "$_raw" | sbh override-merge "$_tmp_new" 2>&1); then
		rm -f "$_tmp_new"
		set_error "$_ovr_err"
		return 1
	fi
	if [ -f "$CONFIG" ]; then
		_m_en=$(sbh get "$_tmp_new" mixed_enable)
		_m_port=$(sbh get "$_tmp_new" mixed_port)
		if [ "$_m_en" = true ]; then
			if port_occupied_tcp4 "$_m_port" "$(api_host)"; then
				rm -f "$_tmp_new"
				set_error "mixed_port $_m_port 已被路由器其他进程占用"
				return 1
			fi
		fi
		if ! _v6_res=$(resolve_ipv6_mode "$CONFIG"); then
			rm -f "$_tmp_new"
			set_error "$_v6_res"
			return 1
		fi
		_s_ipv6=${_v6_res%% *}
		_s_dns6=${_v6_res#* }
		if ! _bld_err=$(build_run_config_to "$_tmp_cand" "$_s_ipv6" "$_s_dns6" "$_tmp_new" "$CONFIG" 2>&1); then
			rm -f "$_tmp_new" "$_tmp_cand"
			set_error "运行覆盖设置无法生成运行配置：$_bld_err"
			return 1
		fi
		if ! _chk=$(singbox_check "$_tmp_cand"); then
			rm -f "$_tmp_new" "$_tmp_cand"
			set_error "运行覆盖设置校验失败：$_chk"
			return 1
		fi
	fi
	mv "$_tmp_new" "$OVERRIDE_FILE" || {
		rm -f "$_tmp_new" "$_tmp_cand"
		set_error "无法写入 $OVERRIDE_FILE"
		return 1
	}
	rm -f "$_tmp_cand"
	clear_error
	log "运行覆盖设置已更新"
	return 0
}

# ---------------------------------------------------------------- 配置检查 --

# sing-box check 在数据目录里运行，cache.db 等相对路径与正式运行一致。
# 用法：singbox_check <配置> [工作目录] [sing-box 程序]；本地规则集路径相对工作目录。
singbox_check() {
	_chk_out=$(cd "${2:-$DATA_DIR}" && "${3:-$BIN}" check -c "$1" 2>&1)
	_chk_rc=$?
	printf '%s\n' "$_chk_out" | strip_color | tail -n 5
	return "$_chk_rc"
}

# ---------------------------------------------------------------- 进程 --

singbox_pid() {
	_pid=$(cat "$PID_FILE" 2>/dev/null)
	case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$_pid/cmdline" ] || return 1
	tr '\0' ' ' < "/proc/$_pid/cmdline" | grep -q "$BIN run" || return 1
	printf '%s' "$_pid"
}

# tproxy-in 监听 0.0.0.0，tproxy-in-v6 监听 ::1（TPROXY_LISTEN6）。TCP LISTEN（0A）与 UDP 未连接（07）都在才算就绪。
port_listening4() {
	_ap=00000000:$(printf '%04X' "$1")
	awk -v ap="$_ap" 'NR > 1 && $2 == ap && $4 == "0A" { ok = 1; exit } END { exit !ok }' /proc/net/tcp 2>/dev/null &&
		awk -v ap="$_ap" 'NR > 1 && $2 == ap && $4 == "07" { ok = 1; exit } END { exit !ok }' /proc/net/udp 2>/dev/null
}

port_listening6() {
	_ap=00000000000000000000000001000000:$(printf '%04X' "$1")
	awk -v ap="$_ap" 'NR > 1 && $2 == ap && $4 == "0A" { ok = 1; exit } END { exit !ok }' /proc/net/tcp6 2>/dev/null &&
		awk -v ap="$_ap" 'NR > 1 && $2 == ap && $4 == "07" { ok = 1; exit } END { exit !ok }' /proc/net/udp6 2>/dev/null
}

# 用法：rotate_file <文件> <上限字节> <保留字节>
rotate_file() {
	[ -f "$1" ] && [ "$(wc -c < "$1")" -gt "$2" ] || return 0
	tail -c "$3" "$1" > "$1.$$" && mv "$1.$$" "$1"
}

start_singbox_run() {
	_port6=
	run_has_inbound tproxy-in-v6 && _port6=$TPROXY_PORT6
	_ports=$TPROXY_PORT${_port6:+/$_port6}
	rotate_file "$LOG_FILE" 1048576 262144
	ulimit -n 65535 2>/dev/null || :
	(
		unset_posix_tz
		cd "$DATA_DIR" && exec nohup "$BIN" run -D "$DATA_DIR" -c "$RUN_CONFIG" >> "$LOG_FILE" 2>&1
	) &
	_spid=$!
	echo "$_spid" > "$PID_FILE"
	_i=0
	# 路由器加载大型本地规则集较慢，最多等待 90 秒监听端口。
	while [ "$_i" -lt 90 ]; do
		if ! singbox_pid >/dev/null; then
			if [ "$_i" -gt 0 ] || ! kill -0 "$_spid" 2>/dev/null; then
				set_error "sing-box 启动后立即退出，见日志"
				return 1
			fi
		elif port_listening4 "$TPROXY_PORT" && { [ -z "$_port6" ] || port_listening6 "$_port6"; }; then
			_live_pid=$(singbox_pid)
			printf '%s %s%s\n' "$_live_pid" "$(sha256sum "$RUN_CONFIG" | awk '{print $1}')" "${1:+ $1}" > "$LOADED_FILE.$$" &&
				mv "$LOADED_FILE.$$" "$LOADED_FILE"
			log "sing-box 已启动（pid $_live_pid，端口 $_ports）"
			return 0
		fi
		_i=$((_i + 1))
		sleep 1
	done
	set_error "sing-box 90 秒内未监听端口 $_ports，见日志"
	stop_singbox
	return 1
}

stop_singbox() {
	_pid=$(singbox_pid) || { rm -f "$PID_FILE" "$LOADED_FILE"; return 0; }
	kill "$_pid" 2>/dev/null
	_i=0
	while [ "$_i" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
		_i=$((_i + 1))
		sleep 1
	done
	kill -9 "$_pid" 2>/dev/null || :
	rm -f "$PID_FILE" "$LOADED_FILE"
	log "sing-box 已停止"
}

# ---------------------------------------------------------------- 防火墙 --

ipt() {
	iptables -t mangle "$@"
}

ipt6() {
	ip6tables -t mangle "$@"
}

# 用法：ipt6_tproxy <链> -A|-C <协议>
ipt6_tproxy() {
	ip6tables -t mangle "$2" "$1" -p "$3" -j TPROXY --on-ip "$TPROXY_LISTEN6" --on-port "$TPROXY_PORT6" --tproxy-mark "$TPROXY_MARK/$MARK_MASK"
}

lan_ipv6_prefixes() {
	ip -6 route show dev "$(lan_if)" 2>/dev/null | awk '
		{
			for (i = 2; i <= NF; i++) if ($i == "via") next
			p = $1
			if (p == "" || p == "default" || p == "local" || p == "unreachable" ||
			    p == "prohibit" || p == "blackhole" || p == "anycast" ||
			    p == "multicast" || p == "throw" || p == "nat" ||
			    p == "::/0" || p == "::1" || p == "::1/128") next
			tl = tolower(p)
			if (tl ~ /^fe[89ab][0-9a-f]:/ || tl ~ /^ff[0-9a-f][0-9a-f]:/) next
			if (tl ~ /^[0-9a-f:]+(\/[0-9]+)?$/ && index(tl, ":") > 0) {
				if (index(tl, "/") == 0) tl = tl "/128"
				if (!seen[tl]++) print tl
			}
		}
	'
}

lan_ipv6_overlap() {
	[ -n "$1" ] || return 0
	lan_ipv6_prefixes | sbh ipv6-overlap "$1"
}

ipv6_probe_caps() {
	which ip6tables >/dev/null 2>&1 || { echo "缺少 ip6tables 命令"; return 1; }
	ip -6 rule show >/dev/null 2>&1 || { echo "内核不支持 ip -6 rule"; return 1; }
	ip -6 route show >/dev/null 2>&1 || { echo "内核不支持 ip -6 route"; return 1; }
	modprobe ip6table_mangle 2>/dev/null || :
	modprobe xt_TPROXY 2>/dev/null || :
	modprobe nf_tproxy_ipv6 2>/dev/null || :
	modprobe ip6t_REJECT 2>/dev/null || :

	ipset destroy SINGBOX_PROBE6 2>/dev/null || :
	if ! ipset create SINGBOX_PROBE6 hash:ip family inet6 -exist 2>/dev/null; then
		echo "ipset 不支持 IPv6（family inet6）"
		return 1
	fi

	_probe_ok=1
	ip6tables -t mangle -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t mangle -X SINGBOX_PROBE6 2>/dev/null || :
	if ip6tables -t mangle -N SINGBOX_PROBE6 2>/dev/null &&
		ip6tables -t mangle -A SINGBOX_PROBE6 -m addrtype --dst-type LOCAL -j RETURN 2>/dev/null &&
		ip6tables -t mangle -A SINGBOX_PROBE6 -m set --match-set SINGBOX_PROBE6 src -j RETURN 2>/dev/null &&
		ip6tables -t mangle -A SINGBOX_PROBE6 -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j RETURN 2>/dev/null &&
		ipt6_tproxy SINGBOX_PROBE6 -A tcp 2>/dev/null &&
		ipt6_tproxy SINGBOX_PROBE6 -A udp 2>/dev/null; then
		_probe_ok=0
	fi
	ip6tables -t mangle -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t mangle -X SINGBOX_PROBE6 2>/dev/null || :
	ipset destroy SINGBOX_PROBE6 2>/dev/null || :
	if [ "$_probe_ok" != 0 ]; then
		echo "内核或 ip6tables 不支持 IPv6 TPROXY / addrtype / ipset / mark"
		return 1
	fi

	modprobe ip6table_nat 2>/dev/null || :
	_nat_ok=1
	ip6tables -t nat -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t nat -X SINGBOX_PROBE6 2>/dev/null || :
	if ip6tables -t nat -N SINGBOX_PROBE6 2>/dev/null &&
		ip6tables -t nat -A SINGBOX_PROBE6 -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT6" 2>/dev/null &&
		ip6tables -t nat -A SINGBOX_PROBE6 -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT6" 2>/dev/null; then
		_nat_ok=0
	fi
	ip6tables -t nat -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t nat -X SINGBOX_PROBE6 2>/dev/null || :
	if [ "$_nat_ok" = 0 ]; then
		printf 'nat-redirect'
		return 0
	fi

	_rej_ok=1
	ip6tables -t filter -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t filter -X SINGBOX_PROBE6 2>/dev/null || :
	if ip6tables -t filter -N SINGBOX_PROBE6 2>/dev/null &&
		ip6tables -t filter -A SINGBOX_PROBE6 -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j RETURN 2>/dev/null &&
		ip6tables -t filter -A SINGBOX_PROBE6 -m addrtype --dst-type LOCAL -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null &&
		ip6tables -t filter -A SINGBOX_PROBE6 -m addrtype --dst-type LOCAL -p tcp --dport 53 -j REJECT --reject-with tcp-reset 2>/dev/null; then
		_rej_ok=0
	fi
	ip6tables -t filter -F SINGBOX_PROBE6 2>/dev/null || :
	ip6tables -t filter -X SINGBOX_PROBE6 2>/dev/null || :
	if [ "$_rej_ok" = 0 ]; then
		printf 'reject-local'
		return 0
	fi
	echo "内核缺少 ip6table_nat（REDIRECT）且缺少 ip6t_REJECT（REJECT），无法安全劫持 IPv6 DNS"
	return 1
}

del_jumps_cmd() {
	_cmd=$1
	_tbl=$2
	_chn=$3
	_tgt=$4
	"$_cmd" -t "$_tbl" -S "$_chn" 2>/dev/null | grep -- "-j $_tgt\$" | sed 's/^-A /-D /' |
		while IFS= read -r _rule; do
			(
				set -f
				# shellcheck disable=SC2086
				set -- $_rule
				"$_cmd" -t "$_tbl" "$@" 2>/dev/null
			)
		done
}

stage_cn_set() (
	_cn_name=$1
	_cn_family=$2
	_cn_file=$RULES_DIR/$3
	_cn_input=$RUN_DIR/cn.restore
	[ -s "$_cn_file" ] || { set_error "大陆 IP 绕过缺少规则集：$_cn_file"; return 1; }
	if ! sbh cn-restore "$_cn_name" "$_cn_family" "$_cn_file" > "$_cn_input" 2>/dev/null || ! ipset create "$_cn_name" hash:net family "$_cn_family" ||
		! ipset restore -exist < "$_cn_input"; then
		rm -f "$_cn_input"
		set_error "大陆 IP 绕过无法载入 $_cn_file，请检查网段、地址族及内核 ipset 支持"
		return 1
	fi
	rm -f "$_cn_input"
)

discard_cn_stage() {
	ipset destroy SINGBOX_CN4_NEW 2>/dev/null || :
	ipset destroy SINGBOX_CN6_NEW 2>/dev/null || :
	rm -f "$RUN_DIR/cn.restore"
}

prepare_cn_sets() {
	[ "$1" = 1 ] || return 0
	discard_cn_stage
	if ! stage_cn_set SINGBOX_CN4_NEW inet skk-ip-china.json ||
		{ [ "$2" = 1 ] && ! stage_cn_set SINGBOX_CN6_NEW inet6 skk-ip-china-ipv6.json; }; then
		: > "$CN_RETRY_FILE"
		discard_cn_stage
		return 1
	fi
	return 0
}

cn_bypass_rule() {
	_cn_excluded_cidr=${5:-}
	if [ -n "$_cn_excluded_cidr" ]; then
		"$1" "$2" "$3" ! -d "$_cn_excluded_cidr" -m set --match-set "$4" dst -j RETURN
	else
		"$1" "$2" "$3" -m set --match-set "$4" dst -j RETURN
	fi
}

teardown_firewall6() {
	del_jumps_cmd ip6tables mangle PREROUTING SINGBOX_PRE6
	del_jumps_cmd ip6tables mangle OUTPUT SINGBOX_OUT6
	del_jumps_cmd ip6tables nat PREROUTING SINGBOX_DNS6
	del_jumps_cmd ip6tables filter INPUT SINGBOX_DNS6_BLK
	for _chain in SINGBOX_PRE6 SINGBOX_LAN6 SINGBOX_TP6 SINGBOX_OUT6; do
		ipt6 -F "$_chain" 2>/dev/null
	done
	for _chain in SINGBOX_PRE6 SINGBOX_LAN6 SINGBOX_TP6 SINGBOX_OUT6; do
		ipt6 -X "$_chain" 2>/dev/null
	done
	ip6tables -t nat -F SINGBOX_DNS6 2>/dev/null
	ip6tables -t nat -X SINGBOX_DNS6 2>/dev/null
	ip6tables -t filter -F SINGBOX_DNS6_BLK 2>/dev/null
	ip6tables -t filter -X SINGBOX_DNS6_BLK 2>/dev/null
	while ip -6 rule del pref "$RULE_PREF" fwmark "$TPROXY_MARK/$MARK_MASK" lookup "$ROUTE_TABLE" 2>/dev/null; do :; done
	ip -6 route flush table "$ROUTE_TABLE" 2>/dev/null || :
	ipset destroy "$IPSET6_NAME" 2>/dev/null || :
	ipset destroy SINGBOX_CN6 2>/dev/null || :
	[ "${1:-}" = keep_cn_stage ] || { ipset destroy SINGBOX_CN6_NEW 2>/dev/null || :; }
}

teardown_firewall() {
	del_jumps_cmd iptables mangle PREROUTING SINGBOX_PRE
	del_jumps_cmd iptables mangle OUTPUT SINGBOX_OUT
	del_jumps_cmd iptables nat PREROUTING SINGBOX_DNS
	for _chain in SINGBOX_PRE SINGBOX_LAN SINGBOX_TP SINGBOX_OUT; do
		ipt -F "$_chain" 2>/dev/null
	done
	for _chain in SINGBOX_PRE SINGBOX_LAN SINGBOX_TP SINGBOX_OUT; do
		ipt -X "$_chain" 2>/dev/null
	done
	iptables -t nat -F SINGBOX_DNS 2>/dev/null
	iptables -t nat -X SINGBOX_DNS 2>/dev/null
	while ip rule del pref "$RULE_PREF" fwmark "$TPROXY_MARK/$MARK_MASK" lookup "$ROUTE_TABLE" 2>/dev/null; do :; done
	ip route flush table "$ROUTE_TABLE" 2>/dev/null || :

	teardown_firewall6 "${1:-}"

	# 等 IPv4 与 IPv6 规则全部拆完后再销毁 ipset（SINGBOX_MACS 被双栈共享）。
	ipset destroy "$IPSET_NAME" 2>/dev/null || :
	ipset destroy "$MAC_IPSET" 2>/dev/null || :
	ipset destroy SINGBOX_CN4 2>/dev/null || :
	if [ "${1:-}" != keep_cn_stage ]; then
		ipset destroy SINGBOX_CN4_NEW 2>/dev/null || :
		rm -f "$RUN_DIR/cn.restore"
	fi
}

apply_firewall() {
	_apply_cn=$1
	_apply_ipv6=$2
	_fakeip4=$(sbh cfg "$RUN_CONFIG" fakeip4 2>/dev/null)
	_lan=$(lan_if)
	_self=$(setting_get singbox_self)
	_fakeip6=
	_dns6_mode=disabled
	_lan_pfxs=
	if [ "$_apply_ipv6" = 1 ]; then
		_fakeip6=$(sbh cfg "$RUN_CONFIG" fakeip6 2>/dev/null)
		if run_has_inbound dns-in-v6; then
			_dns6_mode=nat-redirect
		else
			_dns6_mode=reject-local
		fi
		[ -z "$(lan_ipv6_overlap "$_fakeip6")" ] || return 1
		_lan_pfxs=$(lan_ipv6_prefixes)
	fi

	teardown_firewall keep_cn_stage
	if [ "$_apply_cn" = 1 ]; then
		ipset rename SINGBOX_CN4_NEW SINGBOX_CN4 || return 1
		if [ "$_apply_ipv6" = 1 ]; then
			ipset rename SINGBOX_CN6_NEW SINGBOX_CN6 || return 1
		fi
	else
		discard_cn_stage
	fi
	# IPv6 模块已由本次开机内先行的 ipv6_probe_caps 加载。
	modprobe xt_TPROXY 2>/dev/null || :

	ipset create "$IPSET_NAME" hash:ip -exist || return 1
	ipset create "$MAC_IPSET" hash:mac -exist || return 1
	if [ "$_apply_ipv6" = 1 ]; then
		ipset create "$IPSET6_NAME" hash:ip family inet6 -exist || return 1
	fi
	valid_clients | while IFS= read -r _c; do
		if is_mac "$_c"; then
			ipset add "$MAC_IPSET" "$_c" -exist || exit 1
		elif is_ipv4 "$_c"; then
			ipset add "$IPSET_NAME" "$_c" -exist || exit 1
		elif [ "$_apply_ipv6" = 1 ]; then
			ipset add "$IPSET6_NAME" "$_c" -exist || exit 1
		fi
	done || return 1

	ip rule add fwmark "$TPROXY_MARK/$MARK_MASK" lookup "$ROUTE_TABLE" pref "$RULE_PREF" || return 1
	ip route replace local default dev lo table "$ROUTE_TABLE" || return 1

	ipt -N SINGBOX_TP || return 1
	ipt -A SINGBOX_TP -p tcp -j TPROXY --on-port "$TPROXY_PORT" --tproxy-mark "$TPROXY_MARK/$MARK_MASK" || return 1
	ipt -A SINGBOX_TP -p udp -j TPROXY --on-port "$TPROXY_PORT" --tproxy-mark "$TPROXY_MARK/$MARK_MASK" || return 1

	ipt -N SINGBOX_LAN || return 1
	# DNS 交给 nat 表的 SINGBOX_DNS（REDIRECT 到 dns-in），这里放行。
	ipt -A SINGBOX_LAN -p udp --dport 53 -j RETURN || return 1
	ipt -A SINGBOX_LAN -p tcp --dport 53 -j RETURN || return 1
	for _net in $RESERVED_NETS; do
		ipt -A SINGBOX_LAN -d "$_net" -j RETURN || return 1
	done
	if [ "$_apply_cn" = 1 ]; then
		cn_bypass_rule ipt -A SINGBOX_LAN SINGBOX_CN4 || return 1
	fi
	ipt -A SINGBOX_LAN -j SINGBOX_TP || return 1

	ipt -N SINGBOX_PRE || return 1
	# sing-box 发给路由器本机进程的回包也走 lo，且可能被 Tailscale 的 CONNMARK restore 还原成 TPROXY 标记；
	# 目的地址是本机的包一律放行，只把路由器自身发往外部的连接交给 TPROXY。
	ipt -A SINGBOX_PRE -i lo -m addrtype --dst-type LOCAL -j RETURN || return 1
	ipt -A SINGBOX_PRE -i lo -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j SINGBOX_TP || return 1
	# 即使设备只按 IPv6 选中，经 IPv6 DNS 拿到 Fake-IP v4 后也必须能进入 TPROXY，防止黑洞。
	if [ -n "$_fakeip4" ]; then
		ipt -A SINGBOX_PRE -i "$_lan" -d "$_fakeip4" -j SINGBOX_TP || return 1
	fi
	ipt -A SINGBOX_PRE -i "$_lan" -m set --match-set "$IPSET_NAME" src -j SINGBOX_LAN || return 1
	ipt -A SINGBOX_PRE -i "$_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_LAN || return 1
	ipt -I PREROUTING 1 -j SINGBOX_PRE || return 1

	# 被接管设备发往任意地址 53 端口的 DNS → sing-box dns-in。REDIRECT 由 conntrack 还原回包源地址，
	# 不会像 TPROXY 那样绑定 <路由器IP>:53 而抢走其他设备发给 dnsmasq 的查询。
	iptables -t nat -N SINGBOX_DNS || return 1
	# 发给 Tailscale（MagicDNS 100.100.100.100、tailnet 内的 DNS）的查询不劫持。
	iptables -t nat -A SINGBOX_DNS -d 100.64.0.0/10 -j RETURN || return 1
	iptables -t nat -A SINGBOX_DNS -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1
	iptables -t nat -A SINGBOX_DNS -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1
	iptables -t nat -I PREROUTING 1 -i "$_lan" -m set --match-set "$IPSET_NAME" src -j SINGBOX_DNS || return 1
	iptables -t nat -I PREROUTING 2 -i "$_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_DNS || return 1

	if [ "$_self" = 1 ]; then
		ipt -N SINGBOX_OUT || return 1
		# 已带标记的包不碰：sing-box 自己（default_mark）、Tailscale（0x80000）、其他插件。
		ipt -A SINGBOX_OUT -m mark ! --mark 0/$MARK_MASK -j RETURN || return 1
		# 发往本机地址的包不碰：sing-box 透明 socket 的回包（如 SYN-ACK）目的是路由器自己的 WAN IP，
		# 再打标记会被送回 TPROXY 形成回环。
		ipt -A SINGBOX_OUT -m addrtype --dst-type LOCAL -j RETURN || return 1
		# dnsmasq 的上游查询直连，否则 sing-box 的 DNS 劫持会把它送回 dnsmasq 形成回环。
		ipt -A SINGBOX_OUT -p udp --dport 53 -j RETURN || return 1
		ipt -A SINGBOX_OUT -p tcp --dport 53 -j RETURN || return 1
		for _net in $RESERVED_NETS; do
			ipt -A SINGBOX_OUT -d "$_net" -j RETURN || return 1
		done
		if [ "$_apply_cn" = 1 ]; then
			cn_bypass_rule ipt -A SINGBOX_OUT SINGBOX_CN4 "$_fakeip4" || return 1
		fi
		ipt -A SINGBOX_OUT -p tcp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
		ipt -A SINGBOX_OUT -p udp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
		ipt -I OUTPUT 1 -j SINGBOX_OUT || return 1
	fi

	if [ "$_apply_ipv6" = 1 ]; then
		ip -6 rule add fwmark "$TPROXY_MARK/$MARK_MASK" lookup "$ROUTE_TABLE" pref "$RULE_PREF" || return 1
		ip -6 route replace local default dev lo table "$ROUTE_TABLE" || return 1

		ipt6 -N SINGBOX_TP6 || return 1
		ipt6_tproxy SINGBOX_TP6 -A tcp || return 1
		ipt6_tproxy SINGBOX_TP6 -A udp || return 1

		ipt6 -N SINGBOX_LAN6 || return 1
		ipt6 -A SINGBOX_LAN6 -d "$TAILSCALE_NET6" -j RETURN || return 1
		ipt6 -A SINGBOX_LAN6 -p udp --dport 546 -j RETURN || return 1
		ipt6 -A SINGBOX_LAN6 -p udp --dport 547 -j RETURN || return 1
		if [ "$_dns6_mode" = nat-redirect ]; then
			ipt6 -A SINGBOX_LAN6 -p udp --dport 53 -j RETURN || return 1
			ipt6 -A SINGBOX_LAN6 -p tcp --dport 53 -j RETURN || return 1
		else
			# reject-local 模式：发往路由器本机的包先放行（本机 53 端口由 filter INPUT SINGBOX_DNS6_BLK 拒绝，
			# 促使其回退 IPv4 DNS）；发往外部的 IPv6 53 端口直接走 TPROXY 进 sing-box hijack-dns。
			ipt6 -A SINGBOX_LAN6 -m addrtype --dst-type LOCAL -j RETURN || return 1
			ipt6 -A SINGBOX_LAN6 -p udp --dport 53 -j SINGBOX_TP6 || return 1
			ipt6 -A SINGBOX_LAN6 -p tcp --dport 53 -j SINGBOX_TP6 || return 1
		fi
		# Fake-IP v6 必须排在 RESERVED_NETS6（含 fc00::/7）之前接管。
		if [ -n "$_fakeip6" ]; then
			ipt6 -A SINGBOX_LAN6 -d "$_fakeip6" -j SINGBOX_TP6 || return 1
		fi
		if [ "$_dns6_mode" = nat-redirect ]; then
			ipt6 -A SINGBOX_LAN6 -m addrtype --dst-type LOCAL -j RETURN || return 1
		fi
		for _pfx in $_lan_pfxs; do
			ipt6 -A SINGBOX_LAN6 -d "$_pfx" -j RETURN || return 1
		done
		for _net in $RESERVED_NETS6; do
			ipt6 -A SINGBOX_LAN6 -d "$_net" -j RETURN || return 1
		done
		if [ "$_apply_cn" = 1 ]; then
			cn_bypass_rule ipt6 -A SINGBOX_LAN6 SINGBOX_CN6 || return 1
		fi
		ipt6 -A SINGBOX_LAN6 -j SINGBOX_TP6 || return 1

		ipt6 -N SINGBOX_PRE6 || return 1
		ipt6 -A SINGBOX_PRE6 -i lo -m addrtype --dst-type LOCAL -j RETURN || return 1
		ipt6 -A SINGBOX_PRE6 -i lo -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j SINGBOX_TP6 || return 1
		# 即使设备只按 IPv4 选中，经 IPv4 DNS 拿到 Fake-IP v6 后也必须能进入 TPROXY，防止黑洞。
		if [ -n "$_fakeip6" ]; then
			ipt6 -A SINGBOX_PRE6 -i "$_lan" -d "$_fakeip6" -j SINGBOX_TP6 || return 1
		fi
		ipt6 -A SINGBOX_PRE6 -i "$_lan" -m set --match-set "$IPSET6_NAME" src -j SINGBOX_LAN6 || return 1
		ipt6 -A SINGBOX_PRE6 -i "$_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_LAN6 || return 1
		ipt6 -I PREROUTING 1 -j SINGBOX_PRE6 || return 1

		if [ "$_dns6_mode" = nat-redirect ]; then
			ip6tables -t nat -N SINGBOX_DNS6 || return 1
			ip6tables -t nat -A SINGBOX_DNS6 -d "$TAILSCALE_NET6" -j RETURN || return 1
			ip6tables -t nat -A SINGBOX_DNS6 -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT6" || return 1
			ip6tables -t nat -A SINGBOX_DNS6 -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT6" || return 1
			ip6tables -t nat -I PREROUTING 1 -i "$_lan" -m set --match-set "$IPSET6_NAME" src -j SINGBOX_DNS6 || return 1
			ip6tables -t nat -I PREROUTING 2 -i "$_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_DNS6 || return 1
		else
			ip6tables -t filter -N SINGBOX_DNS6_BLK || return 1
			# 必须优先放行带 TPROXY 标记的包：外部 IPv6 DNS 经 TPROXY 路由到本机后会进入 INPUT。
			ip6tables -t filter -A SINGBOX_DNS6_BLK -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j RETURN || return 1
			ip6tables -t filter -A SINGBOX_DNS6_BLK -m addrtype --dst-type LOCAL -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable || return 1
			ip6tables -t filter -A SINGBOX_DNS6_BLK -m addrtype --dst-type LOCAL -p tcp --dport 53 -j REJECT --reject-with tcp-reset || return 1
			ip6tables -t filter -I INPUT 1 -i "$_lan" -m set --match-set "$IPSET6_NAME" src -j SINGBOX_DNS6_BLK || return 1
			ip6tables -t filter -I INPUT 2 -i "$_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_DNS6_BLK || return 1
		fi

		if [ "$_self" = 1 ]; then
			ipt6 -N SINGBOX_OUT6 || return 1
			ipt6 -A SINGBOX_OUT6 -m mark ! --mark 0/$MARK_MASK -j RETURN || return 1
			ipt6 -A SINGBOX_OUT6 -m addrtype --dst-type LOCAL -j RETURN || return 1
			ipt6 -A SINGBOX_OUT6 -p udp --dport 53 -j RETURN || return 1
			ipt6 -A SINGBOX_OUT6 -p tcp --dport 53 -j RETURN || return 1
			ipt6 -A SINGBOX_OUT6 -p udp --dport 546 -j RETURN || return 1
			ipt6 -A SINGBOX_OUT6 -p udp --dport 547 -j RETURN || return 1
			if [ -n "$_fakeip6" ]; then
				ipt6 -A SINGBOX_OUT6 -d "$_fakeip6" -p tcp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
				ipt6 -A SINGBOX_OUT6 -d "$_fakeip6" -p udp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
			fi
			for _pfx in $_lan_pfxs; do
				ipt6 -A SINGBOX_OUT6 -d "$_pfx" -j RETURN || return 1
			done
			for _net in $RESERVED_NETS6; do
				ipt6 -A SINGBOX_OUT6 -d "$_net" -j RETURN || return 1
			done
			if [ "$_apply_cn" = 1 ]; then
				cn_bypass_rule ipt6 -A SINGBOX_OUT6 SINGBOX_CN6 || return 1
			fi
			ipt6 -A SINGBOX_OUT6 -p tcp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
			ipt6 -A SINGBOX_OUT6 -p udp -j MARK --set-xmark "$TPROXY_MARK/$MARK_MASK" || return 1
			ipt6 -I OUTPUT 1 -j SINGBOX_OUT6 || return 1
		fi
	fi

	# 让 Broadcom flow cache 丢弃旧的加速条目，新规则立即对已有流生效。
	fc flush >/dev/null 2>&1 || :
	return 0
}

cn_bypass_present() {
	_cn_on=${5:-$(setting_get singbox_cn_bypass)}
	if [ "$_cn_on" = 1 ]; then
		cn_bypass_rule "$1" -C "$2" "$4" || return 1
		if [ "${6:-$(setting_get singbox_self)}" = 1 ]; then
			_cn_fake=
			[ "$1" != ipt ] || _cn_fake=$(sbh cfg "$RUN_CONFIG" fakeip4 2>/dev/null)
			cn_bypass_rule "$1" -C "$3" "$4" "$_cn_fake" || return 1
		fi
		_cn_header=$(ipset list "$4" -terse) || return 1
		printf '%s\n' "$_cn_header" | awk '/^Number of entries: [1-9][0-9]*$/ { found=1 } END { exit !found }'
	else
		# 内核不会删除仍被 LAN 或 OUTPUT 引用的集合。
		! ipset list "$4" -terse >/dev/null 2>&1
	fi
}

firewall4_present() {
	[ -f "$RUN_CONFIG" ] || return 1
	ipt -C PREROUTING -j SINGBOX_PRE 2>/dev/null || return 1
	_check_lan=$(lan_if)
	ipt -C SINGBOX_PRE -i "$_check_lan" -m set --match-set "$IPSET_NAME" src -j SINGBOX_LAN 2>/dev/null || return 1
	ipt -C SINGBOX_PRE -i "$_check_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_LAN 2>/dev/null || return 1
	ipt -C SINGBOX_LAN -j SINGBOX_TP 2>/dev/null || return 1
	ipt -C SINGBOX_TP -p tcp -j TPROXY --on-port "$TPROXY_PORT" --tproxy-mark "$TPROXY_MARK/$MARK_MASK" 2>/dev/null || return 1
	ipt -C SINGBOX_TP -p udp -j TPROXY --on-port "$TPROXY_PORT" --tproxy-mark "$TPROXY_MARK/$MARK_MASK" 2>/dev/null || return 1
	_check_self=${2:-$(setting_get singbox_self)}
	cn_bypass_present ipt SINGBOX_LAN SINGBOX_OUT SINGBOX_CN4 "${1:-}" "$_check_self" 2>/dev/null || return 1
	for _proto in tcp udp; do
		iptables -t nat -C SINGBOX_DNS -p "$_proto" --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || return 1
	done
	_nat4=$(iptables -t nat -S PREROUTING 2>/dev/null) || return 1
	printf '%s\n' "$_nat4" | grep -Eq -- "-m set --match-set $IPSET_NAME src -j SINGBOX_DNS\$" || return 1
	printf '%s\n' "$_nat4" | grep -Eq -- "-m set --match-set $MAC_IPSET src -j SINGBOX_DNS\$" || return 1
	if [ "$_check_self" = 1 ]; then
		ipt -C OUTPUT -j SINGBOX_OUT 2>/dev/null || return 1
	elif ipt -C OUTPUT -j SINGBOX_OUT 2>/dev/null; then
		return 1
	fi
	ip rule show 2>/dev/null | grep -Eq "^$RULE_PREF:.*fwmark (0x)?10000/(0x)?ff0000.*lookup $ROUTE_TABLE" || return 1
	ip route show table "$ROUTE_TABLE" 2>/dev/null | grep -Eq '^local (default|0\.0\.0\.0/0) dev lo' || return 1
	return 0
}

firewall6_present() {
	run_has_inbound tproxy-in-v6 || return 1
	ipt6 -C PREROUTING -j SINGBOX_PRE6 2>/dev/null || return 1
	_check_lan=$(lan_if)
	ipt6 -C SINGBOX_PRE6 -i "$_check_lan" -m set --match-set "$IPSET6_NAME" src -j SINGBOX_LAN6 2>/dev/null || return 1
	ipt6 -C SINGBOX_PRE6 -i "$_check_lan" -m set --match-set "$MAC_IPSET" src -j SINGBOX_LAN6 2>/dev/null || return 1
	ipt6 -C SINGBOX_LAN6 -j SINGBOX_TP6 2>/dev/null || return 1
	ipt6_tproxy SINGBOX_TP6 -C tcp 2>/dev/null || return 1
	ipt6_tproxy SINGBOX_TP6 -C udp 2>/dev/null || return 1
	_check_self=${2:-$(setting_get singbox_self)}
	cn_bypass_present ipt6 SINGBOX_LAN6 SINGBOX_OUT6 SINGBOX_CN6 "${1:-}" "$_check_self" 2>/dev/null || return 1
	if run_has_inbound dns-in-v6; then
		for _proto in tcp udp; do
			ip6tables -t nat -C SINGBOX_DNS6 -p "$_proto" --dport 53 -j REDIRECT --to-ports "$DNS_PORT6" 2>/dev/null || return 1
		done
		_dns6=$(ip6tables -t nat -S PREROUTING 2>/dev/null) || return 1
		printf '%s\n' "$_dns6" | grep -Eq -- "-m set --match-set $IPSET6_NAME src -j SINGBOX_DNS6\$" || return 1
		printf '%s\n' "$_dns6" | grep -Eq -- "-m set --match-set $MAC_IPSET src -j SINGBOX_DNS6\$" || return 1
	else
		ip6tables -t filter -C SINGBOX_DNS6_BLK -m mark --mark "$TPROXY_MARK/$MARK_MASK" -j RETURN 2>/dev/null || return 1
		ip6tables -t filter -C SINGBOX_DNS6_BLK -m addrtype --dst-type LOCAL -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null || return 1
		ip6tables -t filter -C SINGBOX_DNS6_BLK -m addrtype --dst-type LOCAL -p tcp --dport 53 -j REJECT --reject-with tcp-reset 2>/dev/null || return 1
		_dns6=$(ip6tables -t filter -S INPUT 2>/dev/null) || return 1
		printf '%s\n' "$_dns6" | grep -Eq -- "-m set --match-set $IPSET6_NAME src -j SINGBOX_DNS6_BLK\$" || return 1
		printf '%s\n' "$_dns6" | grep -Eq -- "-m set --match-set $MAC_IPSET src -j SINGBOX_DNS6_BLK\$" || return 1
	fi
	if [ "$_check_self" = 1 ]; then
		ipt6 -C OUTPUT -j SINGBOX_OUT6 2>/dev/null || return 1
	elif ipt6 -C OUTPUT -j SINGBOX_OUT6 2>/dev/null; then
		return 1
	fi
	ip -6 rule show 2>/dev/null | grep -Eq "^$RULE_PREF:.*fwmark (0x)?10000/(0x)?ff0000.*lookup $ROUTE_TABLE" || return 1
	ip -6 route show table "$ROUTE_TABLE" 2>/dev/null | grep -Eq '^local (default|::/0) dev lo' || return 1
	_cur_pfxs=$(lan_ipv6_prefixes)
	for _pfx in $_cur_pfxs; do
		ipt6 -C SINGBOX_LAN6 -d "$_pfx" -j RETURN 2>/dev/null || return 1
	done
	_cur_pfxs_sp=$(printf '%s\n' "$_cur_pfxs" | tr '\n' ' ')
	ipt6 -S SINGBOX_LAN6 2>/dev/null | awk -v static="$TAILSCALE_NET6 $RESERVED_NETS6 :: ::1 ::ffff:0:0/96" -v cur="$_cur_pfxs_sp" '
		BEGIN {
			n = split(static, s, /[ \t]+/)
			for (i = 1; i <= n; i++) if (s[i] != "") allow[tolower(s[i])] = 1
			n = split(cur, c, /[ \t]+/)
			for (i = 1; i <= n; i++) if (c[i] != "") {
				lc = tolower(c[i])
				allow[lc] = 1
				if (lc ~ /\/128$/) allow[substr(lc, 1, length(lc) - 4)] = 1
			}
		}
		$1 == "-A" && $2 == "SINGBOX_LAN6" && $3 == "-d" && $5 == "-j" && $6 == "RETURN" && NF == 6 {
			if (!(tolower($4) in allow)) { bad = 1; exit 1 }
		}
		END { exit bad }
	' || return 1
	return 0
}

firewall_present() {
	firewall4_present "$@" || return 1
	if ipv6_enabled; then
		firewall6_present "$@" || return 1
	fi
	return 0
}

existing_firewall_present() {
	_existing_cn=0
	ipset list SINGBOX_CN4 -terse >/dev/null 2>&1 && _existing_cn=1
	_existing_self=0
	ipt -S SINGBOX_OUT >/dev/null 2>&1 && _existing_self=1
	firewall4_present "$_existing_cn" "$_existing_self" || return 1
	! run_has_inbound tproxy-in-v6 || firewall6_present "$_existing_cn" "$_existing_self"
}

# ---------------------------------------------------------------- converge --

converge() {
	_force=0
	case "${1:-}" in force|install) _force=1 ;; esac
	if [ "$(setting_get singbox_enable)" != 1 ]; then
		teardown_firewall
		stop_singbox
		apply_rmem "" || return 1
		rm -f "$CN_RETRY_FILE"
		clear_error
		return 0
	fi
	if ! singbox_pid >/dev/null; then
		teardown_firewall
	fi
	[ -x "$BIN" ] || { set_error "找不到 sing-box：$BIN"; return 1; }
	[ -x "$SBHELPER" ] || { set_error "找不到 sbhelper：$SBHELPER（请重新运行 install.sh）"; return 1; }
	[ -f "$CONFIG" ] || { set_error "找不到配置：$CONFIG（请先在页面上传）"; return 1; }

	_v6_res=$(resolve_ipv6_mode "$CONFIG")
	_v6_rc=$?
	if [ "$_v6_rc" != 0 ]; then
		[ "$_v6_rc" = 2 ] && teardown_firewall6
		set_error "$_v6_res"
		return 1
	fi
	_ipv6=${_v6_res%% *}
	_dns6_mode=${_v6_res#* }

	_cand=$RUN_CONFIG.cand.$$
	if ! _bld_err=$(build_run_config_to "$_cand" "$_ipv6" "$_dns6_mode" 2>&1); then
		rm -f "$_cand"
		set_error "无法生成运行配置 $RUN_CONFIG：$_bld_err"
		return 1
	fi
	_rmem_target=$(rmem_target) || { rm -f "$_cand"; return 1; }
	_cn_failed=0
	_use_cn_bypass=$(setting_get singbox_cn_bypass)
	if ! prepare_cn_sets "$_use_cn_bypass" "$_ipv6"; then
		_cn_failed=1
		_use_cn_bypass=0
	fi
	if ! _out=$(singbox_check "$_cand"); then
		rm -f "$_cand"
		discard_cn_stage
		set_error "sing-box check 失败：$_out"
		return 1
	fi
	if [ "$_cn_failed" = 1 ] && { [ "${1:-}" = install ] || { singbox_pid >/dev/null && existing_firewall_present; }; }; then
		rm -f "$_cand"
		return 1
	fi
	_cand_sha=$(sha256sum "$_cand" | awk '{print $1}')
	_pid=$(singbox_pid)
	if [ "$_force" != 1 ] && [ -n "$_pid" ] && cmp -s "$_cand" "$RUN_CONFIG" &&
		rmem_ready "$_pid" "$_rmem_target" "$_cand_sha"; then
		rm -f "$_cand"
	else
		_previous_run=$RUN_CONFIG.prev
		if ! rm -f "$_previous_run" || { [ -f "$RUN_CONFIG" ] && ! ln "$RUN_CONFIG" "$_previous_run"; }; then
			rm -f "$_cand"
			discard_cn_stage
			set_error "无法保留运行配置"
			return 1
		fi
		mv "$_cand" "$RUN_CONFIG" || { rm -f "$_cand" "$_previous_run"; discard_cn_stage; set_error "无法更新运行配置 $RUN_CONFIG"; return 1; }
		if ! apply_rmem "$_rmem_target"; then
			if [ -f "$_previous_run" ]; then
				mv "$_previous_run" "$RUN_CONFIG" || set_error "无法恢复运行配置"
			else
				rm -f "$RUN_CONFIG"
			fi
			discard_cn_stage
			return 1
		fi
		rm -f "$_previous_run"
		# 先拆规则再停/启进程：进程不在时规则会把被接管设备的流量送进黑洞。
		teardown_firewall keep_cn_stage
		stop_singbox
		start_singbox_run "$_rmem_target" || { teardown_firewall; apply_rmem ""; return 1; }
	fi

	if ! apply_firewall "$_use_cn_bypass" "$_ipv6"; then
		teardown_firewall
		stop_singbox
		set_error "防火墙规则写入失败"
		apply_rmem ""
		return 1
	fi
	[ "$_cn_failed" = 0 ] || return 1
	rm -f "$CN_RETRY_FILE"
	if sbh override-json "$OVERRIDE_FILE" >/dev/null; then
		clear_error
	fi
	return 0
}

restart() {
	converge force
}

# ---------------------------------------------------------------- 状态 --

redact_log() {
	# 直接读文件，避免把密钥放进进程参数。
	awk -v file="$API_SECRET_FILE" '
		BEGIN { getline key < file; close(file) }
		length(key) && index($0, key) { print "***REDACTED***"; next }
		{ print }
	' | sed -E \
		-e 's/(^|[^A-Za-z0-9_])([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd])?[=: ]+)("[^"]*"|'\''[^'\'']*'\''|[^ ,;"]+)/\1\2***REDACTED***/g' \
		-e 's/([Ii][Nn][Vv][Aa][Ll][Ii][Dd] [Cc][Rr][Ee][Dd][Ee][Nn][Tt][Ii][Aa][Ll][Ss]([^":]*":?|[: ]+)).*/\1***REDACTED***/g' \
		-e 's/(([Pp][Rr][Oo][Xx][Yy]-)?[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*([Bb][Aa][Ss][Ii][Cc]|[Bb][Ee][Aa][Rr][Ee][Rr])[[:space:]]+)[^[:space:]]+/\1***REDACTED***/g'
}

web_write() {
	# 先写临时文件再改名：页面不会读到半个 JSON。
	cat > "$WEB_DIR/$1.$$" && mv "$WEB_DIR/$1.$$" "$WEB_DIR/$1"
}

sample_status() {
	mkdir -p "$WEB_DIR" || return 0
	_pid=$(singbox_pid)
	_fw=false
	firewall_present && _fw=true
	_ipv6=0
	ipv6_enabled && _ipv6=1
	_fw6=false
	_dns6_mode=disabled
	if [ "$_ipv6" = 1 ]; then
		firewall6_present && _fw6=true
		if run_has_inbound tproxy-in-v6; then
			if run_has_inbound dns-in-v6; then
				_dns6_mode=nat-redirect
			else
				_dns6_mode=reject-local
			fi
		elif ip6tables -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j SINGBOX_DNS6$'; then
			_dns6_mode=nat-redirect
		elif ip6tables -t filter -S INPUT 2>/dev/null | grep -q -- '-j SINGBOX_DNS6_BLK$'; then
			_dns6_mode=reject-local
		fi
	fi
	override_json | sbh status --version "$VERSION" --latest "$(cut -d ' ' -f 1 "$LATEST_FILE" 2>/dev/null)" --pid "$_pid" --firewall="$_fw" \
		--ipv6 "$_ipv6" --ipv6-firewall="$_fw6" --ipv6-dns-mode "$_dns6_mode" --api-host "$(api_host)" \
		--lan-if "$(lan_if)" --clients "$(valid_clients | tr '\n' ' ' | sed 's/ $//')"

	tail -n 200 "$LOG_FILE" 2>/dev/null | strip_color | redact_log | web_write log.htm
	tail -n 50 "$EVENT_LOG" 2>/dev/null | redact_log | web_write events.htm
}

# ---------------------------------------------------------------- 页面动作 --

# 用法：api_action <一次性键> <sbh 子命令>
api_action() {
	_raw=$(setting_take "$1")
	[ -n "$_raw" ] || return 0
	_msg=$(printf '%s' "$_raw" | sbh "$2" "$(api_host)")
	[ -z "$_msg" ] || log "$_msg"
}

upload_chunk() {
	_raw=$(setting_take singbox_up)
	[ -n "$_raw" ] || return 0
	_res=$(printf '%s' "$_raw" | sbh upload-chunk 2>&1) || { log "上传：$_res"; return 0; }
	[ -n "$_res" ] || return 0
	read -r _id _total _new <<EOF
$_res
EOF
	if _msg=$(install_config "$_new"); then
		sbh upload-state "$_id" "$_total" "$_total" applied "$_msg"
	else
		sbh upload-state "$_id" "$_total" "$_total" rejected "$_msg"
	fi
	rm -rf "$UPLOAD_DIR"
}

# 配置引用、但 <目录>/rules/ 下不存在的规则集文件。
rules_missing() {
	for _p in $(sbh cfg "$1" local-rules 2>/dev/null); do
		[ -f "$2/$_p" ] || printf '%s ' "$_p"
	done
}

# 校验并替换配置，页面上传和命令行共用。stdout 输出一行结果；返回 1 表示被拒绝、当前配置不变。
install_config() {
	_v6_res=$(resolve_ipv6_mode "$1") || { echo "$_v6_res"; return 1; }
	_i_ipv6=${_v6_res%% *}
	_i_dns6=${_v6_res#* }
	_miss=$(rules_missing "$1" "$DATA_DIR")
	[ -z "$_miss" ] || { echo "缺少规则集（用 push.sh 推送）：$_miss"; return 1; }
	_cand=$RUN_CONFIG.inst.$$
	if ! _bld_err=$(build_run_config_to "$_cand" "$_i_ipv6" "$_i_dns6" "$OVERRIDE_FILE" "$1" 2>&1); then
		rm -f "$_cand"
		echo "无法生成运行配置：$_bld_err"
		return 1
	fi
	if ! _out=$(singbox_check "$_cand"); then
		rm -f "$_cand"
		echo "sing-box check 失败：$_out"
		return 1
	fi
	rm -f "$_cand"

	_had_prev=0
	[ -f "$CONFIG" ] && { cp "$CONFIG" "$DATA_DIR/config.prev.json" && chmod 600 "$DATA_DIR/config.prev.json" && _had_prev=1; }
	cp "$1" "$CONFIG.new" && chmod 600 "$CONFIG.new" && mv "$CONFIG.new" "$CONFIG" ||
		{ rm -f "$CONFIG.new"; echo "无法写入 $CONFIG"; return 1; }
	log "新配置已生效（sha256 $(sha256sum "$CONFIG" | awk '{print $1}')）"
	if _apply_msg=$(apply_new_config); then
		echo "$_apply_msg"
		return 0
	fi
	_err=$(cat "$ERROR_FILE" 2>/dev/null)
	if [ "$_had_prev" = 1 ]; then
		cp "$DATA_DIR/config.prev.json" "$CONFIG.rest" && chmod 600 "$CONFIG.rest" && mv "$CONFIG.rest" "$CONFIG"
		converge >/dev/null 2>&1 || :
		set_error "新配置启动失败（$_err），已回滚到上一版本"
		echo "新配置启动失败（$_err），已回滚到上一版本"
	else
		rm -f "$CONFIG"
		echo "$_apply_msg"
	fi
	return 1
}

# 安装包 = tar.gz：config.json + rules/（规则集文件 + manifest.json），由 push.sh 生成。
# 先在 $STAGE_DIR 解包并全部校验，通过后才替换；旧的配置和规则集保存为 config.prev.json、rules.prev/。
install_bundle() {
	rm -rf "$STAGE_DIR"
	mkdir -p "$STAGE_DIR"
	_names=$(tar -tzf "$1" 2>/dev/null) || { echo "安装包不是 tar.gz"; return 1; }
	_badname=$(printf '%s\n' "$_names" | grep -Ev '^(\./)?(config\.json|rules/?|rules/manifest\.json|rules/[A-Za-z0-9._-]+\.(json|srs))$' | head -n 1)
	[ -z "$_badname" ] || { echo "安装包里有不允许的文件：$_badname"; return 1; }
	tar -xzf "$1" -C "$STAGE_DIR" || { echo "解包失败"; return 1; }
	[ -f "$STAGE_DIR/config.json" ] || { echo "安装包里没有 config.json"; return 1; }
	_v6_res=$(resolve_ipv6_mode "$STAGE_DIR/config.json") || { echo "$_v6_res"; return 1; }
	_b_ipv6=${_v6_res%% *}
	_b_dns6=${_v6_res#* }
	_miss=$(rules_missing "$STAGE_DIR/config.json" "$STAGE_DIR")
	[ -z "$_miss" ] || { echo "安装包缺少规则集：$_miss"; return 1; }
	if [ -d "$STAGE_DIR/rules" ]; then
		_why=$(sbh manifest-check "$STAGE_DIR/rules") || { echo "$_why"; return 1; }
	fi
	_cand=$STAGE_DIR/config.run.cand
	if ! _bld_err=$(build_run_config_to "$_cand" "$_b_ipv6" "$_b_dns6" "$OVERRIDE_FILE" "$STAGE_DIR/config.json" 2>&1); then
		rm -f "$_cand"
		echo "无法生成运行配置：$_bld_err"
		return 1
	fi
	if ! _out=$(singbox_check "$_cand" "$STAGE_DIR"); then
		rm -f "$_cand"
		echo "sing-box check 失败：$_out"
		return 1
	fi
	rm -f "$_cand"

	_had_prev=0
	_had_rules=0
	[ -f "$CONFIG" ] && { cp "$CONFIG" "$DATA_DIR/config.prev.json" && chmod 600 "$DATA_DIR/config.prev.json" && _had_prev=1; }
	rm -rf "$DATA_DIR/rules.prev"
	[ -d "$RULES_DIR" ] && mv "$RULES_DIR" "$DATA_DIR/rules.prev" && _had_rules=1
	if [ -d "$STAGE_DIR/rules" ] && ! mv "$STAGE_DIR/rules" "$RULES_DIR"; then
		rm -rf "$RULES_DIR"
		[ "$_had_rules" = 1 ] && mv "$DATA_DIR/rules.prev" "$RULES_DIR"
		echo "无法写入 $RULES_DIR"
		return 1
	fi
	chmod 600 "$STAGE_DIR/config.json"
	if ! mv "$STAGE_DIR/config.json" "$CONFIG"; then
		rm -rf "$RULES_DIR"
		[ "$_had_rules" = 1 ] && mv "$DATA_DIR/rules.prev" "$RULES_DIR"
		echo "无法写入 $CONFIG"
		return 1
	fi
	log "新配置和规则集已生效（配置 sha256 $(sha256sum "$CONFIG" | awk '{print $1}')，规则集 $(ls "$RULES_DIR" 2>/dev/null | grep -cv '^manifest.json$') 个）"
	if _apply_msg=$(apply_new_config); then
		echo "$_apply_msg"
		return 0
	fi
	_err=$(cat "$ERROR_FILE" 2>/dev/null)
	rm -rf "$RULES_DIR"
	[ "$_had_rules" = 1 ] && mv "$DATA_DIR/rules.prev" "$RULES_DIR"
	if [ "$_had_prev" = 1 ]; then
		cp "$DATA_DIR/config.prev.json" "$CONFIG.rest" && chmod 600 "$CONFIG.rest" && mv "$CONFIG.rest" "$CONFIG"
		converge >/dev/null 2>&1 || :
		set_error "新配置启动失败（$_err），已回滚到上一版本"
		echo "新配置启动失败（$_err），已回滚到上一版本"
	else
		rm -f "$CONFIG"
		echo "$_apply_msg"
	fi
	return 1
}

# ---------------------------------------------------------------- 升级 --

# 结果同时写事件日志（页面可见）和 stdout（命令行可见）。
say() {
	log "$*"
	printf '%s\n' "$*"
}

installed_version() {
	"${1:-$BIN}" version 2>/dev/null | awk 'NR == 1 { print $3 }'
}

# 查询最新正式版，缓存 "<版本> <下载地址> <sha256>" 到 $LATEST_FILE。
# 失败只记日志：last_error 表示代理本身出错，查不到新版本不影响代理。
check_update() {
	# 发布信息约 300 KB，写文件再读：BusyBox ash 不能把它当参数传给 printf。
	_cu_json=$RUN_DIR/release.json
	if ! _cu_err=$(curl -fsSL -m 30 -o "$_cu_json" "$RELEASE_API" 2>&1); then
		rm -f "$_cu_json"
		say "检查更新失败：$_cu_err"
		return 1
	fi
	_cu_rel=$(sbh release < "$_cu_json" 2>&1)
	_cu_rc=$?
	rm -f "$_cu_json"
	if [ "$_cu_rc" != 0 ]; then
		say "检查更新失败：$_cu_rel"
		return 1
	fi
	printf '%s\n' "$_cu_rel" > "$LATEST_FILE.$$" && mv "$LATEST_FILE.$$" "$LATEST_FILE" || return 1
	_cu_old=$(installed_version)
	say "sing-box 最新版本 ${_cu_rel%% *}，已安装 ${_cu_old:-（无）}"
}

# 用法：upgrade_singbox [<tgz>]；不给参数时下载最新正式版并校验 sha256。
# 暂存目录每次开始和结束都清空：上次中断留下的残余不影响重跑。
upgrade_singbox() {
	rm -rf "$UPGRADE_DIR"
	mkdir -p "$UPGRADE_DIR/pkg" || return 1
	upgrade_staged "${1:-}"
	_up_rc=$?
	rm -rf "$UPGRADE_DIR"
	return "$_up_rc"
}

upgrade_staged() {
	_up_old=$(installed_version)
	# 只有旧程序升级前在运行，回滚才有意义；否则回滚会挡住一次可能修好启动的升级。
	_up_was_running=
	singbox_pid >/dev/null && _up_was_running=1
	_up_tgz=$1
	if [ -z "$_up_tgz" ]; then
		check_update || return 1
		read -r _up_ver _up_url _up_sha < "$LATEST_FILE"
		[ "$_up_old" != "$_up_ver" ] || { say "sing-box $_up_old 已是最新"; return 0; }
		_up_tgz=$UPGRADE_DIR/sing-box.tar.gz
		if ! _up_err=$(curl -fsSL -m 300 -o "$_up_tgz" "$_up_url" 2>&1); then
			say "升级失败：下载 $_up_url 失败：$_up_err"
			return 1
		fi
		[ "$(sha256sum "$_up_tgz" | awk '{print $1}')" = "$_up_sha" ] ||
			{ say "升级失败：sing-box $_up_ver 安装包 sha256 不符"; return 1; }
	fi
	tar -xzf "$_up_tgz" -C "$UPGRADE_DIR/pkg" || { say "升级失败：无法解压 $_up_tgz"; return 1; }
	set -- "$UPGRADE_DIR"/pkg/*/sing-box
	[ $# = 1 ] && [ -f "$1" ] || { say "升级失败：安装包里应有且只有一个 */sing-box"; return 1; }
	_up_new=$1
	chmod 0755 "$_up_new"
	_up_ver=$(installed_version "$_up_new")
	[ -n "$_up_ver" ] || { say "升级失败：新的 sing-box 无法在本机运行"; return 1; }
	[ "$_up_old" != "$_up_ver" ] || { say "sing-box $_up_old 已是最新"; return 0; }
	if [ -f "$RUN_CONFIG" ] && ! _up_err=$(singbox_check "$RUN_CONFIG" "$DATA_DIR" "$_up_new"); then
		say "升级失败：sing-box $_up_ver 不接受当前运行配置：$_up_err"
		return 1
	fi
	mkdir -p "$DATA_DIR/bin" || return 1
	# sing-box.prev 只保存本次被替换的程序，回滚不会换回更早的版本。
	if [ -f "$BIN" ]; then
		cp "$BIN" "$UPGRADE_DIR/prev" && mv "$UPGRADE_DIR/prev" "$BIN.prev" ||
			{ say "升级失败：无法备份 $BIN"; return 1; }
	else
		rm -f "$BIN.prev"
	fi
	# 改名替换：正在运行的旧进程保留旧 inode，不会 ETXTBSY。
	mv "$_up_new" "$BIN" || { say "升级失败：无法替换 $BIN"; return 1; }
	if [ "$(setting_get singbox_enable)" = 1 ] && ! restart; then
		_up_err=$(cat "$ERROR_FILE" 2>/dev/null)
		if [ -n "$_up_was_running" ] && [ -f "$BIN.prev" ]; then
			mv "$BIN.prev" "$BIN"
			restart >/dev/null 2>&1 || :
			set_error "升级到 $_up_ver 后启动失败（$_up_err），已回滚到 $_up_old"
		fi
		say "升级失败：sing-box $_up_ver 启动失败（$_up_err）"
		return 1
	fi
	say "sing-box 已升级 ${_up_old:-（无）} → $_up_ver"
}

apply_new_config() {
	if [ "$(setting_get singbox_enable)" != 1 ]; then
		echo "已保存（未启用）"
		return 0
	elif converge install; then
		echo "已应用"
		return 0
	else
		echo "已保存，启动失败：$(cat "$ERROR_FILE" 2>/dev/null)"
		return 1
	fi
}

# rc 调用 service-event 时是同步的；耗时动作放后台，并用锁串行化。
service_event() {
	_type=$1
	_event=$2
	[ "$_type" = restart ] || return 0
	case "$_event" in
		singbox|singboxrestart|singboxsel|singboxdelay|singboxup|singboxsecret|singboxcheck|singboxupgrade) ;;
		*) return 0 ;;
	esac
	nohup sh "$0" event "$_event" >/dev/null 2>&1 &
}

run_event() {
	lock_acquire 60 || { log "事件 $1：等待锁超时"; return 1; }
	_ev_rc=0
	case "$1" in
		singbox)
			if [ "$(setting_get singbox_enable)" != 1 ]; then
				save_override_setting >/dev/null 2>&1 || :
				converge
				_ev_rc=$?
			else
				_ovr_had=0
				[ -f "$OVERRIDE_FILE" ] && cp "$OVERRIDE_FILE" "$OVERRIDE_FILE.prev" 2>/dev/null && _ovr_had=1
				_ovr_present=0
				[ -n "$(setting_get singbox_ovr)" ] && _ovr_present=1
				if save_override_setting; then
					if converge; then
						rm -f "$OVERRIDE_FILE.prev"
						_ev_rc=0
					else
						_ev_rc=$?
						if [ "$_ovr_present" = 1 ] && [ -f "$CONFIG" ]; then
							_conv_err=$(cat "$ERROR_FILE" 2>/dev/null)
							if [ "$_ovr_had" = 1 ]; then
								mv "$OVERRIDE_FILE.prev" "$OVERRIDE_FILE"
							else
								rm -f "$OVERRIDE_FILE"
							fi
							converge >/dev/null 2>&1 || :
							set_error "新覆盖配置生效失败，已回滚：$_conv_err"
						else
							rm -f "$OVERRIDE_FILE.prev"
						fi
					fi
				else
					rm -f "$OVERRIDE_FILE.prev"
					_ev_rc=1
				fi
			fi
			;;
		singboxrestart) restart; _ev_rc=$? ;;
		singboxsel) api_action singbox_sel select-proxy; _ev_rc=$? ;;
		singboxdelay) api_action singbox_delay delay-test; _ev_rc=$? ;;
		singboxup) upload_chunk; _ev_rc=$? ;;
		singboxsecret) set_secret; _ev_rc=$? ;;
		singboxcheck) check_update >/dev/null; _ev_rc=$? ;;
		singboxupgrade) upgrade_singbox >/dev/null; _ev_rc=$? ;;
	esac
	sample_status
	lock_release
	return "$_ev_rc"
}

# ---------------------------------------------------------------- WebUI --

mount_ui() {
	. "$HELPER"
	_src=$ADDON_DIR/web/singbox.asp
	_sum=$(md5sum < "$_src" | awk '{print $1}')
	for _page in /www/user/user*.asp; do
		[ -f "$_page" ] || continue
		grep -q "$PAGE_TAG" "$_page" || continue
		[ "$(md5sum < "$_page" | awk '{print $1}')" = "$_sum" ] || rm -f "$_page"
	done
	am_get_webui_page "$_src"
	if [ "${am_webui_page:-none}" = none ]; then
		log "错误：WebUI 页面槽位已满"
		return 1
	fi
	cp "$_src" "/www/user/$am_webui_page" || return 1
	mkdir -p "$WEB_DIR"
	_live=/www/require/modules/menuTree.js
	_copy=/tmp/menuTree.js
	[ -f "$_copy" ] || cp "$_live" "$_copy" || return 1
	awk -v tab="$MENU_TAB" -v entry="{url: \"$am_webui_page\", tabName: \"$MENU_TAB\"}," '
		index($0, "tabName: \"" tab "\"") { next }
		index($0, "Tools_OtherSettings.asp") { print entry }
		{ print }
	' "$_copy" > "$_copy.singbox.$$" && mv "$_copy.singbox.$$" "$_copy" || return 1
	if mount | grep -q " on $_live "; then
		umount "$_live" || return 1
	fi
	mount -o bind "$_copy" "$_live"
}

boot() {
	# post-mount 与 services-start 都会调用：Entware/USB 还没挂上时静默退出，等下一次调用。
	[ -d "$DATA_DIR" ] || return 0
	lock_acquire 60 || return 1
	mount_ui || :
	cru a "$CRU_JOB" "* * * * * sh $ADDON_DIR/singbox.sh cron" 2>/dev/null || :
	converge
	sample_status
	lock_release
}

# 每分钟：看门狗 + 状态采样。进程退出时先拆规则（防黑洞）再尝试拉起。
cron_tick() {
	lock_acquire 5 || return 0
	rotate_file "$EVENT_LOG" 262144 65536
	if [ "$(setting_get singbox_enable)" = 1 ]; then
		if [ -f "$CN_RETRY_FILE" ] || ! _running_pid=$(singbox_pid) || ! firewall_present ||
			! _cron_rmem=$(rmem_target) || ! rmem_ready "$_running_pid" "$_cron_rmem"; then
			log "看门狗：运行状态偏离设置，重新收敛"
			converge
		fi
	elif [ -f "$RMEM_ORIGINAL" ]; then
		converge
	fi
	sample_status
	lock_release
}

firewall_hook() {
	lock_acquire 30 || return 1
	_rc=0
	if [ "$(setting_get singbox_enable)" = 1 ] && singbox_pid >/dev/null; then
		_hook6=0
		if ipv6_enabled && run_has_inbound tproxy-in-v6; then _hook6=1; fi
		_use_cn_bypass=$(setting_get singbox_cn_bypass)
		if ! prepare_cn_sets "$_use_cn_bypass" "$_hook6"; then
			_rc=1
			if existing_firewall_present; then
				sample_status
				lock_release
				return 1
			fi
			_use_cn_bypass=0
		fi
		if ! apply_firewall "$_use_cn_bypass" "$_hook6"; then
			teardown_firewall
			stop_singbox
			set_error "防火墙重建后规则写入失败"
			apply_rmem ""
			_rc=1
		fi
		if [ "$_rc" = 0 ]; then
			rm -f "$CN_RETRY_FILE"
		else
			sample_status
		fi
	fi
	lock_release
	return "$_rc"
}

shutdown() {
	lock_acquire 120 || return 1
	rm -f "$CN_RETRY_FILE"
	teardown_firewall
	stop_singbox
	apply_rmem ""
	_rc=$?
	lock_release
	return "$_rc"
}

case "${1:-}" in
	boot) boot ;;
	converge) lock_acquire 60 || exit 1; converge; _rc=$?; sample_status; lock_release; exit "$_rc" ;;
	restart) lock_acquire 60 || exit 1; restart; _rc=$?; sample_status; lock_release; exit "$_rc" ;;
	firewall) firewall_hook; exit $? ;;
	cron) cron_tick ;;
	status) sample_status ;;
	install-bundle)
		[ -f "${2:-}" ] || { echo "用法：$0 install-bundle <bundle.tgz>" >&2; exit 2; }
		lock_acquire 60 || exit 1
		_msg=$(install_bundle "$2")
		_rc=$?
		rm -rf "$STAGE_DIR"
		sample_status
		lock_release
		echo "$_msg"
		exit "$_rc"
		;;
	install-config)
		[ -f "${2:-}" ] || { echo "用法：$0 install-config <config.json>" >&2; exit 2; }
		lock_acquire 60 || exit 1
		_msg=$(install_config "$2")
		_rc=$?
		sample_status
		lock_release
		echo "$_msg"
		exit "$_rc"
		;;
	check-update | upgrade)
		[ "$1" = check-update ] || [ -z "${2:-}" ] || [ -f "$2" ] || { echo "用法：$0 upgrade [sing-box-<ver>-linux-arm64-musl.tar.gz]" >&2; exit 2; }
		lock_acquire 60 || exit 1
		if [ "$1" = check-update ]; then check_update; else upgrade_singbox "${2:-}"; fi
		_rc=$?
		sample_status
		lock_release
		exit "$_rc"
		;;
	api-info) printf 'url=http://%s:%s\nui=%s\n' "$(api_host)" "$API_PORT" "$UI_DIR" ;;
	stop) shutdown ;;
	service-event) service_event "${2:-}" "${3:-}" ;;
	event) run_event "${2:-}" ;;
	*) echo "用法：$0 boot|converge|restart|firewall|cron|status|stop|install-config <file>|install-bundle <tgz>|check-update|upgrade [tgz]|api-info|service-event <type> <event>" >&2; exit 2 ;;
esac
