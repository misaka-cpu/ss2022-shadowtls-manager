#!/usr/bin/env bash
# Exercise real config writers, backup and rollback. No real systemd or network.
set -euo pipefail
root="$(mktemp -d -t ss2022-stability-test.XXXXXXXX)"
trap 'rm -rf -- "$root"' EXIT
manager="${1:-$(dirname "$0")/../ss2022-shadowtls-manager.sh}"
source <(sed -n '/^log_info() /,/^main() {/ { /^main() {/!p; }' "$manager")
source <(sed -n '/^required_cmds_missing() {/,/^}$/p' "$(dirname "$manager")/install.sh")
C_BLUE="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_RESET=""
SCRIPT_NAME=ss2022-shadowtls-manager MANAGER_VERSION=test
PROJECT_ROOT="$root" PROJECT_ETC="$root/etc" PROJECT_BACKUP_DIR="$root/backup"
PROJECT_INFO="$PROJECT_ETC/info.json" SHORTCUT_PATH="$root/shortcut"
SS_SERVICE_NAME=ss2022.service STLS_SERVICE_NAME=shadowtls.service
SS_SERVICE="$root/$SS_SERVICE_NAME" STLS_SERVICE="$root/$STLS_SERVICE_NAME"
SS_DIR="$root/ss" STLS_DIR="$root/stls"
SS_CONFIG="$SS_DIR/config.json" STLS_ENV="$STLS_DIR/config.env"
SS_BINARY="$root/ssserver" STLS_BINARY="$root/shadow-tls"
STLS_DEFAULT_DOMAINS=(example.org)
SS_RUST_REPO=ss STLS_REPO=stls
events="$root/events" log="$root/log"
fail_unit="" fail_write="" busy="" listener_pid=1001
sleep() { :; }
journalctl() { :; }
systemctl() {
    local svc="${*: -1}"
    case "$1" in
        is-active) [[ -e "$root/$svc.active" ]] ;;
        is-enabled) [[ -e "$root/$svc.enabled" ]] ;;
        show)
            case "$3" in
                FragmentPath) if [[ -f "$root/$svc" ]]; then echo "$root/$svc"; fi ;;
                MainPID) echo 1001 ;;
                *) return 1 ;;
            esac ;;
        daemon-reload|status) : ;;
        enable) touch "$root/$svc.enabled" ;;
        disable)
            rm -f "$root/$svc.enabled"
            if [[ "$2" == --now ]]; then rm -f "$root/$svc.active"; fi ;;
        stop) rm -f "$root/$svc.active" ;;
        restart)
            echo "restart $svc" >> "$events"
            if [[ "$fail_unit" == "$svc" && ! -e "$root/failed" ]]; then
                touch "$root/failed"
                rm -f "$root/$svc.active"
                return 1
            fi
            touch "$root/$svc.active" ;;
        *) return 99 ;;
    esac
}
install() {
    [[ "${*: -1}" != "$fail_write" ]] || return 1
    command install "$@"
}
_port_in_use() { [[ "$busy" == "$2" ]]; }
ss() { echo "LISTEN 0 128 *:22101 *:* users:((\"ssserver\",pid=$listener_pid,fd=5))"; }
open_firewall_port() { echo "open $*" >> "$events"; }
suggest_close_port() { echo "close $*" >> "$events"; }
test_tls13_domain() { :; }
refresh_public_ips() { :; }
hint_time_before_install() { :; }
shortcut_installed() { return 0; }
show_install_result_full() { :; }
show_shadowtls_enable_result_full() { echo link >> "$events"; }
generate_ss2022_password() { echo "$test_key"; }
test_key=AAAAAAAAAAAAAAAAAAAAAA==
generate_shadowtls_password() { echo test-pass; }
get_manager_script_path() { echo "$manager"; }
_fetch_remote_manager_version() { echo "$MANAGER_VERSION"; }
github_latest_tag() { echo v2.0.0; }
expect_failure() {
    if "$@" > "$log" 2>&1; then echo "unexpected success: $1"; exit 1; fi
    if grep -Eq "unbound variable|command not found" "$log"; then cat "$log"; exit 1; fi
}
have_cmd() { [[ " $test_missing " != *" $1 "* ]]; }
_have_cmd() { have_cmd "$1"; }
test_missing="dig nslookup openssl tar"
[[ "$(required_cmds_missing)" == 'openssl tar' && "$(_required_cmds_missing)" == 'openssl tar' ]]
test_missing="dig nslookup"
[[ -z "$(required_cmds_missing)" && -z "$(_required_cmds_missing)" ]]
echo 'PASS: both dependency checks require openssl and tar, not DNS utilities'

