#!/bin/sh
# 用法：sh install.sh [sing-box-<ver>-linux-arm64-musl.tar.gz]
#   不给参数时安装 GitHub 上的最新正式版，校验 sha256；已是最新则不下载。给出本地包时安装该包（离线安装）。
#   sbhelper 来自安装包的 bin/sbhelper，先运行 ./build.sh 生成。
# 安装时保留原有的启用设置。

set -eu

SRC=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
DST=/jffs/addons/singbox
DATA_DIR=/opt/share/singbox
SCRIPTS=/jffs/scripts
MARK_START='# >>> singbox >>>'
MARK_END='# <<< singbox <<<'

fail() {
	printf '安装失败：%s\n' "$*" >&2
	exit 1
}

preflight() {
	[ "$(uname -m)" = aarch64 ] || fail "只支持 aarch64，当前 $(uname -m)"
	[ -d /opt/bin ] || fail "没有 Entware（/opt/bin 不存在）；sing-box 需要放在 USB 盘上"
	[ -f "$SRC/bin/sbhelper" ] || fail "安装包里没有 bin/sbhelper（先运行 ./build.sh）"
	[ "$(nvram get jffs2_scripts)" = 1 ] || fail "请先在 管理 → 系统 中启用 JFFS custom scripts"
}

install_helper() {
	mkdir -p "$DATA_DIR/bin"
	cp "$SRC/bin/sbhelper" "$DATA_DIR/bin/sbhelper.new"
	chmod 0755 "$DATA_DIR/bin/sbhelper.new"
	"$DATA_DIR/bin/sbhelper.new" version >/dev/null 2>&1 ||
		{ rm -f "$DATA_DIR/bin/sbhelper.new"; fail "sbhelper 无法在本机运行（需要 linux/arm64 版本）"; }
	mv "$DATA_DIR/bin/sbhelper.new" "$DATA_DIR/bin/sbhelper"
}

install_addon() {
	mkdir -p "$DST/web"
	for _f in singbox.sh install.sh uninstall.sh; do
		cp "$SRC/$_f" "$DST/$_f.new" && chmod 0755 "$DST/$_f.new" && mv "$DST/$_f.new" "$DST/$_f"
	done
	cp "$SRC/web/singbox.asp" "$DST/web/singbox.asp.new" && mv "$DST/web/singbox.asp.new" "$DST/web/singbox.asp"
}

hook_markers_paired() {
	awk -v s="$MARK_START" -v e="$MARK_END" '
		$0 == s { if (open) bad = 1; open = 1 }
		$0 == e { if (!open) bad = 1; open = 0 }
		END { exit (bad || open) ? 1 : 0 }
	' "$1"
}

# 只增删自己的 >>> singbox >>> 块；fullcone、tailscale、amtm 等第三方内容逐字保留。
ensure_hook() {
	_file=$SCRIPTS/$1
	_line=$2
	[ -f "$_file" ] || printf '#!/bin/sh\n' > "$_file"
	hook_markers_paired "$_file" || fail "$_file 中 singbox 块标记不成对，请先手工修复"
	_tmp=$_file.singbox.$$
	sed "/^$MARK_START\$/,/^$MARK_END\$/d" "$_file" > "$_tmp"
	{
		cat "$_tmp"
		[ -z "$(tail -n 1 "$_tmp")" ] || printf '\n'
		printf '%s\n%s\n%s\n' "$MARK_START" "$_line" "$MARK_END"
	} > "$_tmp.new"
	mv "$_tmp.new" "$_file"
	rm -f "$_tmp"
	chmod 0755 "$_file"
}

main() {
	preflight
	install_helper
	# 旧状态文件可能包含 API 密钥。升级失败时也必须移除。
	rm -f /tmp/var/wwwext/singbox/status.json
	install_addon
	sh "$DST/singbox.sh" upgrade ${1:+"$1"} || fail "sing-box 安装或升级失败（见上方输出）"
	_sh="sh $DST/singbox.sh"
	ensure_hook services-start "$_sh boot"
	ensure_hook post-mount "$_sh boot"
	ensure_hook firewall-start "$_sh firewall"
	ensure_hook nat-start "$_sh firewall"
	ensure_hook services-stop "$_sh stop"
	ensure_hook service-event "$_sh service-event \"\$1\" \"\$2\""
	sh "$DST/singbox.sh" boot
	_ver=$("$DATA_DIR/bin/sing-box" version | awk 'NR == 1 { print $3 }')
	if grep -q '^singbox_enable 1$' /jffs/addons/custom_settings.txt 2>/dev/null; then
		echo "安装完成：sing-box $_ver；插件已启用，已按当前设置重新收敛。"
	else
		echo "安装完成：sing-box $_ver；插件未启用。请在 WebUI 的 sing-box 页面上传配置后启用。"
	fi
}

main "$@"
