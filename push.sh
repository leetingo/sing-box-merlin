#!/bin/sh
set -eu
umask 077

usage() {
	echo "用法：$0 <配置> <规则目录> <SSH 目标>" >&2
	echo "      $0 --bundle <输出.tgz> [配置] [规则目录]" >&2
	exit 2
}

OUTPUT=
if [ "${1:-}" = --bundle ]; then
	[ "$#" -ge 2 ] && [ "$#" -le 4 ] && [ -n "$2" ] || usage
	OUTPUT=$2
	shift 2
	case "$OUTPUT" in -*) OUTPUT=./$OUTPUT ;; esac
	[ ! -d "$OUTPUT" ] && [ ! -L "$OUTPUT" ] || usage
else
	[ "$#" -eq 3 ] || usage
	TARGET=$3
	case "$TARGET" in ''|-*|*[[:space:]]*) usage ;; esac
fi
CONFIG=${1:-config-router.json}
RULES=${2:-rules-router}
[ -f "$CONFIG" ] || { echo "找不到配置：$CONFIG" >&2; exit 1; }

WORK=$(mktemp -d)
TMP=
trap 'rm -rf "$WORK"; if [ -n "$TMP" ]; then rm -f "$TMP"; fi' EXIT
mkdir "$WORK/rules"
cat < "$CONFIG" > "$WORK/config.json"
# 只接受插件支持的单层路径。先检查全部路径，防止错误被管道吞掉。
jq -er -s '
	if length != 1 or (.[0] | type) != "object" then error("配置必须是单个 JSON 对象") else .[0] end
	| [.route.rule_set[]? | select(.type == "local") | .path
		| if (test("^rules/[A-Za-z0-9._-]+[.](json|srs)\\z") and . != "rules/manifest.json")
		  then ltrimstr("rules/") else error("无效的本地规则集路径") end]
	| unique | join("\n")
' "$WORK/config.json" > "$WORK/files"
: > "$WORK/hashes"
while IFS= read -r file; do
	[ -n "$file" ] || continue
	src=$RULES/$file
	[ -f "$src" ] && [ ! -L "$src" ] || { echo "规则集不是普通文件：$file" >&2; exit 1; }
	cat < "$src" > "$WORK/rules/$file"
	hash=$(sha256sum < "$WORK/rules/$file")
	hash=${hash%% *}
	if [ -f "$RULES/manifest.json" ]; then
		jq -e --arg file "$file" --arg hash "$hash" \
			'[.[] | select(.file == $file) | .sha256] == [$hash]' "$RULES/manifest.json" >/dev/null ||
			{ echo "规则集与 manifest.json 不符：$file" >&2; exit 1; }
	fi
	jq -nc --arg file "$file" --arg hash "$hash" '{file:$file, sha256:$hash}' >> "$WORK/hashes"
done < "$WORK/files"
jq -s . "$WORK/hashes" > "$WORK/rules/manifest.json"

BUNDLE=$WORK/bundle.tgz
COPYFILE_DISABLE=1 tar -C "$WORK" -czf "$BUNDLE" config.json rules
if [ -n "$OUTPUT" ]; then
	# 直接覆盖会沿用目标文件的旧权限。
	TMP=$(mktemp "$OUTPUT.XXXXXXXX")
	cat "$BUNDLE" > "$TMP"
	chmod 600 "$TMP"
	mv -f "$TMP" "$OUTPUT"
	TMP=
	exit 0
fi

# SSH_OPTS 允许调用者指定端口或连接复用选项。
# shellcheck disable=SC2086
ssh ${SSH_OPTS:-} "$TARGET" '
	set -eu
	umask 077
	if command -v mktemp >/dev/null 2>&1; then
		dir=$(mktemp -d /tmp/singbox-bundle.XXXXXXXX)
	else
		# 进程号可预测。先独占创建目录，避免沿用已有文件。
		dir=/tmp/singbox-bundle.$$
		mkdir "$dir"
	fi
	pkg=$dir/bundle.tgz
	trap "rm -f \"\$pkg\"; rmdir \"\$dir\"" EXIT
	cat > "$pkg"
	sh /jffs/addons/singbox/singbox.sh install-bundle "$pkg"
' < "$BUNDLE"