ensure_project_dirs
for bin in "$SS_BINARY" "$STLS_BINARY"; do
    printf '#!/bin/sh\nif [ "$1" = --version ]; then echo "shadowsocks 1.0.0"; else echo old; fi\n' > "$bin"
    chmod +x "$bin"
done
install_ss2022 <<< $'1\n22101\ny\n1\n1' > "$log"
cp "$PROJECT_INFO" "$root/original"
cp "$SS_CONFIG" "$root/config"
enable_input=$'8443\n1\nn\ny'
for fail_write in "$STLS_ENV" "$STLS_SERVICE" ""; do
    : > "$events"
    if [[ -z "$fail_write" ]]; then fail_unit="$STLS_SERVICE_NAME"; fi
    expect_failure enable_shadowtls <<< "$enable_input"
    cmp "$PROJECT_INFO" "$root/original"
    cmp "$SS_CONFIG" "$root/config"
    [[ -f "$SS_SERVICE.active" && -f "$SS_SERVICE.enabled" ]]
    [[ ! -e "$STLS_SERVICE" && ! -e "$STLS_SERVICE.active" && ! -e "$STLS_SERVICE.enabled" && ! -e "$STLS_ENV" ]]
    if grep -Eq 'link|open|close|已启用' "$events" "$log"; then exit 1; fi
done
grep -q 'restart shadowtls.service' "$events"
[[ "$(grep -c 'restart ss2022.service' "$events")" == 2 ]]
echo 'PASS: failed ShadowTLS writes/start preserve the original SS node without link or firewall changes'

fail_unit=""
enable_shadowtls <<< "$enable_input" > "$log"
is_shadowtls_enabled_real
grep -q link "$events"
: > "$events"
install_ss2022 <<< $'y\n1\n30123\ny\n2\n1' > "$log"
grep -Fxq 'SERVER_ADDR=127.0.0.1:30123' "$STLS_ENV"
jq -e '.server == "127.0.0.1" and .server_port == 30123' "$SS_CONFIG" >/dev/null
[[ "$(cat "$events")" == $'restart ss2022.service\nrestart shadowtls.service' ]]
expect_failure set_udp_mode <<< 2
[[ "$(info_get '.ss2022.mode')" == tcp_only ]]
echo 'PASS: reinstall refreshes both ends of the backend and rejects UDP-only with ShadowTLS'

cp "$PROJECT_INFO" "$root/original"
cp "$STLS_ENV" "$root/env"
cp "$SS_CONFIG" "$root/config"
fail_unit="$STLS_SERVICE_NAME"
rm -f "$root/failed"
expect_failure modify_ss2022_port <<< 30222
cmp "$PROJECT_INFO" "$root/original"
cmp "$SS_CONFIG" "$root/config"
cmp "$STLS_ENV" "$root/env"
[[ -e "$SS_SERVICE.active" && -e "$STLS_SERVICE.active" ]]
if grep -q '端口已修改' "$log"; then exit 1; fi
fail_unit="$SS_SERVICE_NAME"
rm -f "$root/failed"
expect_failure disable_shadowtls
cmp "$PROJECT_INFO" "$root/original"
cmp "$SS_CONFIG" "$root/config"
[[ -e "$STLS_SERVICE.active" && -e "$STLS_SERVICE.enabled" ]]
for operation in modify_ss2022_password modify_ss2022_method modify_stls_domain modify_stls_password set_listen_mode_interactive; do
    fail_unit="$SS_SERVICE_NAME"
    input=2
    case "$operation" in
        modify_ss2022_password) input=y; test_key=BBBBBBBBBBBBBBBBBBBBBA== ;;
        modify_stls_domain) fail_unit="$STLS_SERVICE_NAME"; input=new.example.org ;;
        modify_stls_password) fail_unit="$STLS_SERVICE_NAME"; input=$'n\nnew-key' ;;
        set_listen_mode_interactive) fail_unit="$STLS_SERVICE_NAME" ;;
    esac
    rm -f "$root/failed"
    expect_failure "$operation" <<< "$input"
    [[ -e "$root/failed" ]]
    cmp "$PROJECT_INFO" "$root/original"
    cmp "$SS_CONFIG" "$root/config"
    cmp "$STLS_ENV" "$root/env"
    if grep -q '已更新' "$log"; then exit 1; fi
