#!/bin/sh
# 幂等卸载器：停进程 → 拆规则 → 删钩子块 → 卸页面/菜单/cru → 删插件目录与设置。
# 用法：sh uninstall.sh [--purge]   --purge 同时删除 USB 上的二进制、配置、日志。

set -u
PURGE=${1:-}

DST=/jffs/addons/singbox
DATA_DIR=/opt/share/singbox
SCRIPTS=/jffs/scripts
SETTINGS=/jffs/addons/custom_settings.txt
WEB_DIR=/tmp/var/wwwext/singbox
MARK_START='# >>> singbox >>>'
MARK_END='# <<< singbox <<<'
MENU_TAB='sing-box'
PAGE_TAG='singbox-merlin-page:singbox'

fail() {
	printf '卸载失败：%s\n' "$*" >&2
	exit 1
}

hook_markers_paired() {
	awk -v s="$MARK_START" -v e="$MARK_END" '
		$0 == s { if (open) bad = 1; open = 1 }
		$0 == e { if (!open) bad = 1; open = 0 }
		END { exit (bad || open) ? 1 : 0 }
	' "$1"
}

remove_hook() {
	_file=$SCRIPTS/$1
	[ -f "$_file" ] || return 0
	grep -qx "$MARK_START" "$_file" || return 0
	hook_markers_paired "$_file" || fail "$_file 中 singbox 块标记不成对，请先手工修复"
	sed "/^$MARK_START\$/,/^$MARK_END\$/d" "$_file" > "$_file.singbox.$$" &&
		mv "$_file.singbox.$$" "$_file" && chmod 0755 "$_file" || fail "无法更新 $_file"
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

remove_settings() {
	[ -f "$SETTINGS" ] || return 0
	(umask 077 && sed "$1" "$SETTINGS" > "$SETTINGS.singbox.$$") &&
		mv "$SETTINGS.singbox.$$" "$SETTINGS" || fail "无法更新 $SETTINGS"
}

remove_settings '/^singbox_enable /d'
if [ -f "$DST/singbox.sh" ]; then
	sh "$DST/singbox.sh" stop || fail "无法停止插件或恢复接收缓冲区"
else
	del_jumps_cmd iptables mangle PREROUTING SINGBOX_PRE
	del_jumps_cmd iptables mangle OUTPUT SINGBOX_OUT
	del_jumps_cmd iptables nat PREROUTING SINGBOX_DNS
	iptables -t nat -F SINGBOX_DNS 2>/dev/null
	iptables -t nat -X SINGBOX_DNS 2>/dev/null
	for _c in SINGBOX_PRE SINGBOX_LAN SINGBOX_TP SINGBOX_OUT; do iptables -t mangle -F "$_c" 2>/dev/null; done
	for _c in SINGBOX_PRE SINGBOX_LAN SINGBOX_TP SINGBOX_OUT; do iptables -t mangle -X "$_c" 2>/dev/null; done
	while ip rule del pref 1717 fwmark 0x10000/0xff0000 lookup 1717 2>/dev/null; do :; done
	ip route flush table 1717 2>/dev/null || :

	del_jumps_cmd ip6tables mangle PREROUTING SINGBOX_PRE6
	del_jumps_cmd ip6tables mangle OUTPUT SINGBOX_OUT6
	del_jumps_cmd ip6tables nat PREROUTING SINGBOX_DNS6
	del_jumps_cmd ip6tables filter INPUT SINGBOX_DNS6_BLK
	ip6tables -t nat -F SINGBOX_DNS6 2>/dev/null
	ip6tables -t nat -X SINGBOX_DNS6 2>/dev/null
	ip6tables -t filter -F SINGBOX_DNS6_BLK 2>/dev/null
	ip6tables -t filter -X SINGBOX_DNS6_BLK 2>/dev/null
	for _c in SINGBOX_PRE6 SINGBOX_LAN6 SINGBOX_TP6 SINGBOX_OUT6; do ip6tables -t mangle -F "$_c" 2>/dev/null; done
	for _c in SINGBOX_PRE6 SINGBOX_LAN6 SINGBOX_TP6 SINGBOX_OUT6; do ip6tables -t mangle -X "$_c" 2>/dev/null; done
	while ip -6 rule del pref 1717 fwmark 0x10000/0xff0000 lookup 1717 2>/dev/null; do :; done
	ip -6 route flush table 1717 2>/dev/null || :

	ipset destroy SINGBOX_CLIENTS 2>/dev/null || :
	ipset destroy SINGBOX_CLIENTS6 2>/dev/null || :
	ipset destroy SINGBOX_MACS 2>/dev/null || :
	for name in SINGBOX_CN4 SINGBOX_CN6 SINGBOX_CN4_NEW SINGBOX_CN6_NEW; do
		ipset destroy "$name" 2>/dev/null || :
	done

	_pid=$(cat /tmp/singbox/sing-box.pid 2>/dev/null)
	case "$_pid" in
		''|*[!0-9]*) _pid= ;;
	esac
	if [ -n "$_pid" ] && [ -r "/proc/$_pid/cmdline" ] &&
		tr '\0' ' ' < "/proc/$_pid/cmdline" | grep -q 'sing-box run'; then
		kill "$_pid" 2>/dev/null
		_i=0
		while [ "$_i" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
			_i=$((_i + 1))
			sleep 1
		done
		kill -9 "$_pid" 2>/dev/null || :
	fi
fi

if [ -f /tmp/singbox/rmem.original ]; then
	_original=$(cat /tmp/singbox/rmem.original)
	case "$_original" in ''|*[!0-9]*) fail "接收缓冲区原值无效" ;; esac
	printf '%s\n' "$_original" > /proc/sys/net/core/rmem_default &&
		[ "$(cat /proc/sys/net/core/rmem_default)" = "$_original" ] || fail "无法恢复 net.core.rmem_default"
fi

for _hook in services-start post-mount firewall-start nat-start services-stop service-event; do
	remove_hook "$_hook"
done

for _page in /www/user/user*.asp; do
	[ -f "$_page" ] || continue
	grep -q "$PAGE_TAG" "$_page" && rm -f "$_page"
done
_live=/www/require/modules/menuTree.js
_copy=/tmp/menuTree.js
if [ -f "$_copy" ] && grep -q "tabName: \"$MENU_TAB\"" "$_copy"; then
	awk -v tab="$MENU_TAB" 'index($0, "tabName: \"" tab "\"") { next } { print }' "$_copy" > "$_copy.singbox.$$" &&
		mv "$_copy.singbox.$$" "$_copy" || fail "无法从菜单移除 sing-box 入口"
	if mount | grep -q " on $_live "; then
		umount "$_live" && mount -o bind "$_copy" "$_live" || fail "无法重新挂载菜单"
	fi
fi
cru d singbox_cron 2>/dev/null || :
rm -rf "$WEB_DIR" /tmp/singbox

remove_settings '/^singbox_/d'
rm -rf "$DST"
[ "$PURGE" = --purge ] && rm -rf "$DATA_DIR"
echo "卸载完成"
