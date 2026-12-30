#!/usr/bin/env bash
# Use the real update flow, but only temporary files, fake binaries and local downloads.
set -euo pipefail
root="$(mktemp -d -t ss2022-version-test.XXXXXXXX)"
trap 'rm -rf -- "$root"' EXIT
manager="${1:-$(dirname "$0")/../ss2022-shadowtls-manager.sh}"
source <(sed -n '/^log_info() /,/^main() {/ { /^main() {/!p; }' "$manager")
C_BLUE="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_RESET=""
MANAGER_VERSION="$(sed -n 's/^readonly MANAGER_VERSION="\(.*\)"/\1/p' "$manager")"
SS_RUST_REPO=ss STLS_REPO=stls
SS_BINARY="$root/ssserver" STLS_BINARY="$root/shadow-tls"
SS_SERVICE_NAME=ss2022.service SS_SERVICE="$root/ss.service" SS_CONFIG="$root/config.json"
STLS_SERVICE="$root/stls.service" STLS_ENV="$root/config.env"
PROJECT_INFO="$root/info.json" PROJECT_BACKUP_DIR="$root/backups"
SHORTCUT_PATH="$root/shortcut" MANAGER_UPDATE_URL=local
log="$root/log" events="$root/events"
mkdir "$PROJECT_BACKUP_DIR"
touch "$SS_SERVICE" "$SS_CONFIG" "$events"
printf '%s\n' '{"ss2022":{"installed":true,"binary_version":"v1.25.0","public_port":32660,"password":"keep"}}' > "$PROJECT_INFO"
get_manager_script_path() { echo "$root/manager"; }
shortcut_installed() { return 0; }
_fetch_remote_manager_version() { echo "$MANAGER_VERSION"; }
github_latest_tag() { echo v1.25.0; }
managed_unit() { return 0; }
restart_service() {
    echo "restart $1" >> "$events"
    [[ "$("$SS_BINARY" --version)" == 'shadowsocks 1.24.0' ]]
}
download_shadowsocks_rust() {
    echo "download $1" >> "$events"
    replace_binary "$root/new" "$SS_BINARY" "$1" .ss2022.binary_version "$2"
}
printf '#!/bin/sh\necho "shadowsocks 1.24.0"\n' > "$SS_BINARY"
printf '#!/bin/sh\necho "shadowsocks 1.25.0"\n' > "$root/new"
chmod +x "$SS_BINARY"
check_and_update_all <<< n > "$log"
grep -q '当前版本: v1.24.0' "$log" || { cat "$log"; exit 1; }
grep -q '状态: 可更新' "$log"
[[ ! -s "$events" ]]
jq -e '.ss2022 == {installed:true,binary_version:"v1.24.0",public_port:32660,password:"keep"}' "$PROJECT_INFO" >/dev/null
echo 'PASS: stale rollback metadata is corrected without modifying the node or restarting services'

if check_and_update_all <<< y > "$log" 2>&1; then exit 1; fi
[[ "$(cat "$events")" == $'download v1.25.0\nrestart ss2022.service\nrestart ss2022.service' ]]
[[ "$(info_get .ss2022.binary_version)" == v1.24.0 && "$("$SS_BINARY" --version)" == 'shadowsocks 1.24.0' ]]
: > "$events"
check_and_update_all <<< n > "$log"
grep -q '状态: 可更新' "$log"
echo 'PASS: a second rollback leaves the actual version eligible for the next update'

info_set .ss2022.binary_version null
printf '#!/bin/sh\necho "ssserver v1.25.0" >&2\n' > "$SS_BINARY"
check_and_update_all < /dev/null > "$log"
[[ "$(info_get .ss2022.binary_version)" == v1.25.0 ]]
grep -q '全部已是最新' "$log"
printf '#!/bin/sh\necho "unrecognized build 3.4.5"\n' > "$SS_BINARY"
if check_and_update_all < /dev/null > "$log" 2>&1; then exit 1; fi
grep -q '版本未知' "$log"
[[ "$(info_get .ss2022.binary_version)" == v1.25.0 && ! -s "$events" ]]
echo 'PASS: missing metadata is recovered, but unrecognized output cannot overwrite it'