done
fail_unit=""
: > "$events"
cp() {
    [[ "${*: -1}" != "$PROJECT_BACKUP_DIR/"* ]] || return 1
    command cp "$@"
}
expect_failure modify_stls_domain <<< new.example.org
grep -q '备份失败' "$log"
expect_failure replace_binary "$STLS_BINARY" "$SS_BINARY" v2 .ss2022.binary_version "$SS_SERVICE_NAME"
grep -q '备份失败' "$log"
cmp "$PROJECT_INFO" "$root/original"
cmp "$STLS_ENV" "$root/env"
[[ ! -s "$events" ]]
unset -f cp
echo 'PASS: backend change, disable and backup failures leave prior files and service states intact'

disable_shadowtls > "$log"
: > "$events"
busy=udp listener_pid=2002
check_ss_port 30123 tcp_only
expect_failure check_ss_port 30123 tcp_and_udp
expect_failure check_ss_port 30123 udp_only
listener_pid=1001
check_ss_port 30123 tcp_and_udp
listener_pid='1001,fd=3),("ssserver",pid=2002'
expect_failure check_ss_port 30123 tcp_and_udp
busy=""
set_udp_mode <<< 2 > "$log"
modify_ss2022_port <<< 31111 > "$log"
grep -q 'open 31111 udp' "$events"
grep -q 'close 30123 udp' "$events"
if grep -q 'open 31111 tcp' "$events"; then exit 1; fi
echo 'PASS: TCP/UDP ownership checks and firewall prompts match the requested transport'

info_set .ss2022.binary_version '"v1"'
printf '#!/bin/sh\nif [ "$1" = --version ]; then echo "shadow-tls 2.0.0"; else echo new; fi\n' > "$root/new"
fail_unit="$SS_SERVICE_NAME"
rm -f "$root/failed"
expect_failure replace_binary "$root/new" "$SS_BINARY" v2 .ss2022.binary_version "$SS_SERVICE_NAME"
[[ "$("$SS_BINARY")" == old && "$(info_get .ss2022.binary_version)" == v1 && -f "$SS_SERVICE.active" ]]
fail_unit=""
: > "$events"
mv() {
    [[ "${*: -1}" != "$PROJECT_INFO" ]] || return 1
    command mv "$@"
}
expect_failure modify_ss2022_port <<< 31234
[[ "$(info_get .ss2022.public_port)" == 31111 && "$(jq .server_port "$SS_CONFIG")" == 31111 ]]
expect_failure replace_binary "$root/new" "$SS_BINARY" v2 .ss2022.binary_version "$SS_SERVICE_NAME"
[[ "$("$SS_BINARY")" == old && "$(info_get .ss2022.binary_version)" == v1 && -f "$SS_SERVICE.active" ]]
unset -f mv
: > "$events"
printf '#!/bin/sh\nexit 1\n' > "$root/bad"
expect_failure replace_binary "$root/bad" "$STLS_BINARY" v2.0.0 .shadowtls.binary_version "$STLS_SERVICE_NAME"
[[ ! -s "$events" && "$("$STLS_BINARY")" == old ]]
replace_binary "$root/new" "$STLS_BINARY" v2.0.0 .shadowtls.binary_version > "$log"
[[ ! -s "$events" && ! -e "$STLS_SERVICE.active" && "$(info_get .shadowtls.binary_version)" == v2.0.0 ]]
echo 'PASS: binary rollback preserves the old version, failed validation and disabled updates cause no restart'

download_release_asset() {
    [[ -f "$SS_SERVICE.active" && ! -s "$events" ]] || return 99
    echo download >> "$events"
    return 22
}
ARCH_RUST=x86_64-unknown-linux-musl
: > "$events"
expect_failure check_and_update_all <<< y
[[ "$(cat "$events")" == download && -f "$SS_SERVICE.active" ]]
grep -q 'shadowsocks-rust 更新失败' "$log"
if grep -q '更新流程结束' "$log"; then exit 1; fi
github_latest_tag() { return 1; }
expect_failure check_and_update_all
grep -q '无法检测' "$log"
if grep -q '全部已是最新' "$log"; then exit 1; fi
rm -f "$SS_CONFIG"
expect_failure check_node_ready
expect_failure modify_ss2022_password <<< y
expect_failure check_and_update_all
grep -q '安装不完整' "$log"
printf 'Description=unrelated\n' > "$SS_SERVICE"
expect_failure stop_managed_unit "$SS_SERVICE_NAME" "$SS_SERVICE"
[[ -e "$SS_SERVICE.active" ]]
echo 'PASS: failed queries, incomplete installations and unrelated services are handled conservatively'
