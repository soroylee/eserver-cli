#!/usr/bin/env bash
# 本地 WordPress: 备份、还原、安装、删除. 用法: ./vhost.sh

set -uo pipefail

# 颜色
RC="\033[38;5;196m"
GC="\033[38;5;82m"
LG="\033[38;5;72m"
BC="\033[39;1;34m"
SB="\033[38;5;45m"
CC="\033[38;5;208m"
PC="\033[38;5;201m"
YC="\033[38;5;148m"
ED="\033[0m"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VHOST_BACKUP_DIR=$SCRIPT_DIR/sitebackup
WORDPRESS=$SCRIPT_DIR/wordpress.zip
NGINX_VHOST_CONFIG=$SCRIPT_DIR/nginx-vhost.conf
SSL_CERT_DIR=$SCRIPT_DIR/ssl
WP_CLI_BIN=$SCRIPT_DIR/wpcli

# 按本机环境修改
PHP_BIN=/Applications/EServer/childApp/php/php-8.4/bin
NGINX_BIN=/Applications/EServer/childApp/server/nginx/sbin
MYSQL_BIN_DIR=/Applications/EServer/childApp/server/mysql-8.0/bin
MYSQL_USER=root
MYSQL_USER_PASS=463888
NGINX_VHOST_ROOT=/Users/woo/wwwroot
NGINX_VHOST_CONFIG_DIR=/Applications/EServer/etc/nginx/conf/vhosts

readonly SCRIPT_VERSION="1.2"

info() { printf '%b[信息]%b %s\n' "$LG" "$ED" "$*"; }
warn() { printf '%b[警告]%b %s\n' "$YC" "$ED" "$*" >&2; }
die() { printf '%b[错误]%b %s\n' "$RC" "$ED" "$*" >&2; exit 1; }
success() { printf '%b%s%b\n' "$GC" "$*" "$ED"; }

# 这些状态给 EXIT/INT/TERM 用.
CURRENT_MODE=""
EXIT_HANDLED=0
INTERRUPTED=0
TMP_DIR=""
TMP_ZIP=""

RESTORE_STARTED=0

INSTALL_ACTIVE=0
INSTALL_SUCCESS=0
INSTALL_DOMAIN=""
INSTALL_SITE_DIR=""
INSTALL_DB_NAME=""
INSTALL_NGINX_CONF=""
INSTALL_CREATED_SITE=0
INSTALL_CREATED_DB=0
INSTALL_CREATED_CONF=0

DELETE_STARTED=0
DELETE_FINISHED=0

cleanup_tmp() {
	if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
		rm -rf -- "$TMP_DIR" || warn "清理临时目录失败:$TMP_DIR"
	fi
	TMP_DIR=""
	if [[ -n "$TMP_ZIP" && -e "$TMP_ZIP" ]]; then
		rm -f -- "$TMP_ZIP" || warn "清理临时压缩包失败:$TMP_ZIP"
	fi
	TMP_ZIP=""
}

handle_signal() {
	INTERRUPTED=1
	if [[ "$1" == "INT" ]]; then
		exit 130
	fi
	exit 143
}

delete_report() {
	if ((DELETE_FINISHED)) || ((DELETE_STARTED == 0 && INTERRUPTED == 0)); then
		return 0
	fi
	if ((DELETE_STARTED == 0)); then
		warn "删除尚未开始,未删除任何文件或数据库."
		return 0
	fi
	warn "删除未完成,已删除的内容无法由脚本恢复."
	return 0
}

on_exit() {
	local CODE=$?
	((EXIT_HANDLED)) && return 0
	EXIT_HANDLED=1
	trap - EXIT
	trap '' INT TERM

	case "$CURRENT_MODE" in
	restore)
		if ((INTERRUPTED)); then
			if ((RESTORE_STARTED)); then
				warn "恢复被中断.网站文件或数据库可能已经改了一部分,脚本不会自动恢复."
			else
				warn "恢复已取消,网站还没有被修改."
			fi
		fi
		;;
	install)
		install_cleanup "$CODE"
		;;
	delete)
		delete_report
		;;
	backup)
		if ((INTERRUPTED)); then
			warn "备份已中断.网站文件和数据库没有被修改.同名备份若已存在,仍保持原样."
		fi
		;;
	esac

	if [[ "$CURRENT_MODE" == "install" ]] && ((INTERRUPTED)) && ((INSTALL_ACTIVE == 0)); then
		warn "安装尚未创建网站目录、数据库或 Nginx 配置."
	fi

	cleanup_tmp
	exit "$CODE"
}

install_traps() {
	trap 'on_exit' EXIT
	trap 'handle_signal INT' INT
	trap 'handle_signal TERM' TERM
}

confirm() {
	local ANS
	read -r -p "$(printf '%b' "${SB}$1 [y/N] ${ED}")" ANS || return 1
	[[ "$ANS" =~ ^[Yy]$ ]]
}

require_cmd() {
	local CMD="$1" HINT="$2"
	command -v "$CMD" >/dev/null 2>&1 || die "缺少必要命令 '$CMD'.请先安装:$HINT"
}

normalize_config_paths() {
	NGINX_VHOST_ROOT="${NGINX_VHOST_ROOT%/}"
	NGINX_VHOST_CONFIG_DIR="${NGINX_VHOST_CONFIG_DIR%/}"
	VHOST_BACKUP_DIR="${VHOST_BACKUP_DIR%/}"
	PHP_BIN="${PHP_BIN%/}"
	NGINX_BIN="${NGINX_BIN%/}"
	MYSQL_BIN_DIR="${MYSQL_BIN_DIR%/}"
}