printf '#!/bin/sh\necho "shadowsocks 1.24.0"\n' > "$SS_BINARY"
(
    info_set() { return 1; }
    if check_and_update_all <<< y > "$log" 2>&1; then exit 1; fi
    grep -q '记录保存失败' "$log"
    [[ ! -s "$events" ]]
)
echo 'PASS: failed metadata writes prevent a misleading success and unsafe replacement'

(
    github_latest_tag() { echo v0.2.25; }
    printf '#!/bin/sh\necho "shadow-tls 0.2.25"\n' > "$STLS_BINARY"
    chmod +x "$STLS_BINARY"
    check_component_version shadowtls stls_cur stls_latest stls_state > "$log"
    [[ "$stls_state" == 已最新 && "$(info_get .shadowtls.binary_version)" == v0.2.25 ]]
    printf '#!/bin/sh\n[ "$1" = --help ]\n' > "$STLS_BINARY"
    check_component_version shadowtls stls_cur stls_latest stls_state > "$log"
    [[ "$stls_state" == 版本未知 && "$(info_get .shadowtls.binary_version)" == v0.2.25 ]]
)
echo 'PASS: ShadowTLS metadata is reconciled only for recognized version output'

# A self-update must leave the old process before invoking any component updater.
MANAGER_VERSION=v1.0.26
_fetch_remote_manager_version() { echo v1.0.27; }
printf 'readonly MANAGER_VERSION="v1.0.26"\n' > "$root/manager"
curl() { cp "$root/next" "$5"; }
printf 'readonly MANAGER_VERSION="v1.0.26"\n' > "$root/next"
check_and_update_all <<< n > "$log"
[[ ! -s "$events" && "$(info_get .ss2022.binary_version)" == v1.25.0 ]]
if (check_and_update_all <<< y) > "$log" 2>&1; then exit 1; fi
[[ ! -s "$events" ]]
grep -q '版本不一致' "$log"
echo 'PASS: stale manager downloads abort the upgrade before any component changes'

# Run the actual entry point of the replacement with local-only test doubles.
{
    echo '#!/usr/bin/env bash'
    echo 'set -eu'
    echo 'readonly MANAGER_VERSION="v1.0.27"'
    declare -p root events SS_BINARY STLS_BINARY SS_SERVICE_NAME PROJECT_INFO PROJECT_BACKUP_DIR \
        SHORTCUT_PATH SS_SERVICE SS_CONFIG STLS_SERVICE STLS_ENV SS_RUST_REPO STLS_REPO \
        C_BLUE C_GREEN C_YELLOW C_RED C_CYAN C_RESET
    declare -f log_step log_info log_error log_warn log_ok hr info_get info_set \
        is_ss2022_installed is_shadowtls_installed shortcut_installed get_manager_script_path \
        github_latest_tag check_and_update_all
    declare -f check_component_version shadowtls_usable
    echo 'check_root() { :; }; detect_os() { :; }; detect_arch() { :; }; ensure_project_dirs() { :; }'
    echo 'press_any_key() { :; }; main_loop() { echo menu >> "$events"; }'
    echo '_fetch_remote_manager_version() { echo unexpected-query >> "$events"; }'
    echo 'update_shadowsocks_rust() { echo "new $MANAGER_VERSION $1" >> "$events"; }'
    sed -n '/^main() {/,$p' "$manager"
} > "$root/next"
(check_and_update_all <<< $'y\ny') > "$log" 2>&1
[[ "$(cat "$events")" == $'new v1.0.27 v1.25.0\nmenu' ]]
echo 'PASS: after exec only the new manager checks and applies component updates, then returns to menu'