valid_domain() {
	local d="$1"
	[[ -n "$d" && "$d" != "/" && "$d" != "." && "$d" != ".." ]] || return 1
	[[ "$d" != */* && "$d" != *\\* && "$d" != *..* ]] || return 1
	[[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

domain_to_db_name() {
	local name="$1"
	name="${name//./_}"
	name="${name//-/_}"
	printf '%s' "$name"
}

is_safe_db_name() {
	local name="$1" lower
	[[ "$name" =~ ^[A-Za-z0-9_]+$ ]] || return 1
	lower="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
	case "$lower" in
	mysql | information_schema | performance_schema | sys) return 1 ;;
	esac
	return 0
}

db_names_same() {
	local a b
	a="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
	b="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
	[[ "$a" == "$b" ]]
}

check_mysql() {
	local CMD ERR
	[[ -n "$MYSQL_USER_PASS" ]] || die "请先在脚本顶部填写 MYSQL_USER_PASS."
	[[ -d "$MYSQL_BIN_DIR" ]] || die "MySQL 命令目录不存在:$MYSQL_BIN_DIR"
	for CMD in mysql mysqldump; do
		[[ -x "$MYSQL_BIN_DIR/$CMD" ]] || die "缺少可执行命令:$MYSQL_BIN_DIR/$CMD"
	done
	if ERR="$(MYSQL_PWD="$MYSQL_USER_PASS" "$MYSQL_BIN_DIR/mysql" --user="$MYSQL_USER" -e 'SELECT 1' 2>&1 >/dev/null)"; then
		success "MySQL 连接正常:$MYSQL_BIN_DIR/mysql"
	else
		die "MySQL 连接失败:$ERR.请检查 $MYSQL_BIN_DIR/mysql 以及脚本顶部的 MYSQL_USER / MYSQL_USER_PASS."
	fi
}

check_zip_tools() {
	require_cmd zip "macOS 通常已自带 zip"
	require_cmd unzip "macOS 通常已自带 unzip"
}

check_site_root() {
	[[ -d "$NGINX_VHOST_ROOT" ]] || die "网站根目录不存在:$NGINX_VHOST_ROOT"
}

check_backup_dir() {
	[[ -d "$VHOST_BACKUP_DIR" ]] || die "备份目录不存在:$VHOST_BACKUP_DIR"
}

check_php_wpcli() {
	[[ -x "$PHP_BIN/php" ]] || die "PHP 不存在:$PHP_BIN/php"
	[[ -f "$WP_CLI_BIN" ]] || die "wp-cli 不存在:$WP_CLI_BIN"
}

mysql_exec() {
	MYSQL_PWD="$MYSQL_USER_PASS" "$MYSQL_BIN_DIR/mysql" --user="$MYSQL_USER" "$@"
}

db_exists() {
	local NAME="$1" OUT ERR STATUS
	is_safe_db_name "$NAME" || return 2
	ERR="$(mktemp "${TMPDIR:-/tmp}/vhost_mysql.XXXXXX")" || return 2
	OUT="$(mysql_exec -N -B -e "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${NAME}';" 2>"$ERR")"
	STATUS=$?
	if ((STATUS != 0)); then
		warn "无法查询数据库 ${NAME}:$(tr '\n' ' ' <"$ERR")"
		rm -f -- "$ERR"
		return 2
	fi
	rm -f -- "$ERR"
	if [[ -n "$OUT" ]]; then
		return 0
	fi
	return 1
}

dump_database() {
	local NAME="$1" FILE="$2"
	is_safe_db_name "$NAME" || return 1
	MYSQL_PWD="$MYSQL_USER_PASS" "$MYSQL_BIN_DIR/mysqldump" --user="$MYSQL_USER" \
		--databases "$NAME" --add-drop-database --routines --events --triggers \
		--single-transaction --quick >"$FILE"
}

import_database() {
	local FILE="$1"
	mysql_exec <"$FILE"
}

create_database() {
	local NAME="$1"
	is_safe_db_name "$NAME" || return 1
	mysql_exec -e "CREATE DATABASE \`${NAME}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
}

drop_database() {
	local NAME="$1"
	is_safe_db_name "$NAME" || return 1
	mysql_exec -e "DROP DATABASE \`${NAME}\`;"
}

write_site_file() {
	local dir="$1" domain="$2" db="$3" prefix="$4" file
	file="$dir/.site"
	[[ -n "$domain" && -n "$db" ]] || return 1
	[[ "$domain" != *$'\n'* && "$db" != *$'\n'* && "$prefix" != *$'\n'* ]] || return 1
	valid_domain "$domain" || return 1
	is_safe_db_name "$db" || return 1
	[[ "$prefix" =~ ^[A-Za-z0-9_]*$ ]] || return 1
	(
		umask 077
		{
			printf 'domain=%s\n' "$domain"
			printf 'db_name=%s\n' "$db"
			printf 'table_prefix=%s\n' "$prefix"
		} >"$file"
	) || return 1
	[[ -f "$file" && ! -L "$file" && -s "$file" ]] || return 1
}

read_site_value() {
	local dir="$1" key="$2" file value
	file="$dir/.site"
	[[ -f "$file" && ! -L "$file" ]] || return 1
	value="$(read_manifest_value "$key" "$file")" || return 1
	[[ -n "$value" && "$value" != *$'\n'* ]] || return 1
	printf '%s' "$value"
}

read_manifest_value() {
	local KEY="$1" FILE="$2" LINE
	[[ -f "$FILE" ]] || return 1
	while IFS= read -r LINE || [[ -n "$LINE" ]]; do
		LINE="${LINE%$'\r'}"
		if [[ "$LINE" == "$KEY="* ]]; then
			printf '%s' "${LINE#*=}"
			return 0
		fi
	done <"$FILE"
	return 1
}

zip_entries_safe() {
	local ZIP="$1" ENTRY LIST
	[[ -f "$ZIP" ]] || return 1
	LIST="$(unzip -Z1 "$ZIP")" || return 1
	while IFS= read -r ENTRY; do
		[[ -n "$ENTRY" ]] || continue
		[[ "$ENTRY" != /* ]] || return 1
		[[ "$ENTRY" != ".." && "$ENTRY" != ../* && "$ENTRY" != */.. && "$ENTRY" != */../* ]] || return 1
	done <<<"$LIST"
	return 0
}

validate_backup_zip() {
	local ZIP="$1" ENTRIES ENTRY SIZE OK_MANIFEST=0 OK_SQL=0 OK_FILES=0
	[[ -s "$ZIP" ]] || {
		warn "ZIP 不存在或为空:$ZIP"
		return 1
	}
	unzip -t "$ZIP" >/dev/null || {
		warn "unzip -t 未通过:$ZIP"
		return 1
	}
	if ! ENTRIES="$(unzip -Z1 "$ZIP")"; then
		warn "无法列出 ZIP 内容:$ZIP"
		return 1
	fi
	while IFS= read -r ENTRY; do
		[[ -n "$ENTRY" ]] || continue
		case "$ENTRY" in
		manifest.txt) OK_MANIFEST=1 ;;
		database.sql) OK_SQL=1 ;;
		files | files/ | files/*) OK_FILES=1 ;;
		*)
			warn "ZIP 含有意外条目:$ENTRY"
			return 1
			;;
		esac
		if [[ "$ENTRY" == ".." || "$ENTRY" == ../* || "$ENTRY" == */.. || "$ENTRY" == */../* || "$ENTRY" == /* ]]; then
			warn "ZIP 含有不安全路径:$ENTRY"
			return 1
		fi
	done <<<"$ENTRIES"
	((OK_MANIFEST && OK_SQL && OK_FILES)) || {
		warn "ZIP 缺少 manifest.txt、database.sql 或 files/ 目录"
		return 1
	}
	SIZE="$(unzip -l "$ZIP" database.sql | awk '$NF == "database.sql" { print $1; found = 1 } END { if (!found) exit 1 }')" || {
		warn "无法确认 database.sql 的大小"
		return 1
	}
	[[ "$SIZE" =~ ^[0-9]+$ && "$SIZE" -gt 0 ]] || {
		warn "ZIP 内的 database.sql 为空"
		return 1
	}
	return 0
}

site_dir_disposition() {
	local domain="$1" root expected root_real site_real
	root="${NGINX_VHOST_ROOT%/}"
	expected="$root/$domain"
	valid_domain "$domain" || {
		warn "域名不是允许的单一路径:$domain"
		return 1
	}
	[[ "$expected" != "/" && "$expected" != "$root" ]] || {
		warn "网站路径不合法:$expected"
		return 1
	}
	[[ "$(dirname "$expected")" == "$root" && "$(basename "$expected")" == "$domain" ]] || {
		warn "网站路径不是网站根目录的直接子目录:$expected"
		return 1
	}
	if [[ -L "$expected" ]]; then
		warn "网站目录是符号链接,拒绝操作,避免删到或写到目录外面:$expected"
		return 1
	fi
	if [[ ! -e "$expected" ]]; then
		return 2
	fi
	[[ -d "$expected" ]] || {
		warn "网站路径不是目录:$expected"
		return 1
	}
	root_real="$(realpath "$root")" || {
		warn "无法解析网站根目录:$root"
		return 1
	}
	site_real="$(realpath "$expected")" || {
		warn "无法解析网站目录:$expected"
		return 1
	}
	if [[ "$site_real" != "$root_real/$domain" || "$(basename "$site_real")" != "$domain" ]]; then
		warn "网站目录解析后超出允许范围:$site_real"
		return 1
	fi
	return 0
}

MANIFEST_READ_ERROR=""

manifest_domain_of_zip() {
	local zip="$1" manifest line domain="" err
	MANIFEST_READ_ERROR=""
	err="$(mktemp "${TMPDIR:-/tmp}/vhost_unzip.XXXXXX")" || return 1
	if ! manifest="$(unzip -p "$zip" manifest.txt 2>"$err")"; then
		MANIFEST_READ_ERROR="$(tr '\n' ' ' <"$err")"
		rm -f -- "$err"
		return 1
	fi
	rm -f -- "$err"
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line%$'\r'}"
		if [[ "$line" == domain=* ]]; then
			domain="${line#domain=}"
			break
		fi
	done <<<"$manifest"
	[[ -n "$domain" ]] || return 1
	printf '%s' "$domain"
}

SITE_DIRS=()
SELECTED_SITE=""
SELECTED_DOMAIN=""
DB_NAME=""

scan_sites() {
	local D
	SITE_DIRS=()
	for D in "$NGINX_VHOST_ROOT"/*/; do
		[[ -d "$D" ]] && SITE_DIRS+=("${D%/}")
	done
	((${#SITE_DIRS[@]} > 0)) || die "未在 $NGINX_VHOST_ROOT 下发现任何网站目录."

	printf '%b\n检测到以下网站:%b\n' "$CC" "$ED"
	local I
	for I in "${!SITE_DIRS[@]}"; do
		printf '%b%3d) %s%b\n' "$PC" "$((I + 1))" "$(basename "${SITE_DIRS[I]}")" "$ED"
	done
}

select_site() {
	local ANS IDX
	scan_sites
	read -r -p "$(printf '%b' "${BC}\n请输入网站序号(q 退出): ${ED}")" ANS || exit 0
	[[ "$ANS" == q || "$ANS" == Q ]] && exit 0
	[[ "$ANS" =~ ^[0-9]+$ ]] || die "输入无效,请输入数字序号."
	IDX=$((10#$ANS))
	((IDX >= 1 && IDX <= ${#SITE_DIRS[@]})) || die "序号超出范围:1-${#SITE_DIRS[@]}."
	SELECTED_SITE="${SITE_DIRS[IDX - 1]}"
	SELECTED_DOMAIN="$(basename "$SELECTED_SITE")"
	valid_domain "$SELECTED_DOMAIN" || die "网站目录名不是可用的域名:$SELECTED_DOMAIN"
	[[ "$SELECTED_SITE" == "$NGINX_VHOST_ROOT/$SELECTED_DOMAIN" ]] || die "网站路径异常:$SELECTED_SITE"
	info "已选择:$SELECTED_DOMAIN ($SELECTED_SITE)"
}

OPERATION=""
choose_operation() {
	local ANS
	printf '%b\nWordPress 站点工具 v%s%b\n' "$CC" "$SCRIPT_VERSION" "$ED"
	printf '%b请选择操作:%b\n' "$CC" "$ED"
	printf '%b  1) 备份%b\n' "$LG" "$ED"
	printf '%b  2) 还原%b\n' "$LG" "$ED"
	printf '%b  3) 创建站点%b\n' "$LG" "$ED"
	printf '%b  4) 删除网站%b\n' "$LG" "$ED"
	printf '%b  0) 退出%b\n' "$LG" "$ED"
	read -r -p "$(printf '%b' "${BC}请输入选项: ${ED}")" ANS || exit 0
	case "$ANS" in
	1) OPERATION="backup" ;;
	2) OPERATION="restore" ;;
	3) OPERATION="install" ;;
	4) OPERATION="delete" ;;
	0 | q | Q) exit 0 ;;
	*) die "无效选项:$ANS" ;;
	esac
}

do_backup() {
	local NAME FINAL_PATH SITE_DOMAIN TABLE_PREFIX SITE_URL
	local COUNT_SRC COUNT_TMP

	CURRENT_MODE="backup"
	read -r -p "$(printf '%b' "${BC}请输入备份文件名(不含 .zip;直接回车自动生成): ${ED}")" NAME || exit 0
	if [[ -z "$NAME" ]]; then
		NAME="${SELECTED_DOMAIN}_$(date +%Y%m%d_%H%M%S).zip"
		info "使用自动生成的文件名:$NAME"
	else
		[[ "$NAME" != */* && "$NAME" != *\\* && "$NAME" != *$'\n'* ]] || die "文件名不能包含路径分隔符."
		[[ "$NAME" != "." && "$NAME" != ".." ]] || die "文件名无效."
		[[ "$NAME" == *.zip ]] || NAME="${NAME}.zip"
	fi
	FINAL_PATH="$VHOST_BACKUP_DIR/$NAME"
	[[ "$(basename "$FINAL_PATH")" == "$NAME" ]] || die "备份文件名无效."

	if [[ -e "$FINAL_PATH" ]]; then
		confirm "文件已存在,是否覆盖?" || die "已取消备份,原备份文件保持不变."
	fi

	SITE_DOMAIN="$(read_site_value "$SELECTED_SITE" domain)" ||
		die "网站根目录没有可用的 .site,无法读取域名.备份已停止."
	[[ "$SITE_DOMAIN" == "$SELECTED_DOMAIN" ]] ||
		die ".site 里的域名是 $SITE_DOMAIN,与当前网站 $SELECTED_DOMAIN 不一致.备份已停止."
	DB_NAME="$(read_site_value "$SELECTED_SITE" db_name)" ||
		die "无法从 .site 读取 db_name.备份已停止."
	is_safe_db_name "$DB_NAME" || die ".site 里的数据库名不合法:$DB_NAME.备份已停止."
	TABLE_PREFIX="$(read_site_value "$SELECTED_SITE" table_prefix)" ||
		die "无法从 .site 读取 table_prefix.备份已停止."
	[[ "$TABLE_PREFIX" =~ ^[A-Za-z0-9_]*$ ]] || die "表前缀 '$TABLE_PREFIX' 含不支持的字符,备份已停止."

	SITE_URL="https://${SELECTED_DOMAIN}"

	info "网站:$SELECTED_DOMAIN"
	info "数据库:$DB_NAME"
	info "表前缀:$TABLE_PREFIX"
	info "站点地址:$SITE_URL"

	TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vhost_backup.XXXXXX")" || die "无法创建临时目录."
	mkdir -p "$TMP_DIR/files" || die "无法创建临时目录结构."

	info "正在复制网站文件(含隐藏文件)..."
	cp -Rp "$SELECTED_SITE/." "$TMP_DIR/files/" || die "复制网站文件失败,备份已停止.网站本身未被修改."
	COUNT_SRC="$(find "$SELECTED_SITE" -print | wc -l | tr -d ' ')" || die "无法统计网站文件."
	COUNT_TMP="$(find "$TMP_DIR/files" -print | wc -l | tr -d ' ')" || die "无法统计临时文件."
	[[ "$COUNT_SRC" == "$COUNT_TMP" ]] || die "复制后的文件数量与网站不一致,备份已停止."

	info "正在导出数据库..."
	dump_database "$DB_NAME" "$TMP_DIR/database.sql" || die "数据库导出失败,备份已停止.网站和已有备份未被修改."
	[[ -s "$TMP_DIR/database.sql" ]] || die "导出的数据库文件为空,备份已停止."

	{
		printf 'version=%s\n' "$SCRIPT_VERSION"
		printf 'domain=%s\n' "$SELECTED_DOMAIN"
		printf 'source_path=%s\n' "$SELECTED_SITE"
		printf 'db_name=%s\n' "$DB_NAME"
		printf 'table_prefix=%s\n' "$TABLE_PREFIX"
		printf 'site_url=%s\n' "$SITE_URL"
		printf 'created_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
	} >"$TMP_DIR/manifest.txt" || die "写入 manifest.txt 失败."
	[[ -s "$TMP_DIR/manifest.txt" ]] || die "manifest.txt 为空."

	info "正在生成全新的临时 ZIP..."
	TMP_ZIP="$(mktemp "$VHOST_BACKUP_DIR/.vhost_backup.XXXXXX")" || die "无法创建临时 ZIP 文件."
	rm -f -- "$TMP_ZIP" || die "无法初始化临时 ZIP 文件."
	(cd "$TMP_DIR" && zip -q -r "$TMP_ZIP" manifest.txt database.sql files -x '*.DS_Store') ||
		die "生成压缩包失败.已有同名备份保持不变."

	info "正在验证 ZIP 完整性..."
	validate_backup_zip "$TMP_ZIP" || die "ZIP 完整性验证失败.已有同名备份保持不变."

	info "正在替换最终备份文件..."
	mv -f -- "$TMP_ZIP" "$FINAL_PATH" || die "替换最终备份文件失败."
	TMP_ZIP=""
	[[ -s "$FINAL_PATH" ]] || die "最终备份文件不存在或为空."

	success "备份完成:$FINAL_PATH"
	exit 0
}

do_restore() {
	local -a BACKUPS=()
	local F ANS IDX SELECTED
	local MANIFEST_DOMAIN MANIFEST_DB TABLE_PREFIX DISPOSITION=0

	CURRENT_MODE="restore"
	shopt -s nullglob
	for F in "$VHOST_BACKUP_DIR"/*.zip; do
		[[ -f "$F" && ! -L "$F" ]] && BACKUPS+=("$F")
	done
	shopt -u nullglob
	((${#BACKUPS[@]} > 0)) || die "备份目录下没有 .zip 备份文件:$VHOST_BACKUP_DIR"

	printf '%b\n请选择要还原的备份文件:%b\n' "$CC" "$ED"
	for IDX in "${!BACKUPS[@]}"; do
		printf '%b%3d) %s (%s bytes)%b\n' "$PC" "$((IDX + 1))" "$(basename "${BACKUPS[IDX]}")" \
			"$(wc -c <"${BACKUPS[IDX]}" | tr -d ' ')" "$ED"
	done

	read -r -p "$(printf '%b' "${BC}\n请输入备份序号(q 退出): ${ED}")" ANS || exit 0
	[[ "$ANS" == q || "$ANS" == Q ]] && exit 0
	[[ "$ANS" =~ ^[0-9]+$ ]] || die "输入无效,请输入数字序号."
	IDX=$((10#$ANS))
	((IDX >= 1 && IDX <= ${#BACKUPS[@]})) || die "序号超出范围:1-${#BACKUPS[@]}."
	SELECTED="${BACKUPS[IDX - 1]}"

	info "正在验证备份包..."
	validate_backup_zip "$SELECTED" || die "备份 ZIP 验证失败:$SELECTED"

	TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vhost_restore.XXXXXX")" || die "无法创建临时目录."
	unzip -q "$SELECTED" -d "$TMP_DIR" || die "解压备份失败:$SELECTED"
	[[ -f "$TMP_DIR/manifest.txt" ]] || die "备份包缺少 manifest.txt."
	[[ -s "$TMP_DIR/database.sql" ]] || die "备份包缺少 database.sql 或文件为空."
	[[ -d "$TMP_DIR/files" ]] || die "备份包缺少网站文件目录 files."
	[[ -f "$TMP_DIR/files/wp-load.php" || -f "$TMP_DIR/files/wordpress/wp-load.php" ]] ||
		die "备份包缺少 WordPress 核心文件 wp-load.php."

	if ! MANIFEST_DOMAIN="$(read_manifest_value domain "$TMP_DIR/manifest.txt")"; then
		die "备份清单缺少 domain."
	fi
	if ! MANIFEST_DB="$(read_manifest_value db_name "$TMP_DIR/manifest.txt")"; then
		die "备份清单缺少 db_name."
	fi
	[[ -n "$MANIFEST_DOMAIN" ]] || die "备份清单的 domain 为空."
	[[ -n "$MANIFEST_DB" ]] || die "备份清单的 db_name 为空."
	valid_domain "$MANIFEST_DOMAIN" || die "备份清单中的域名不合法:$MANIFEST_DOMAIN"
	is_safe_db_name "$MANIFEST_DB" || die "备份清单中的数据库名不合法:$MANIFEST_DB"
	[[ "$MANIFEST_DOMAIN" == "$SELECTED_DOMAIN" ]] ||
		die "这份备份属于 $MANIFEST_DOMAIN,不能用来恢复当前网站 $SELECTED_DOMAIN."

	site_dir_disposition "$SELECTED_DOMAIN"
	DISPOSITION=$?
	((DISPOSITION == 0)) || die "目标网站目录无法覆盖,已停止:$SELECTED_SITE"

	printf '%b\n还原信息:%b\n' "$CC" "$ED"
	printf '%b  备份文件:%b %b%s%b\n' "$LG" "$ED" "$PC" "$SELECTED" "$ED"
	printf '%b  网站目录:%b %b%s%b\n' "$LG" "$ED" "$PC" "$SELECTED_SITE" "$ED"
	printf '%b  数据库:%b %b%s%b\n' "$LG" "$ED" "$PC" "$MANIFEST_DB" "$ED"
	warn "继续后会用备份里的文件覆盖这个网站,并按 database.sql 导入数据库.失败时只提示原因,不会自动恢复."
	read -r -p "$(printf '%b' "${SB}确认还原?请输入 yes 继续: ${ED}")" ANS || die "已取消还原,网站还没有被修改."
	[[ "$ANS" == "yes" ]] || die "已取消还原,网站还没有被修改."

	RESTORE_STARTED=1
	info "正在恢复网站文件..."
	[[ "$SELECTED_SITE" == "$NGINX_VHOST_ROOT/$SELECTED_DOMAIN" ]] || die "网站路径异常,已停止:$SELECTED_SITE"
	rm -rf -- "$SELECTED_SITE" || die "无法移除当前网站目录:$SELECTED_SITE"
	mkdir -p -- "$SELECTED_SITE" || die "无法创建网站目录:$SELECTED_SITE"
	cp -Rp "$TMP_DIR/files/." "$SELECTED_SITE/" || die "恢复网站文件失败:$SELECTED_SITE"
	[[ -f "$SELECTED_SITE/wp-load.php" || -f "$SELECTED_SITE/wordpress/wp-load.php" ]] ||
		die "恢复后的网站缺少 wp-load.php."
	if [[ ! -f "$SELECTED_SITE/.site" ]]; then
		TABLE_PREFIX="$(read_manifest_value table_prefix "$TMP_DIR/manifest.txt" || true)"
		[[ "$TABLE_PREFIX" =~ ^[A-Za-z0-9_]+$ ]] || TABLE_PREFIX="wp_"
		write_site_file "$SELECTED_SITE" "$MANIFEST_DOMAIN" "$MANIFEST_DB" "$TABLE_PREFIX" ||
			die "备份里没有 .site,补写失败."
	fi

	info "正在导入数据库..."
	import_database "$TMP_DIR/database.sql" || die "导入数据库失败:$MANIFEST_DB"

	success "还原完成:$SELECTED_DOMAIN"
	info "网站目录:$SELECTED_SITE"
	info "数据库:$MANIFEST_DB"
	exit 0
}

install_cleanup() {
	local removed=0
	((INSTALL_ACTIVE)) || return 0
	((INSTALL_SUCCESS)) && return 0

	warn "安装未完成,只清理本次创建的资源.安装前已经存在的目录、数据库和配置不会删除."
	if ((INSTALL_CREATED_CONF)) && [[ -n "$INSTALL_NGINX_CONF" ]]; then
		if [[ "$INSTALL_NGINX_CONF" == "$NGINX_VHOST_CONFIG_DIR/$INSTALL_DOMAIN.conf" ]]; then
			rm -f -- "$INSTALL_NGINX_CONF" || warn "删除 Nginx 配置失败:$INSTALL_NGINX_CONF"
			removed=1
		else
			warn "拒绝清理意外的 Nginx 配置路径:$INSTALL_NGINX_CONF"
		fi
	fi
	if ((INSTALL_CREATED_DB)) && [[ -n "$INSTALL_DB_NAME" ]]; then
		if is_safe_db_name "$INSTALL_DB_NAME"; then
			drop_database "$INSTALL_DB_NAME" || warn "删除数据库失败:$INSTALL_DB_NAME"
			removed=1
		else
			warn "拒绝清理意外的数据库名:$INSTALL_DB_NAME"
		fi
	fi
	if ((INSTALL_CREATED_SITE)) && [[ -n "$INSTALL_SITE_DIR" ]]; then
		if [[ "$INSTALL_SITE_DIR" == "$NGINX_VHOST_ROOT/$INSTALL_DOMAIN" && -n "$INSTALL_DOMAIN" ]]; then
			rm -rf -- "$INSTALL_SITE_DIR" || warn "删除网站目录失败:$INSTALL_SITE_DIR"
			removed=1
		else
			warn "拒绝清理意外的网站路径:$INSTALL_SITE_DIR"
		fi
	fi
	if ((removed)); then
		warn "本次创建的资源已尝试清理.如果上面有删除失败,请按路径人工处理."
	fi
	return 0
}

nginx_eserver() {
	local prefix conf
	prefix="$(dirname "$NGINX_BIN")"
	conf="$(dirname "$NGINX_VHOST_CONFIG_DIR")/nginx.conf"
	[[ -x "$NGINX_BIN/nginx" ]] || return 127
	[[ -f "$conf" ]] || return 127
	"$NGINX_BIN/nginx" -p "$prefix" -c "$conf" "$@"
}

install_wordpress() {
	local DOMAIN SITE_DIR CONFIG_TARGET WP_DIR WP_CONFIG ADMIN_PASS DB_STATUS
	local GLOB_DOT=0 GLOB_NULL=0 NGINX_OUT

	CURRENT_MODE="install"
	read -r -p "$(printf '%b' "${BC}请输入域名: ${ED}")" DOMAIN || exit 0
	valid_domain "$DOMAIN" || die "域名格式无效:$DOMAIN"
	[[ -f "$WORDPRESS" ]] || die "WordPress 源码包不存在:$WORDPRESS"
	[[ -f "$NGINX_VHOST_CONFIG" ]] || die "Nginx 配置模板不存在:$NGINX_VHOST_CONFIG"
	check_php_wpcli
	[[ -d "$NGINX_VHOST_CONFIG_DIR" ]] || die "Nginx 配置目录不存在:$NGINX_VHOST_CONFIG_DIR"

	zip_entries_safe "$WORDPRESS" || die "WordPress 压缩包无法读取,或含有不安全路径,已停止."

	DB_NAME="$(domain_to_db_name "$DOMAIN")"
	is_safe_db_name "$DB_NAME" || die "生成的数据库名不合法:$DB_NAME"

	SITE_DIR="$NGINX_VHOST_ROOT/$DOMAIN"
	CONFIG_TARGET="$NGINX_VHOST_CONFIG_DIR/$DOMAIN.conf"
	[[ ! -e "$SITE_DIR" && ! -L "$SITE_DIR" ]] || die "网站目录已存在,停止安装:$SITE_DIR"
	[[ ! -e "$CONFIG_TARGET" && ! -L "$CONFIG_TARGET" ]] || die "Nginx 配置已存在,停止安装:$CONFIG_TARGET"

	db_exists "$DB_NAME"
	DB_STATUS=$?
	((DB_STATUS == 2)) && die "无法判断数据库是否存在:$DB_NAME"
	((DB_STATUS == 0)) && die "数据库已存在,停止安装:$DB_NAME"

	INSTALL_ACTIVE=1
	INSTALL_DOMAIN="$DOMAIN"
	INSTALL_SITE_DIR="$SITE_DIR"
	INSTALL_DB_NAME="$DB_NAME"
	INSTALL_NGINX_CONF="$CONFIG_TARGET"

	info "正在解压 WordPress 到:$SITE_DIR"
	INSTALL_CREATED_SITE=1
	unzip -q "$WORDPRESS" -d "$SITE_DIR" || die "解压 WordPress 失败."

	if [[ -d "$SITE_DIR/wordpress" && -f "$SITE_DIR/wordpress/wp-config-sample.php" ]]; then
		info "正在把 WordPress 文件移动到网站根目录..."
		shopt -q dotglob && GLOB_DOT=1
		shopt -q nullglob && GLOB_NULL=1
		shopt -s dotglob nullglob
		mv "$SITE_DIR/wordpress/"* "$SITE_DIR/" || die "移动 WordPress 文件失败."
		((GLOB_DOT)) || shopt -u dotglob
		((GLOB_NULL)) || shopt -u nullglob
		rmdir "$SITE_DIR/wordpress" || die "移除临时 wordpress 目录失败."
	fi
	[[ -f "$SITE_DIR/wp-config-sample.php" ]] || die "解压结果里没有 wp-config-sample.php."
	WP_DIR="$SITE_DIR"
	WP_CONFIG="$WP_DIR/wp-config.php"

	info "正在创建数据库:$DB_NAME"
	INSTALL_CREATED_DB=1
	if ! create_database "$DB_NAME"; then
		INSTALL_CREATED_DB=0
		die "创建数据库失败:$DB_NAME"
	fi

	info "正在用 wp-cli 生成 wp-config.php..."
	"$PHP_BIN/php" "$WP_CLI_BIN" config create \
		--path="$WP_DIR" \
		--dbname="$DB_NAME" \
		--dbuser="$MYSQL_USER" \
		--dbpass="$MYSQL_USER_PASS" \
		--dbhost="localhost" \
		--skip-check \
		--allow-root || die "wp-cli 生成 wp-config.php 失败."
	[[ -s "$WP_CONFIG" ]] || die "wp-config.php 没有生成."
	success "wp-config.php 已生成:$WP_CONFIG"
	write_site_file "$SITE_DIR" "$DOMAIN" "$DB_NAME" "wp_" ||
		die "写入 .site 失败."
	success "网站信息已写入:$SITE_DIR/.site"

	info "正在复制 Nginx 配置模板到:$CONFIG_TARGET"
	INSTALL_CREATED_CONF=1
	cp "$NGINX_VHOST_CONFIG" "$CONFIG_TARGET" || die "复制 Nginx 配置失败."
	sed -i '' \
		-e "s|domain_name_template|$DOMAIN|g" \
		-e "s|vhost_root_template|$NGINX_VHOST_ROOT|g" \
		-e "s|SSL_CERT_DIR|$SSL_CERT_DIR|g" \
		"$CONFIG_TARGET" || die "替换 Nginx 配置占位符失败."
	[[ -s "$CONFIG_TARGET" ]] || die "Nginx 配置为空."
	if grep -E -q 'domain_name_template|vhost_root_template|SSL_CERT_DIR' "$CONFIG_TARGET"; then
		die "Nginx 配置仍包含未替换的占位符."
	fi

	if [[ -x "$NGINX_BIN/nginx" ]]; then
		info "正在执行 nginx -t 配置测试..."
		if ! NGINX_OUT="$(nginx_eserver -t 2>&1)"; then
			warn "nginx -t 未通过,安装中止."
			[[ -n "$NGINX_OUT" ]] && printf '%s\n' "$NGINX_OUT" >&2
			die "Nginx 配置检测失败."
		fi
		success "nginx -t 通过."
	else
		warn "未找到 nginx 命令:$NGINX_BIN/nginx,跳过配置测试."
	fi

	ADMIN_PASS="admin"
	info "正在用 wp-cli 安装 WordPress..."
	"$PHP_BIN/php" "$WP_CLI_BIN" core install \
		--url="https://$DOMAIN" \
		--title="My Blog" \
		--admin_user="admin" \
		--admin_password="$ADMIN_PASS" \
		--admin_email="admin@$DOMAIN" \
		--skip-email \
		--path="$WP_DIR" \
		--allow-root || die "WordPress 安装失败."

	[[ -f "$SITE_DIR/index.php" && -f "$SITE_DIR/wp-load.php" ]] || die "安装后的 WordPress 核心文件不完整."
	[[ -s "$WP_CONFIG" ]] || die "安装后的 wp-config.php 不可用."

	INSTALL_SUCCESS=1
	if [[ -x "$NGINX_BIN/nginx" ]]; then
		info "正在重新加载 Nginx..."
		if ! NGINX_OUT="$(nginx_eserver -s reload 2>&1)"; then
			warn "Nginx 重新加载失败.网站已经装好,请在 EServer 里重新加载 Nginx 后再访问."
			[[ -n "$NGINX_OUT" ]] && printf '%s\n' "$NGINX_OUT" >&2
		else
			success "Nginx 已重新加载."
		fi
	else
		warn "未找到 nginx 命令:$NGINX_BIN/nginx,网站已经装好,请手动重新加载 Nginx."
	fi
	success "WordPress 安装完成:$DOMAIN"
	info "管理员账号: admin"
	info "管理员密码: admin"
	info "网站目录:$SITE_DIR"
	info "Nginx 配置:$CONFIG_TARGET"
	info "数据库:$DB_NAME"
	info "访问地址: https://$DOMAIN"
	exit 0
}

OTHER_DB_SITE=""

other_site_uses_db() {
	local domain="$1" db="$2" dir other other_db
	OTHER_DB_SITE=""
	for dir in "$NGINX_VHOST_ROOT"/*/; do
		[[ -d "$dir" ]] || continue
		other="$(basename "${dir%/}")"
		[[ "$other" == "$domain" ]] && continue
		if [[ ! -f "${dir%/}/.site" ]]; then
			if [[ -f "${dir%/}/wp-load.php" ]]; then
				OTHER_DB_SITE="$other"
				return 2
			fi
			continue
		fi
		if ! other_db="$(read_site_value "${dir%/}" db_name)"; then
			OTHER_DB_SITE="$other"
			return 2
		fi
		if db_names_same "$other_db" "$db"; then
			OTHER_DB_SITE="$other"
			return 1
		fi
	done
	return 0
}

do_delete() {
	local DOMAIN SITE_DIR CONF DB_STATUS ST ZIP MATCHED RE NGINX_OUT
	local -a ZIPS=()

	CURRENT_MODE="delete"
	DOMAIN="$SELECTED_DOMAIN"
	valid_domain "$DOMAIN" || die "域名不是允许的格式,已停止.未删除任何文件或数据库."
	SITE_DIR="$NGINX_VHOST_ROOT/$DOMAIN"
	CONF="$NGINX_VHOST_CONFIG_DIR/$DOMAIN.conf"
	[[ "$SELECTED_SITE" == "$SITE_DIR" ]] || die "所选路径与域名不一致,已停止.未删除任何文件或数据库."

	site_dir_disposition "$DOMAIN"
	ST=$?
	if ((ST == 1)); then
		die "网站目录归属检查未通过,已停止.未删除任何文件或数据库."
	fi
	if ((ST == 2)); then
		die "网站目录不存在,已停止.未删除任何文件或数据库."
	fi

	if ! DB_NAME="$(read_site_value "$SITE_DIR" db_name)"; then
		die "网站根目录没有可用的 .site,无法确认要删除的数据库.未删除任何文件或数据库."
	fi
	is_safe_db_name "$DB_NAME" ||
		die "数据库名 '$DB_NAME' 不合法或是系统库,已停止.未删除任何文件或数据库."

	other_site_uses_db "$DOMAIN" "$DB_NAME"
	ST=$?
	if ((ST == 2)); then
		die "无法读取 ${OTHER_DB_SITE} 的 .site,不能确认数据库是否被共用,已停止.未删除任何文件或数据库."
	fi
	if ((ST == 1)); then
		die "网站 ${OTHER_DB_SITE} 也在使用数据库 ${DB_NAME},已停止.未删除任何文件或数据库."
	fi

	db_exists "$DB_NAME"
	DB_STATUS=$?
	if ((DB_STATUS == 2)); then
		die "无法连接数据库或无法判断 $DB_NAME 是否存在,已停止.未删除任何文件或数据库."
	fi
	if [[ -L "$CONF" ]]; then
		die "Nginx 配置是符号链接,已停止.未删除任何文件或数据库:$CONF"
	fi

	shopt -s nullglob
	for ZIP in "$VHOST_BACKUP_DIR"/*.zip; do
		[[ -f "$ZIP" && ! -L "$ZIP" ]] || continue
		if ! MATCHED="$(manifest_domain_of_zip "$ZIP")"; then
			warn "无法确认备份归属,不删除:$ZIP"
			continue
		fi
		[[ "$MATCHED" == "$DOMAIN" ]] && ZIPS+=("$ZIP")
	done
	shopt -u nullglob

	printf '%b\n即将删除:%b\n' "$CC" "$ED"
	printf '%b  - 网站目录 %s%b\n' "$PC" "$SITE_DIR" "$ED"
	if [[ -f "$CONF" ]]; then
		printf '%b  - Nginx 配置 %s%b\n' "$PC" "$CONF" "$ED"
	else
		info "Nginx 配置不存在,跳过:$CONF"
	fi
	for ZIP in "${ZIPS[@]+"${ZIPS[@]}"}"; do
		printf '%b  - 备份 %s%b\n' "$PC" "$ZIP" "$ED"
	done
	if ((DB_STATUS == 0)); then
		printf '%b  - 数据库 %s%b\n' "$PC" "$DB_NAME" "$ED"
	else
		info "数据库不存在,跳过:$DB_NAME"
	fi
	warn "删除不能回滚.确认后脚本无法恢复已删除的文件或数据库."
	confirm "确认删除以上内容?" || die "已取消删除.未删除任何文件或数据库."
	read -r -p "$(printf '%b' "${SB}请再次输入网站域名 ${DOMAIN} 以确认删除: ${ED}")" RE ||
		die "已取消删除.未删除任何文件或数据库."
	[[ "$RE" == "$DOMAIN" ]] || die "输入的域名与所选网站不一致,已取消删除.未删除任何文件或数据库."

	DELETE_STARTED=1
	info "正在删除网站目录..."
	rm -rf -- "$SITE_DIR" || die "删除网站目录失败:$SITE_DIR"
	if [[ -f "$CONF" ]]; then
		info "正在删除 Nginx 配置..."
		rm -f -- "$CONF" || die "删除 Nginx 配置失败:$CONF"
	fi
	for ZIP in "${ZIPS[@]+"${ZIPS[@]}"}"; do
		info "正在删除备份:$ZIP"
		rm -f -- "$ZIP" || die "删除备份失败:$ZIP"
	done
	if ((DB_STATUS == 0)); then
		info "正在删除数据库:$DB_NAME"
		drop_database "$DB_NAME" || die "删除数据库失败:$DB_NAME"
	fi

	if [[ -x "$NGINX_BIN/nginx" ]]; then
		info "正在重新加载 Nginx..."
		if ! NGINX_OUT="$(nginx_eserver -s reload 2>&1)"; then
			warn "Nginx 重新加载失败.已经删掉的内容不会恢复,请在 EServer 里重新加载 Nginx."
			[[ -n "$NGINX_OUT" ]] && printf '%s\n' "$NGINX_OUT" >&2
		else
			success "Nginx 已重新加载."
		fi
	else
		warn "未找到 nginx 命令:$NGINX_BIN/nginx,已经删掉的内容不会恢复,请手动重新加载 Nginx."
	fi
	DELETE_FINISHED=1
	success "网站已删除:$DOMAIN"
	exit 0
}

main() {
	normalize_config_paths
	choose_operation
	case "$OPERATION" in
	backup)
		CURRENT_MODE="backup"
		check_site_root
		check_backup_dir
		check_mysql
		check_zip_tools
		require_cmd realpath "macOS 已自带 realpath"
		select_site
		do_backup
		;;
	restore)
		CURRENT_MODE="restore"
		check_site_root
		check_backup_dir
		check_mysql
		check_zip_tools
		require_cmd realpath "macOS 已自带 realpath"
		select_site
		do_restore
		;;
	install)
		CURRENT_MODE="install"
		check_site_root
		check_mysql
		check_zip_tools
		install_wordpress
		;;
	delete)
		CURRENT_MODE="delete"
		check_site_root
		check_backup_dir
		check_mysql
		check_zip_tools
		require_cmd realpath "macOS 已自带 realpath"
		select_site
		do_delete
		;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	install_traps
	main "$@"
fi
