#!/usr/bin/env bash
# =============================================================================
# 项目名称: ss2022-shadowtls-manager
# 脚本功能: SS2022 (shadowsocks-rust) + ShadowTLS v3 一键安装管理脚本
# 适用系统: Debian 11/12, Ubuntu 20.04/22.04/24.04 (x86_64 / aarch64)
# 安全约束:
#   - 仅创建和管理本项目的目录与文件
#   - 不触碰 nftables 现有规则、不执行 nft flush / nft -f
#   - 不修改 /usr/local/sbin/ 中的其它脚本
#   - 不使用宽泛 rm -rf；删除前明确路径并需用户确认
# =============================================================================

# 不使用 set -e，避免菜单中因子命令失败被强制退出
set -o pipefail
umask 077

# -----------------------------------------------------------------------------
# 常量与路径定义（仅允许操作以下路径）
# -----------------------------------------------------------------------------
# 项目唯一版本常量；远程升级时从该常量提取版本号
readonly MANAGER_VERSION="v1.0.26"
# 别名：兼容仍在 v0.1.5 及更早版本的客户端进行远程版本探测（它们 grep SCRIPT_VERSION）
# 必须使用字面量字符串而非 "${MANAGER_VERSION}"，否则旧版客户端 grep + sed 提取到的是字面 ${MANAGER_VERSION}
readonly SCRIPT_VERSION="v1.0.26"

# 菜单返回码约定（v0.1.5）：
#   - 普通返回（默认 0 / 非 10）：调用方按既有规则处理 press_any_key
#   - return 10 (MENU_RC_SKIP_PAUSE)：函数已自行处理 UX，或用户主动取消，
#     调用方应跳过 press_any_key，立即重绘菜单
# 该约定目前仅在「可静默取消」的菜单分支使用（如 set_timezone_interactive 的 0 返回），
# 不影响其它叶子动作的语义。
readonly MENU_RC_SKIP_PAUSE=10
readonly SCRIPT_NAME="ss2022-shadowtls-manager"

readonly PROJECT_ROOT="/root/ss2022-shadowtls-manager"
readonly PROJECT_ETC="/etc/ss2022-shadowtls-manager"
readonly PROJECT_INFO="${PROJECT_ETC}/info.json"
readonly PROJECT_BACKUP_DIR="${PROJECT_ETC}/backup"

readonly SS_DIR="/etc/shadowsocks-rust"
readonly SS_CONFIG="${SS_DIR}/config.json"
readonly SS_BINARY="/usr/local/bin/ssserver"
readonly SS_SERVICE="/etc/systemd/system/ss2022.service"
readonly SS_SERVICE_NAME="ss2022.service"

readonly STLS_DIR="/etc/shadowtls"
readonly STLS_ENV="${STLS_DIR}/config.env"
readonly STLS_BINARY="/usr/local/bin/shadow-tls"
readonly STLS_SERVICE="/etc/systemd/system/shadowtls.service"
readonly STLS_SERVICE_NAME="shadowtls.service"

readonly SYSCTL_CONF="/etc/sysctl.d/99-ss2022-shadowtls.conf"

# 快捷命令 wrapper（由本项目创建）：通过标记字符串识别归属，避免误删同名文件
readonly SHORTCUT_PATH="/usr/local/bin/ss2022"
readonly SHORTCUT_MARKER="managed by ss2022-shadowtls-manager"

# 管理脚本远程更新地址：仅 Public 仓库可用；Private 仓库会返回 404 / 401，
# 此时 check_and_update_all 会给出 "请用 scp / git pull 手动更新" 的提示，不报硬错
readonly MANAGER_UPDATE_URL="https://raw.githubusercontent.com/misaka-cpu/ss2022-shadowtls-manager/main/ss2022-shadowtls-manager.sh"

# 上游仓库
readonly SS_RUST_REPO="shadowsocks/shadowsocks-rust"
readonly STLS_REPO="ihciah/shadow-tls"

# 推荐 ShadowTLS 握手伪装域名示例（仅作建议，不强制）
readonly -a STLS_DEFAULT_DOMAINS=(
    "www.bing.com"
    "publicassets.cdn-apple.com"
    "weather-data.apple.com"
    "s0.awsstatic.com"
    "www.microsoft.com"
)

# -----------------------------------------------------------------------------
# 颜色与日志输出
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    readonly C_RED=$'\033[0;31m'
    readonly C_GREEN=$'\033[0;32m'
    readonly C_YELLOW=$'\033[0;33m'
    readonly C_BLUE=$'\033[0;34m'
    readonly C_CYAN=$'\033[0;36m'
    readonly C_BOLD=$'\033[1m'
    readonly C_RESET=$'\033[0m'
else
    readonly C_RED=""
    readonly C_GREEN=""
    readonly C_YELLOW=""
    readonly C_BLUE=""
    readonly C_CYAN=""
    readonly C_BOLD=""
    readonly C_RESET=""
fi

log_info()  { printf '%s[信息]%s %s\n' "${C_BLUE}"   "${C_RESET}" "$*"; }
log_ok()    { printf '%s[成功]%s %s\n' "${C_GREEN}"  "${C_RESET}" "$*"; }
log_warn()  { printf '%s[警告]%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*"; }
log_error() { printf '%s[错误]%s %s\n' "${C_RED}"    "${C_RESET}" "$*" >&2; }
log_step()  { printf '\n%s>>> %s%s\n'  "${C_CYAN}"   "$*" "${C_RESET}"; }
hr()        { echo "------------------------------------------------------------"; }

# 出错时给出下一步建议
suggest() {
    printf '%s[建议]%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*"
}

# 按任意键继续
press_any_key() {
    printf '\n%s按回车键继续...%s' "${C_CYAN}" "${C_RESET}"
    # shellcheck disable=SC2034
    read -r _
}

# -----------------------------------------------------------------------------
# 基础检查
# -----------------------------------------------------------------------------
check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_error "本脚本必须以 root 身份运行"
        suggest "请使用：sudo -i 或 sudo bash $0"
        exit 1
    fi
}

# 检测发行版
OS_ID=""
OS_VERSION=""
# OS_FAMILY: debian | rhel ；决定包管理器与软件包命名
OS_FAMILY=""
detect_os() {
    if [[ ! -r /etc/os-release ]]; then
        log_error "无法读取 /etc/os-release，无法识别系统"
        exit 1
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION="${VERSION_ID:-unknown}"
    case "${OS_ID}" in
        debian)
            OS_FAMILY="debian"
            case "${OS_VERSION}" in
                11|12) : ;;
                *) log_warn "Debian ${OS_VERSION} 不在官方测试列表 (11/12)，仍尝试继续" ;;
            esac
            ;;
        ubuntu)
            OS_FAMILY="debian"
            case "${OS_VERSION}" in
                20.04|22.04|24.04) : ;;
                *) log_warn "Ubuntu ${OS_VERSION} 不在官方测试列表 (20.04/22.04/24.04)，仍尝试继续" ;;
            esac
            ;;
        centos|rhel|rocky|almalinux|ol)
            OS_FAMILY="rhel"
            case "${OS_VERSION%%.*}" in
                9|10) : ;;
                *) log_warn "${OS_ID} ${OS_VERSION} 不在官方测试列表 (9/10)，仍尝试继续" ;;
            esac
            ;;
        *)
            log_error "暂不支持当前系统：${OS_ID} ${OS_VERSION}"
            suggest "本脚本目前适配 Debian 11/12、Ubuntu 20.04/22.04/24.04、CentOS/RHEL 9 系列"
            exit 1
            ;;
    esac
}

# 检测 CPU 架构，映射到 shadowsocks-rust / shadow-tls release 命名
ARCH_RUST=""
ARCH_STLS=""
detect_arch() {
    local arch
    arch="$(uname -m)"
    case "${arch}" in
        x86_64|amd64)
            ARCH_RUST="x86_64-unknown-linux-musl"
            ARCH_STLS="x86_64-unknown-linux-musl"
            ;;
        aarch64|arm64)
            ARCH_RUST="aarch64-unknown-linux-musl"
            ARCH_STLS="aarch64-unknown-linux-musl"
            ;;
        *)
            log_error "暂不支持的架构：${arch}"
            suggest "本脚本仅支持 x86_64 与 aarch64"
            exit 1
            ;;
    esac
}

# -----------------------------------------------------------------------------
# 必需依赖由 install.sh 准备，主菜单只检查命令并给出手动安装提示。
# -----------------------------------------------------------------------------

# 命令是否可用（封装），避免 grep / which 差异
_have_cmd() { command -v "$1" >/dev/null 2>&1; }

# 必需命令是否都齐全；以空格分隔返回用户可读的缺失项标签。
# 标签形式如 "curl"、"jq"、"xz/xzcat"、"openssl"、"tar"、"ip"、"ss"，便于一眼看出该装哪个包。
_required_cmds_missing() {
    local miss=()
    _have_cmd curl                            || miss+=(curl)
    _have_cmd jq                              || miss+=(jq)
    { _have_cmd xz   || _have_cmd xzcat;   }  || miss+=(xz/xzcat)
    _have_cmd ip                              || miss+=(ip)
    _have_cmd ss                              || miss+=(ss)
    _have_cmd openssl                         || miss+=(openssl)
    _have_cmd tar                             || miss+=(tar)
    printf '%s' "${miss[*]}"
}

# 打印缺失项与修复命令时使用块状输出，避免每行重复日志前缀。
_print_missing_items_plain() {
    local item
    for item in $1; do
        printf '  - %s\n' "${item}"
    done
}

_rhel_pkg_mgr_for_dependency_hint() {
    if _have_cmd dnf; then
        printf 'dnf'
    elif _have_cmd yum; then
        printf 'yum'
    else
        printf 'dnf'
    fi
}

# 打印当前系统对应的手动修复命令；未知系统才显示两套命令。
_print_current_manual_install_command_plain() {
    local mgr
    case "${OS_FAMILY}" in
        debian)
            cat <<'EOF'
  apt-get update && \
  apt-get install -y ca-certificates curl jq xz-utils iproute2 openssl tar
EOF
            ;;
        rhel)
            mgr="$(_rhel_pkg_mgr_for_dependency_hint)"
            cat <<EOF
  ${mgr} makecache && \\
  ${mgr} install -y ca-certificates curl jq xz iproute openssl tar
EOF
            ;;
        *)
            mgr="$(_rhel_pkg_mgr_for_dependency_hint)"
            cat <<EOF
  Debian/Ubuntu:
    apt-get update && \\
    apt-get install -y ca-certificates curl jq xz-utils iproute2 openssl tar

  CentOS/RHEL:
    ${mgr} makecache && \\
    ${mgr} install -y ca-certificates curl jq xz iproute openssl tar
EOF
            ;;
    esac
}

_print_dependency_failure_block() {
    local missing="$1"
    log_error "缺少必需依赖，无法继续安装 SS2022。"
    {
        printf '\n缺失项：\n'
        _print_missing_items_plain "${missing}"
        printf '\n推荐修复方式：\n'
        printf '\n方式一：重新运行一行安装命令，让 install.sh 自动修复依赖：\n'
        printf '  bash <(curl -fsSL https://raw.githubusercontent.com/misaka-cpu/ss2022-shadowtls-manager/main/install.sh)\n'
        printf '\n方式二：手动安装依赖：\n'
        _print_current_manual_install_command_plain
        cat <<'EOF'

修复后重新运行：
  ss2022

EOF
    } >&2
}

# 菜单内不再执行任何包管理器（apt/dnf/yum）：仅检查必需命令是否齐全。
# 依赖自动安装已移动到 install.sh bootstrap 阶段，避免 apt/dpkg 输出污染菜单界面。
# 缺依赖时只显示当前系统对应的修复命令并停止安装，不再询问 y/N、不再自动安装。
install_dependencies() {
    log_step "检查基础依赖"

    local missing
    missing="$(_required_cmds_missing)"
    if [[ -z "${missing}" ]]; then
        log_ok "必需依赖已满足"
        return 0
    fi

    _print_dependency_failure_block "${missing}"
    return 1
}

# -----------------------------------------------------------------------------
# 项目目录与状态文件
# -----------------------------------------------------------------------------
ensure_project_dirs() {
    mkdir -p "${PROJECT_ROOT}" "${PROJECT_ETC}" "${PROJECT_BACKUP_DIR}"
    mkdir -p "${SS_DIR}" "${STLS_DIR}"
    chmod 700 "${PROJECT_ETC}" "${PROJECT_BACKUP_DIR}" "${SS_DIR}" "${STLS_DIR}" 2>/dev/null || true
    if [[ ! -f "${PROJECT_INFO}" ]]; then
        cat > "${PROJECT_INFO}" <<EOF
{
  "version": "${MANAGER_VERSION}",
  "ss2022": {
    "installed": false,
    "method": "2022-blake3-aes-128-gcm",
    "password": "",
    "public_port": 0,
    "local_port": 0,
    "mode": "tcp_and_udp"
  },
  "shadowtls": {
    "enabled": false,
    "installed": false,
    "port": 0,
    "password": "",
    "tls_domain": "",
    "tls_port": 443
  },
  "network": {
    "listen_mode": "dual",
    "domain": "",
    "ipv4": "",
    "ipv6": ""
  }
}
EOF
        chmod 600 "${PROJECT_INFO}"
    fi
}

# 仅配置变更子进程会以局部变量覆盖该路径。
pending_info=""

# 读取 info.json 中某个字段，失败返回空
info_get() {
    local path="$1" state_file="${pending_info:-${PROJECT_INFO}}"
    if [[ ! -r "${state_file}" ]]; then echo ""; return; fi
    jq -r "${path} // empty" "${state_file}" 2>/dev/null || echo ""
}

# 更新 info.json 中某个字段（值需 JSON 兼容）
info_set() {
    local path="$1" value="$2"
    local tmp info_dir state_file="${pending_info:-${PROJECT_INFO}}"
    info_dir="$(dirname "${state_file}")"
    # 临时文件放在 info.json 同目录，使 mv 同文件系统内尽量原子
    if ! tmp="$(mktemp --tmpdir="${info_dir}" info.XXXXXX 2>/dev/null)" \
            || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_warn "更新 info.json 失败：创建临时文件失败 (${path})"
        return 1
    fi
    if jq "${path} = ${value}" "${state_file}" > "${tmp}" 2>/dev/null \
            && chmod 600 "${tmp}" && mv -fT -- "${tmp}" "${state_file}"; then
        return 0
    else
        # tmp 路径必在 info.json 同目录（PROJECT_ETC 内），路径前缀校验后再删
        if [[ -n "${tmp}" && -f "${tmp}" && "${tmp}" == "${info_dir}"/* ]]; then
            rm -f -- "${tmp}"
        fi
        log_warn "更新 info.json 失败：${path}"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# 配置备份
# -----------------------------------------------------------------------------
backup_config() {
    local src="$1" dst
    [[ -e "${src}" ]] || return 0
    dst="${2:-${PROJECT_BACKUP_DIR}/${src##*/}.$(date +%Y%m%d-%H%M%S-%N).bak}"
    if ! cp -a -- "${src}" "${dst}"; then
        log_error "备份失败，已中止变更：${src}"
        return 1
    fi
    log_info "已备份：${src} -> ${dst}"
}

# -----------------------------------------------------------------------------
# 端口与输入校验
# -----------------------------------------------------------------------------
is_valid_port() {
    local p="$1"
    [[ "${p}" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( p >= 1 && p <= 65535 ))
}

check_stls_port() {
    local port="$1"
    if [[ "${port}" == "$(info_get '.ss2022.local_port')" ]]; then
        log_error "ShadowTLS 端口不能与 SS2022 后端端口相同"
        return 1
    fi
    if _port_in_use "${port}" tcp && ! _port_occupier_is_project "${port}" tcp "${STLS_SERVICE_NAME}"; then
        log_warn "端口 ${port}/tcp 已被占用，请选择其它端口"
        _port_occupiers "${port}" tcp
        return 1
    fi
    return 0
}

# 仅判断端口是否被占用；不打印；精确匹配末尾 ":<port>"，避免 18388 误匹配 183889
_port_in_use() {
    local port="$1" proto="${2:-tcp}"
    command -v ss >/dev/null 2>&1 || return 1
    local cmd
    if [[ "${proto}" == "udp" ]]; then cmd="ss -lunp"; else cmd="ss -ltnp"; fi
    ${cmd} 2>/dev/null | awk -v p=":${port}" 'NR>1 && $4 ~ p"$" {found=1} END{exit !found}'
}

# 打印端口占用进程；如 "端口 18388 当前由 ssserver(pid=xxx) 占用"
_port_occupiers() {
    local port="$1" proto="${2:-tcp}"
    command -v ss >/dev/null 2>&1 || { echo "  (ss 不可用)"; return; }
    local cmd raw
    if [[ "${proto}" == "udp" ]]; then cmd="ss -lunp"; else cmd="ss -ltnp"; fi
    raw="$(${cmd} 2>/dev/null | awk -v p=":${port}" 'NR>1 && $4 ~ p"$" {print}')"
    if [[ -z "${raw}" ]]; then echo "  (无)"; return; fi
    printf '%s\n' "${raw}"
    local name pid line
    while IFS= read -r line; do
        if [[ "${line}" =~ users:\(\(\"([^\"]+)\",pid=([0-9]+) ]]; then
            name="${BASH_REMATCH[1]}"
            pid="${BASH_REMATCH[2]}"
            printf '  -> 端口 %s 当前由 %s(pid=%s) 占用\n' "${port}" "${name}" "${pid}"
        fi
    done <<< "${raw}"
}

# 只认可由本项目生成且正在使用的 systemd 单元，不按进程名清理。
managed_unit() {
    local unit="$1" file fragment
    case "${unit}" in
        "${SS_SERVICE_NAME}") file="${SS_SERVICE}" ;;
        "${STLS_SERVICE_NAME}") file="${STLS_SERVICE}" ;;
        *) return 1 ;;
    esac
    [[ -f "${file}" && ! -L "${file}" ]] || return 1
    grep -Fq " - managed by ${SCRIPT_NAME}" "${file}" || return 1
    fragment="$(systemctl show -p FragmentPath --value "${unit}" 2>/dev/null)" || return 1
    [[ "${fragment}" == "${file}" ]]
}

# 安装、清理前也检查其它位置的同名单元，避免覆盖或停用无关服务。
check_unit_owner() {
    local unit="$1" file="$2" fragment
    if [[ ! -e "${file}" && ! -L "${file}" ]]; then
        fragment="$(systemctl show -p FragmentPath --value "${unit}" 2>/dev/null)" || fragment=""
        if [[ -z "${fragment}" ]] && ! systemctl is-active --quiet "${unit}" 2>/dev/null; then
            return 0
        fi
    elif managed_unit "${unit}"; then
        return 0
    fi
    log_error "无法确认 ${unit} 归属，已中止操作"
    return 1
}

# 重用自己的监听端口时，每个占用者都必须是该单元的主进程。
_port_occupier_is_project() {
    local port="$1" proto="$2" unit="$3" pid rows line options=-ltnp
    managed_unit "${unit}" || return 1
    pid="$(systemctl show -p MainPID --value "${unit}" 2>/dev/null)" || return 1
    [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ "${proto}" == udp ]] && options=-lunp
    rows="$(ss -H "${options}" "sport = :${port}" 2>/dev/null)" || return 1
    [[ -n "${rows}" ]] || return 1
    while IFS= read -r line; do
        [[ "${line}" == *"pid=${pid},"* ]] || return 1
        [[ "${line//pid=${pid},/}" != *pid=* ]] || return 1
    done <<< "${rows}"
}

check_ss_port() {
    local port="$1" mode="$2" proto
    for proto in tcp udp; do
        [[ "${mode}" == tcp_and_udp || "${mode}" == "${proto}_only" ]] || continue
        if _port_in_use "${port}" "${proto}" && ! _port_occupier_is_project "${port}" "${proto}" "${SS_SERVICE_NAME}"; then
            log_warn "端口 ${port}/${proto} 已被占用，请选择其它端口"
            _port_occupiers "${port}" "${proto}"
            return 1
        fi
    done
    return 0
}

# 等待端口在 wait_sec 秒内释放；释放返回 0，否则打印占用者并返回 1
wait_port_free() {
    local port="$1" proto="${2:-tcp}" wait_sec="${3:-5}"
    local i=0
    while (( i < wait_sec )); do
        _port_in_use "${port}" "${proto}" || return 0
        sleep 1; i=$((i+1))
    done
    log_warn "端口 ${port}/${proto} 在 ${wait_sec}s 内仍被占用："
    _port_occupiers "${port}" "${proto}"
    return 1
}

# 由 systemd 处理本单元的进程组。无法确认归属时不停止服务，不发送进程信号。
stop_managed_unit() {
    local unit="$1" file="$2"
    check_unit_owner "${unit}" "${file}" || return 1
    [[ -f "${file}" ]] || return 0
    if ! systemctl disable --now "${unit}" || systemctl is-active --quiet "${unit}"; then
        log_error "停止 ${unit} 失败，已中止清理"
        return 1
    fi
    log_info "已停止并禁用：${unit}"
}

stop_project_services_strict() {
    check_unit_owner "${SS_SERVICE_NAME}" "${SS_SERVICE}" || return 1
    stop_managed_unit "${STLS_SERVICE_NAME}" "${STLS_SERVICE}" || return 1
    stop_managed_unit "${SS_SERVICE_NAME}" "${SS_SERVICE}" || return 1
}

# 综合判定 SS2022 是否真正已安装（info + 配置 + service + 二进制 均在）
is_ss2022_installed() {
    [[ "$(info_get '.ss2022.installed')" == "true" ]] || return 1
    [[ -f "${SS_CONFIG}" ]]  || return 1
    [[ -f "${SS_SERVICE}" ]] || return 1
    [[ -x "${SS_BINARY}" ]]  || return 1
    return 0
}

# 综合判定 ShadowTLS 是否真正已安装
is_shadowtls_installed() {
    [[ "$(info_get '.shadowtls.installed')" == "true" ]] || return 1
    [[ -f "${STLS_SERVICE}" && -f "${STLS_ENV}" ]] || return 1
    [[ -x "${STLS_BINARY}" ]]  || return 1
    return 0
}

# 综合判定 ShadowTLS 是否真正在启用状态
is_shadowtls_enabled_real() {
    is_shadowtls_installed || return 1
    [[ "$(info_get '.shadowtls.enabled')" == "true" ]] || return 1
    return 0
}

# 校验域名（基础格式）
is_valid_domain() {
    local d="$1"
    [[ "${d}" =~ ^[A-Za-z0-9]([A-Za-z0-9\-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9\-]{0,61}[A-Za-z0-9])?)+$ ]]
}

# -----------------------------------------------------------------------------
# 密码生成
# -----------------------------------------------------------------------------
# SS2022 需要 base64 编码的随机字节作为 PSK
#   - 2022-blake3-aes-128-gcm: 16 bytes -> base64
#   - 2022-blake3-aes-256-gcm: 32 bytes -> base64
generate_ss2022_password() {
    local method="$1"
    local bytes
    case "${method}" in
        2022-blake3-aes-128-gcm) bytes=16 ;;
        2022-blake3-aes-256-gcm) bytes=32 ;;
        *)
            log_error "未知 SS2022 加密方式：${method}"
            return 1
            ;;
    esac
    openssl rand -base64 "${bytes}" | tr -d '\n'
}

# 校验 SS2022 用户输入的 PSK 是否符合方法要求
#   - 2022-blake3-aes-128-gcm: 解码后 16 字节
#   - 2022-blake3-aes-256-gcm: 解码后 32 字节
# 返回 0 表示通过，非 0 表示失败（并向 stderr 打印原因）
validate_ss2022_psk_by_method() {
    local psk="$1" method="$2"
    local need
    case "${method}" in
        2022-blake3-aes-128-gcm) need=16 ;;
        2022-blake3-aes-256-gcm) need=32 ;;
        *)
            log_error "未知 SS2022 加密方式：${method}"
            return 2
            ;;
    esac
    if [[ -z "${psk}" ]]; then
        log_error "PSK 为空"
        return 1
    fi
    # base64 字母表校验
    if ! [[ "${psk}" =~ ^[A-Za-z0-9+/]+={0,2}$ ]]; then
        log_error "PSK 不是合法 base64（仅允许 A-Z a-z 0-9 + / =）"
        suggest "建议留空让脚本自动生成符合长度的 PSK"
        return 1
    fi
    local decoded_bytes
    decoded_bytes="$(printf '%s' "${psk}" | base64 -d 2>/dev/null | wc -c)"
    if [[ "${decoded_bytes}" != "${need}" ]]; then
        log_error "PSK 解码后长度为 ${decoded_bytes} 字节，方法 ${method} 要求 ${need} 字节"
        suggest "建议留空让脚本自动生成符合长度的 PSK"
        return 1
    fi
    return 0
}

# ShadowTLS 密码 — 较强随机串，不与 SS2022 复用
generate_shadowtls_password() {
    # 24 字节 -> base64（约 32 字符），去除特殊符号
    openssl rand -base64 24 | tr -d '\n=/+' | cut -c1-24
}

# -----------------------------------------------------------------------------
# URL / Base64 工具
# -----------------------------------------------------------------------------
b64_url_encode() {
    # 输入 stdin -> URL-safe base64 (无填充)
    local s
    s="$(base64 -w0 2>/dev/null || base64)"
    s="${s//+/-}"
    s="${s//\//_}"
    s="${s//=/}"
    printf '%s' "${s}"
}

url_encode() {
    # 简单 URL encode（用于域名、密码、节点名）
    local s="$1" out="" i ch
    for (( i=0; i<${#s}; i++ )); do
        ch="${s:i:1}"
        case "${ch}" in
            [A-Za-z0-9._~-]) out+="${ch}" ;;
            *) out+="$(printf '%%%02X' "'${ch}")" ;;
        esac
    done
    printf '%s' "${out}"
}

# -----------------------------------------------------------------------------
# 公网 IP 检测
# -----------------------------------------------------------------------------
detect_public_ipv4() {
    local ip=""
    ip="$(curl -fs4 --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    [[ -z "${ip}" ]] && ip="$(curl -fs4 --max-time 5 https://ifconfig.co 2>/dev/null || true)"
    [[ -z "${ip}" ]] && ip="$(curl -fs4 --max-time 5 https://ipv4.icanhazip.com 2>/dev/null || true)"
    ip="${ip//$'\n'/}"
    if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s' "${ip}"
    else
        printf ''
    fi
}

detect_public_ipv6() {
    local ip=""
    ip="$(curl -fs6 --max-time 5 https://api6.ipify.org 2>/dev/null || true)"
    [[ -z "${ip}" ]] && ip="$(curl -fs6 --max-time 5 https://ifconfig.co 2>/dev/null || true)"
    [[ -z "${ip}" ]] && ip="$(curl -fs6 --max-time 5 https://ipv6.icanhazip.com 2>/dev/null || true)"
    ip="${ip//$'\n'/}"
    if [[ "${ip}" =~ : ]] && [[ "${ip}" != *" "* ]]; then
        printf '%s' "${ip}"
    else
        printf ''
    fi
}

refresh_public_ips() {
    log_step "检测公网 IP"
    local v4 v6
    v4="$(detect_public_ipv4)"
    v6="$(detect_public_ipv6)"
    if [[ -n "${v4}" ]]; then
        log_ok "公网 IPv4：${v4}"
        info_set ".network.ipv4" "\"${v4}\""
    else
        log_warn "未检测到公网 IPv4（或网络受限）"
    fi
    if [[ -n "${v6}" ]]; then
        log_ok "公网 IPv6：${v6}"
        info_set ".network.ipv6" "\"${v6}\""
    else
        log_warn "未检测到公网 IPv6"
    fi
}

# 格式化服务器地址，IPv6 自动加中括号
format_server_address() {
    local addr="$1"
    if [[ "${addr}" =~ : ]] && [[ "${addr}" != \[*\] ]] && ! [[ "${addr}" =~ ^[0-9a-zA-Z.-]+$ ]]; then
        printf '[%s]' "${addr}"
    else
        printf '%s' "${addr}"
    fi
}

# -----------------------------------------------------------------------------
# 下载与校验
# -----------------------------------------------------------------------------
# 安全清理临时目录：变量非空、目录存在、路径必须位于 /tmp/ 或 /var/tmp/
safe_remove_tmpdir() {
    local dir="$1"
    if [[ -n "${dir}" && -d "${dir}" && ( "${dir}" == /tmp/* || "${dir}" == /var/tmp/* ) ]]; then
        rm -rf -- "${dir}"
    else
        log_warn "跳过异常临时目录清理：${dir}"
    fi
}

# 安全清理临时文件：变量非空、文件存在、路径必须位于 /tmp/ 或 /var/tmp/
safe_remove_tmpfile() {
    local file="$1"
    if [[ -n "${file}" && -f "${file}" && ( "${file}" == /tmp/* || "${file}" == /var/tmp/* ) ]]; then
        rm -f -- "${file}"
    else
        log_warn "跳过异常临时文件清理：${file}"
    fi
}

# 获取 GitHub repo 的最新 release tag。
#   1) 优先 api.github.com (有 60 次/小时未授权限制)
#   2) 失败回退到 https://github.com/<repo>/releases/latest 的 302 跳转，
#      Location 头里包含 .../tag/<tag>
# 两条都失败 → 返回空，调用方应给出"可能 GitHub API 限流或网络问题"的友好提示
github_latest_tag() {
    local repo="$1"
    local tag=""
    # ----- API 路径 -----
    tag="$(curl -fsSL --max-time 15 \
        "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | jq -r '.tag_name // empty' 2>/dev/null)"
    if [[ -n "${tag}" ]]; then
        printf '%s' "${tag}"
        return 0
    fi
    # ----- 302 redirect 路径 -----
    # curl -sILo /dev/null 仅请求头；'%{url_effective}' 返回最终重定向 URL
    local final
    final="$(curl -sIL --max-time 15 -o /dev/null \
        -w '%{url_effective}' \
        "https://github.com/${repo}/releases/latest" 2>/dev/null)"
    if [[ "${final}" =~ /releases/tag/([^/?#]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi
    # 两条都不行
    return 1
}

# 检查动态库、架构等是否允许 ssserver 运行，不能只检查可执行权限。
ssserver_usable() {
    [[ -x "${SS_BINARY}" ]] && "${SS_BINARY}" --version >/dev/null 2>&1
}

shadowtls_usable() {
    [[ -x "${STLS_BINARY}" ]] && "${STLS_BINARY}" --help >/dev/null 2>&1
}

# 先在目标目录验证新文件，旧进程在整个下载和验证阶段保持运行。
replace_binary() {
    local src="$1" target="$2" version="$3" key="$4" unit="${5:-}"
    local stage backup="" probe=--version output
    if [[ -L "${target}" || ( -e "${target}" && ! -f "${target}" ) ]]; then
        log_error "不是普通文件，拒绝覆盖：${target}"
        return 1
    fi
    stage="$(mktemp "${target}.XXXXXX")" || return 1
    if ! install -m 0755 "${src}" "${stage}"; then
        rm -f -- "${stage}"
        log_error "写入失败：${target}"
        return 1
    fi
    if [[ "${key}" == .shadowtls.binary_version ]]; then probe=--help; fi
    if ! output="$("${stage}" "${probe}" 2>&1)"; then
        rm -f -- "${stage}"
        log_error "下载的 ${target##*/} 无法在当前系统运行，未替换已有二进制"
        printf '%s\n' "${output}"
        return 1
    fi
    if [[ -f "${target}" ]]; then
        backup="${PROJECT_BACKUP_DIR}/${target##*/}.$(date +%Y%m%d-%H%M%S-%N).bak"
        backup_config "${target}" "${backup}" || { rm -f -- "${stage}"; return 1; }
    fi
    if ! mv -fT -- "${stage}" "${target}"; then
        rm -f -- "${stage}"
        log_error "替换失败：${target}"
        return 1
    fi
    if { [[ -z "${unit}" ]] || restart_service "${unit}"; } && info_set "${key}" "\"${version}\""; then
        log_ok "已安装：${target} (${version})"
        return 0
    fi

    log_error "启动或保存版本失败，正在恢复原二进制"
    if [[ -z "${backup}" ]]; then
        rm -f -- "${target}"
    elif ! install -m 0755 "${backup}" "${stage}" || ! mv -fT -- "${stage}" "${target}"; then
        rm -f -- "${stage}"
        log_error "恢复失败，请手动恢复备份：${backup}"
    elif [[ -n "${unit}" ]]; then
        restart_service "${unit}" || log_error "旧版本恢复后仍无法运行：${unit}"
    fi
    return 1
}

# 发布文件下载：同一次安装内保留部分文件重试，不跨安装保存缓存。
download_release_asset() {
    local url="$1" dest="$2" attempt rc http_code
    for attempt in 1 2 3; do
        log_info "下载尝试 ${attempt}/3（单次最多 600 秒，支持断点续传）"
        rc=0
        http_code="$(curl -fSL --connect-timeout 20 --max-time 600 \
            --speed-limit 1024 --speed-time 60 --continue-at - \
            --write-out '%{http_code}' -o "${dest}" "${url}")" || rc=$?
        # 某些 curl 在续传收到 416 时返回成功；不能据此认定本地文件完整。
        [[ "${http_code}" != 416 ]] || rc=33
        [[ ${rc} -eq 0 ]] && return 0
        case "${rc}:${http_code}" in
            33:*)
                # 服务端不支持 Range 或拒绝偏移；下次从头下载，避免拼接完整响应。
                : > "${dest}" || return 1
                log_warn "服务器无法续传，已清空部分文件。"
                ;;
            6:*|7:*|18:*|28:*|35:*|52:*|55:*|56:*|22:408|22:429|22:500|22:502|22:503|22:504)
                ;;
            *) return "${rc}" ;;
        esac
        if (( attempt < 3 )); then
            log_warn "下载中断（curl=${rc}，HTTP=${http_code:-未知}），2 秒后重试。"
            sleep 2
        fi
    done
    return "${rc}"
}

# 下载 musl 静态版，避免 GNU 发布包要求比目标系统更新的 glibc。
download_shadowsocks_rust() {
    local version="$1"
    [[ -z "${version}" ]] && version="$(github_latest_tag "${SS_RUST_REPO}")"
    if [[ -z "${version}" ]]; then
        log_error "无法获取 shadowsocks-rust 最新版本"
        log_warn "无法检测最新版本，可能是 GitHub API 限流或网络问题。"
        return 1
    fi
    log_info "shadowsocks-rust 版本：${version}"
    local fname="shadowsocks-${version}.${ARCH_RUST}.tar.xz"
    local url="https://github.com/${SS_RUST_REPO}/releases/download/${version}/${fname}"
    local tmpdir
    if ! tmpdir="$(mktemp -d -t ss2022-rust.XXXXXX 2>/dev/null)" || [[ -z "${tmpdir}" || ! -d "${tmpdir}" ]]; then
        log_error "创建临时目录失败"
        return 1
    fi
    log_info "下载：${url}"
    if ! download_release_asset "${url}" "${tmpdir}/ss.tar.xz"; then
        log_error "下载 shadowsocks-rust 失败"
        safe_remove_tmpdir "${tmpdir}"
        return 1
    fi
    if ! tar -xJf "${tmpdir}/ss.tar.xz" -C "${tmpdir}"; then
        log_error "解压 shadowsocks-rust 失败"
        safe_remove_tmpdir "${tmpdir}"
        return 1
    fi
    if [[ ! -x "${tmpdir}/ssserver" ]]; then
        log_error "解压后未找到可执行 ssserver"
        safe_remove_tmpdir "${tmpdir}"
        return 1
    fi
    local rc=0
    replace_binary "${tmpdir}/ssserver" "${SS_BINARY}" "${version}" .ss2022.binary_version "${2:-}" || rc=$?
    safe_remove_tmpdir "${tmpdir}"
    return "${rc}"
}

# 下载 shadow-tls 二进制
download_shadowtls() {
    local version="$1"
    [[ -z "${version}" ]] && version="$(github_latest_tag "${STLS_REPO}")"
    if [[ -z "${version}" ]]; then
        log_error "无法获取 shadow-tls 最新版本"
        log_warn "无法检测最新版本，可能是 GitHub API 限流或网络问题。"
        return 1
    fi
    log_info "shadow-tls 版本：${version}"
    # ihciah/shadow-tls 资源命名常见两种：
    #   shadow-tls-x86_64-unknown-linux-musl
    #   shadow-tls-aarch64-unknown-linux-musl
    local fname="shadow-tls-${ARCH_STLS}"
    local url="https://github.com/${STLS_REPO}/releases/download/${version}/${fname}"
    local tmpfile
    if ! tmpfile="$(mktemp -t ss2022-stls.XXXXXX 2>/dev/null)" || [[ -z "${tmpfile}" || ! -f "${tmpfile}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    log_info "下载：${url}"
    if ! download_release_asset "${url}" "${tmpfile}"; then
        log_error "下载 shadow-tls 失败"
        safe_remove_tmpfile "${tmpfile}"
        return 1
    fi
    if [[ ! -s "${tmpfile}" ]]; then
        log_error "下载到的 shadow-tls 文件为空"
        safe_remove_tmpfile "${tmpfile}"
        return 1
    fi
    local rc=0
    replace_binary "${tmpfile}" "${STLS_BINARY}" "${version}" .shadowtls.binary_version "${2:-}" || rc=$?
    safe_remove_tmpfile "${tmpfile}"
    return "${rc}"
}

# -----------------------------------------------------------------------------
# 配置生成
# -----------------------------------------------------------------------------
# 根据监听模式与是否启用 ShadowTLS，决定 SS2022 监听地址
# 重要：启用 ShadowTLS 时 SS2022 后端固定监听 127.0.0.1，
#       listen_mode（ipv4/ipv6/dual）仅影响 ShadowTLS 公网监听与节点链接生成，
#       不影响 SS2022 后端本地监听地址。
#       如果未来要支持 ::1 作为后端，请通过单独的高级选项开启，不要默认改动这里。
ss2022_listen_address() {
    local stls_enabled
    stls_enabled="$(info_get '.shadowtls.enabled')"
    if [[ "${stls_enabled}" == "true" ]]; then
        echo "127.0.0.1"
        return
    fi
    local listen_mode
    listen_mode="$(info_get '.network.listen_mode')"
    [[ -z "${listen_mode}" ]] && listen_mode="dual"
    case "${listen_mode}" in
        ipv4) echo "0.0.0.0" ;;
        ipv6) echo "::" ;;
        *)    echo "::" ;;
    esac
}

# ShadowTLS 监听地址
shadowtls_listen_address() {
    local listen_mode
    listen_mode="$(info_get '.network.listen_mode')"
    [[ -z "${listen_mode}" ]] && listen_mode="dual"
    case "${listen_mode}" in
        ipv4) echo "0.0.0.0" ;;
        ipv6) echo "[::]" ;;
        *)    echo "[::]" ;;
    esac
}

# 只在子进程的临时 info.json 上写入参数。先备份全部受影响的文件，
# 最后一次重启成功后才提交；失败则恢复原文件、开机设置和运行状态。
apply_config_change() {
    (
        local action="$1" pending_info snapshot file unit
        shift
        local -a files=() units=() touched=()
        local -A running=() enabled=()
        if [[ "${action}" != enable && "${action}" != disable && "$(info_get '.shadowtls.enabled')" == true ]]; then
            if ! is_shadowtls_enabled_real; then
                log_error "ShadowTLS 安装不完整，请先修复或停用"
                return 1
            fi
            case "${action}" in
                backend|install) files+=("${STLS_ENV}"); units+=("${STLS_SERVICE_NAME}") ;;
                listen) action=stls ;;
            esac
        fi
        case "${action}" in
            stls) files+=("${STLS_ENV}"); units+=("${STLS_SERVICE_NAME}") ;;
            ss|backend|install|listen|enable|disable)
                files+=("${SS_CONFIG}")
                units=("${SS_SERVICE_NAME}" "${units[@]}")
                case "${action}" in
                    install) files+=("${SS_SERVICE}") ;;
                    enable) files+=("${STLS_ENV}" "${STLS_SERVICE}"); units+=("${STLS_SERVICE_NAME}") ;;
                    disable) units=("${STLS_SERVICE_NAME}" "${SS_SERVICE_NAME}") ;;
                esac
                ;;
            *) return 1 ;;
        esac
        for unit in "${units[@]}"; do
            file="${SS_SERVICE}"
            [[ "${unit}" == "${SS_SERVICE_NAME}" ]] || file="${STLS_SERVICE}"
            check_unit_owner "${unit}" "${file}" || return 1
            if systemctl is-active --quiet "${unit}"; then running[$unit]=1; fi
            if systemctl is-enabled --quiet "${unit}" 2>/dev/null; then enabled[$unit]=1; fi
        done

        pending_info="$(mktemp "${PROJECT_INFO}.XXXXXX")" || return 1
        trap 'rm -f -- "$pending_info"' EXIT
        cp -- "${PROJECT_INFO}" "${pending_info}" || return 1
        while (( $# )); do
            info_set "$1" "$2" || return 1
            shift 2
        done
        if [[ "${action}" == install ]]; then
            set_listen_mode_interactive || return 1
        fi
        snapshot="$(mktemp -d "${PROJECT_BACKUP_DIR}/change.XXXXXXXX")" || return 1
        for file in "${files[@]}"; do
            if [[ -L "${file}" || ( -e "${file}" && ! -f "${file}" ) ]]; then
                log_error "不是普通文件，拒绝覆盖：${file}"
                return 1
            fi
            backup_config "${file}" "${snapshot}/${file##*/}" || return 1
        done

        trap 'rollback_config_change; rm -f -- "$pending_info"' EXIT
        for file in "${files[@]}"; do
            case "${file}" in
                "${SS_CONFIG}") write_ss2022_config || return 1 ;;
                "${SS_SERVICE}") write_ss2022_service || return 1 ;;
                "${STLS_ENV}") write_shadowtls_env || return 1 ;;
                "${STLS_SERVICE}") write_shadowtls_service || return 1 ;;
            esac
        done
        for unit in "${units[@]}"; do
            touched+=("${unit}")
            if [[ "${action}" == disable && "${unit}" == "${STLS_SERVICE_NAME}" ]]; then
                stop_managed_unit "${unit}" "${STLS_SERVICE}" || return 1
            else
                restart_service "${unit}" || return 1
            fi
        done
        if [[ "${action}" == install ]]; then
            info_set .ss2022.installed true || return 1
        fi
        mv -fT -- "${pending_info}" "${PROJECT_INFO}" || return 1
        trap - EXIT
    )
}

# 由 apply_config_change 的 EXIT trap 调用，共享本次变更的局部快照。
rollback_config_change() {
    local file unit failed=0
    log_warn "变更失败，正在恢复原配置"
    for unit in "${touched[@]}"; do
        if [[ -z "${running[$unit]:-}" ]]; then systemctl stop "${unit}" || failed=1; fi
        if [[ -z "${enabled[$unit]:-}" ]]; then systemctl disable "${unit}" || failed=1; fi
    done
    for file in "${files[@]}"; do
        if [[ -f "${snapshot}/${file##*/}" ]]; then
            cp -af -- "${snapshot}/${file##*/}" "${file}" || failed=1
        else
            rm -f -- "${file}" || failed=1
        fi
    done
    systemctl daemon-reload || failed=1
    for unit in "${touched[@]}"; do
        if [[ -n "${enabled[$unit]:-}" ]]; then systemctl enable "${unit}" || failed=1; fi
        if [[ -n "${running[$unit]:-}" ]]; then
            systemctl restart "${unit}" && systemctl is-active --quiet "${unit}" || failed=1
        fi
    done
    if (( failed )); then log_error "恢复不完整，请检查服务及备份：${snapshot}"; fi
}

write_ss2022_config() {
    local method password port mode listen
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    mode="$(info_get '.ss2022.mode')"
    local stls_enabled
    stls_enabled="$(info_get '.shadowtls.enabled')"
    if [[ "${stls_enabled}" == "true" ]]; then
        port="$(info_get '.ss2022.local_port')"
    else
        port="$(info_get '.ss2022.public_port')"
    fi
    listen="$(ss2022_listen_address)"

    local tmp
    if ! tmp="$(mktemp -t ss2022-cfg.XXXXXX 2>/dev/null)" || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    cat > "${tmp}" <<EOF || { safe_remove_tmpfile "${tmp}"; return 1; }
{
    "server": "${listen}",
    "server_port": ${port},
    "method": "${method}",
    "password": "${password}",
    "mode": "${mode}",
    "timeout": 300,
    "fast_open": false,
    "no_delay": true
}
EOF
    if ! jq . "${tmp}" >/dev/null 2>&1; then
        log_error "SS2022 配置 JSON 校验失败"
        safe_remove_tmpfile "${tmp}"
        return 1
    fi
    if ! install -m 0600 "${tmp}" "${SS_CONFIG}"; then
        safe_remove_tmpfile "${tmp}"
        log_error "写入 SS2022 配置失败：${SS_CONFIG}"
        return 1
    fi
    safe_remove_tmpfile "${tmp}"
    log_ok "已写入 SS2022 配置：${SS_CONFIG}"
}

write_shadowtls_env() {
    local stls_listen stls_port stls_password tls_domain tls_port ss_local_port
    stls_listen="$(shadowtls_listen_address)"
    stls_port="$(info_get '.shadowtls.port')"
    stls_password="$(info_get '.shadowtls.password')"
    tls_domain="$(info_get '.shadowtls.tls_domain')"
    tls_port="$(info_get '.shadowtls.tls_port')"
    [[ -z "${tls_port}" || "${tls_port}" == "0" ]] && tls_port=443
    ss_local_port="$(info_get '.ss2022.local_port')"

    # ShadowTLS 转发目标必须与 SS2022 后端监听地址一致：默认统一 127.0.0.1
    # （listen_mode 不影响后端本地地址；如需 ::1 作为后端请走单独的高级选项）
    local server_target="127.0.0.1:${ss_local_port}"

    local tmp
    if ! tmp="$(mktemp -t ss2022-stlsenv.XXXXXX 2>/dev/null)" || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    cat > "${tmp}" <<EOF || { safe_remove_tmpfile "${tmp}"; return 1; }
# shadow-tls 运行环境变量（由 ${SCRIPT_NAME} 生成）
LISTEN_ADDR=${stls_listen}:${stls_port}
SERVER_ADDR=${server_target}
TLS_NAMES=${tls_domain}:${tls_port}
PASSWORD=${stls_password}
RUST_LOG=info
EOF
    install -m 0600 "${tmp}" "${STLS_ENV}" || { safe_remove_tmpfile "${tmp}"; return 1; }
    safe_remove_tmpfile "${tmp}"
    log_ok "已写入 ShadowTLS 环境配置：${STLS_ENV}"
}

write_ss2022_service() {
    local tmp
    if ! tmp="$(mktemp -t ss2022-svc.XXXXXX 2>/dev/null)" || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    cat > "${tmp}" <<EOF || { safe_remove_tmpfile "${tmp}"; return 1; }
[Unit]
Description=Shadowsocks 2022 (ssserver) - managed by ${SCRIPT_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SS_BINARY} -c ${SS_CONFIG}
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    if ! install -m 0644 "${tmp}" "${SS_SERVICE}"; then
        safe_remove_tmpfile "${tmp}"
        log_error "写入 SS2022 服务失败：${SS_SERVICE}"
        return 1
    fi
    safe_remove_tmpfile "${tmp}"
    log_ok "已写入 systemd：${SS_SERVICE}"
}

write_shadowtls_service() {
    local tmp
    if ! tmp="$(mktemp -t ss2022-stlssvc.XXXXXX 2>/dev/null)" || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    cat > "${tmp}" <<EOF || { safe_remove_tmpfile "${tmp}"; return 1; }
[Unit]
Description=ShadowTLS v3 server - managed by ${SCRIPT_NAME}
After=network-online.target ${SS_SERVICE_NAME}
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${STLS_ENV}
ExecStart=${STLS_BINARY} --v3 server --listen \${LISTEN_ADDR} --server \${SERVER_ADDR} --tls \${TLS_NAMES} --password \${PASSWORD}
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    install -m 0644 "${tmp}" "${STLS_SERVICE}" || { safe_remove_tmpfile "${tmp}"; return 1; }
    safe_remove_tmpfile "${tmp}"
    log_ok "已写入 systemd：${STLS_SERVICE}"
}

# -----------------------------------------------------------------------------
# 服务管理
# -----------------------------------------------------------------------------
restart_service() {
    local name="$1"
    if systemctl daemon-reload && managed_unit "${name}" && systemctl enable "${name}" && systemctl restart "${name}"; then
        sleep 1
        if systemctl is-active --quiet "${name}"; then
            log_ok "${name} 已运行"
            return 0
        fi
    fi
    log_error "${name} 启动失败，输出最近日志："
    systemctl status "${name}" --no-pager 2>&1 | sed -n '1,20p'
    journalctl -u "${name}" -n 50 --no-pager 2>&1 | sed -n '1,80p'
    suggest "请检查端口占用、配置文件、二进制权限"
    return 1
}

stop_service() {
    local name="$1"
    if managed_unit "${name}" && systemctl stop "${name}" && ! systemctl is-active --quiet "${name}"; then
        log_ok "${name} 已停止"
    else
        log_error "无法确认服务归属或停止失败：${name}"
        return 1
    fi
}

start_service() {
    local name="$1"
    if managed_unit "${name}" && systemctl daemon-reload && systemctl enable "${name}" && systemctl start "${name}"; then
        sleep 1
        if systemctl is-active --quiet "${name}"; then
            log_ok "${name} 已启动"
            return 0
        fi
    fi
    log_error "无法确认服务归属或启动失败：${name}"
    systemctl status "${name}" --no-pager 2>&1 | sed -n '1,20p'
    return 1
}

status_service() {
    local name="$1"
    systemctl status "${name}" --no-pager 2>&1 | sed -n '1,25p'
}

journal_follow() {
    local name="$1"
    log_info "正在跟随 ${name} 日志，按 Ctrl+C 退出"
    journalctl -u "${name}" -f --no-pager
}

# 最近 100 行日志（一次性输出，立即返回菜单）
journal_recent() {
    local name="$1"
    log_info "${name} 最近 100 行日志："
    journalctl -u "${name}" -n 100 --no-pager 2>&1 | sed -n '1,200p'
}

# 实时跟随但 Ctrl+C 不杀掉脚本：父进程屏蔽 INT，子 shell 内恢复默认 INT 处理；
# Ctrl+C 只杀 journalctl，回到调用菜单
journal_follow_safe() {
    local name="$1"
    log_info "实时跟踪 ${name} 日志，按 Ctrl+C 返回菜单"
    # 父进程暂时忽略 SIGINT
    trap '' INT
    (
        # 子 shell 恢复默认 INT 处理；Ctrl+C 将杀掉 journalctl
        trap - INT
        journalctl -u "${name}" -f --no-pager
    )
    local rc=$?
    trap - INT
    echo
    log_info "已退出实时跟踪（退出码 ${rc}），返回上一级菜单"
}

# 日志子菜单：最近 100 行 / 安全实时跟随；执行完返回菜单
log_menu() {
    while :; do
        menu_sep
        cat <<'EOF'
查看日志:
  1) 查看 SS2022 最近 100 行日志
  2) 查看 ShadowTLS 最近 100 行日志
  3) 跟踪 SS2022 实时日志（Ctrl+C 返回）
  4) 跟踪 ShadowTLS 实时日志（Ctrl+C 返回）
  0) 返回
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) journal_recent      "${SS_SERVICE_NAME}" ;;
            2) journal_recent      "${STLS_SERVICE_NAME}" ;;
            3) journal_follow_safe "${SS_SERVICE_NAME}" ;;
            4) journal_follow_safe "${STLS_SERVICE_NAME}" ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

# -----------------------------------------------------------------------------
# 防火墙处理（IPv4 + IPv6；不动 nftables 现有规则）
# -----------------------------------------------------------------------------
detect_firewall() {
    if command -v ufw >/dev/null 2>&1 && ufw status >/dev/null 2>&1; then
        echo "ufw"; return
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "firewalld"; return
    fi
    if command -v nft >/dev/null 2>&1 && systemctl is-active --quiet nftables 2>/dev/null; then
        echo "nftables"; return
    fi
    if command -v nft >/dev/null 2>&1; then
        echo "nftables-present"; return
    fi
    echo "none"
}

open_firewall_port() {
    local port="$1" proto="${2:-tcp}"
    local fw ans
    fw="$(detect_firewall)"
    # nftables 合并展示 TCP/UDP；其它防火墙保留逐协议确认流程。
    if [[ "${proto}" == "tcp_and_udp" && "${fw}" != nftables* ]]; then
        open_firewall_port "${port}" tcp
        open_firewall_port "${port}" udp
        return
    fi
    case "${fw}" in
        ufw)
            log_info "检测到 ufw。本脚本默认不会自动修改防火墙规则。"
            log_info "如需放行，请手动执行："
            log_info "    ufw allow ${port}/${proto}"
            read -r -p "是否现在由本脚本执行该命令? [y/N]: " ans
            if [[ "${ans}" =~ ^[Yy]$ ]]; then
                ufw allow "${port}/${proto}" >/dev/null 2>&1 \
                    && log_ok "ufw：已放行 ${port}/${proto}" \
                    || log_warn "ufw 放行失败"
            else
                log_info "已跳过 ufw 自动放行；端口 ${port}/${proto} 请按上方命令手动放行"
            fi
            ;;
        firewalld)
            log_info "检测到 firewalld。本脚本默认不会自动修改防火墙规则。"
            log_info "如需放行，请手动执行："
            log_info "    firewall-cmd --permanent --add-port=${port}/${proto}"
            log_info "    firewall-cmd --reload"
            read -r -p "是否现在由本脚本执行上述两条命令? [y/N]: " ans
            if [[ "${ans}" =~ ^[Yy]$ ]]; then
                firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 \
                    && log_ok "firewalld：已放行 ${port}/${proto}" \
                    || log_warn "firewalld 放行失败"
                firewall-cmd --reload >/dev/null 2>&1 || true
            else
                log_info "已跳过 firewalld 自动放行；端口 ${port}/${proto} 请按上方命令手动放行"
            fi
            ;;
        nftables|nftables-present)
            [[ "${proto}" == "tcp_and_udp" ]] && proto="tcp/udp"
            log_info "检测到 nft 命令，未检查或修改现有防火墙规则。"
            log_info "若客户端无法连接，请检查端口 ${port}/${proto} 的放行情况（IPv4/IPv6）。"
            ;;
        none)
            log_info "未检测到主动防火墙，端口 ${port}/${proto} 默认应可访问"
            ;;
    esac
}

suggest_close_ss_port() {
    local port="$1" mode="$2"
    if [[ "${mode}" != udp_only ]]; then suggest_close_port "${port}" tcp; fi
    if [[ "${mode}" != tcp_only ]]; then suggest_close_port "${port}" udp; fi
}

suggest_close_port() {
    local port="$1" proto="${2:-tcp}"
    local fw
    fw="$(detect_firewall)"
    case "${fw}" in
        ufw)
            read -r -p "是否删除 ufw 旧规则 ${port}/${proto}? [y/N]: " ans
            [[ "${ans}" =~ ^[Yy]$ ]] && ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
            ;;
        firewalld)
            read -r -p "是否删除 firewalld 旧规则 ${port}/${proto}? [y/N]: " ans
            if [[ "${ans}" =~ ^[Yy]$ ]]; then
                firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true
                firewall-cmd --reload >/dev/null 2>&1 || true
            fi
            ;;
        nftables|nftables-present)
            log_warn "nftables 旧端口规则请用户自行检查与清理，本脚本不会自动 nft delete"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# 安装 / 卸载 SS2022
# -----------------------------------------------------------------------------
install_ss2022() {
    log_step "安装 / 重装 SS2022 (shadowsocks-rust)"
    if ! install_dependencies; then
        log_error "必需依赖缺失，已中止 SS2022 安装"
        return 1
    fi
    ensure_project_dirs
    hint_time_before_install

    # 与主菜单使用同一判断；安装不完整但已有文件时仍须确认，避免覆盖用户配置。
    local was_installed=0 need_confirm=0
    if is_ss2022_installed; then
        was_installed=1
        need_confirm=1
        log_warn "SS2022 已安装，继续将重装并覆盖配置（旧配置会备份）"
    elif [[ -f "${SS_CONFIG}" || -f "${SS_SERVICE}" ]]; then
        need_confirm=1
        log_warn "检测到未完成安装或残留配置，继续将重新配置（已有配置会备份）"
    elif [[ "$(info_get '.ss2022.installed')" == "true" ]]; then
        log_info "检测到上次安装失败留下的状态标记，将重新尝试安装"
    fi
    if (( need_confirm )); then
        read -r -p "是否继续? [y/N]: " ans
        [[ "${ans}" =~ ^[Yy]$ ]] || { log_info "已取消"; return; }
    fi
    check_unit_owner "${SS_SERVICE_NAME}" "${SS_SERVICE}" || return 1
    if (( ! was_installed )); then
        info_set ".ss2022.installed" "false" || return 1
    fi

    # 选择加密方式
    echo
    echo "请选择 SS2022 加密方式："
    echo "  1) 2022-blake3-aes-128-gcm  (默认)"
    echo "  2) 2022-blake3-aes-256-gcm"
    read -r -p "选择 [1-2，默认 1]: " m
    local method
    case "${m}" in
        2) method="2022-blake3-aes-256-gcm" ;;
        *) method="2022-blake3-aes-128-gcm" ;;
    esac

    # 端口
    local port
    read -r -p "请输入 SS2022 监听端口 [默认随机 20000-60000]: " port || return 1
    if [[ -z "${port}" ]]; then
        port=$(( (RANDOM % 40000) + 20000 ))
    fi

    # 密码
    local password
    read -r -p "是否自动生成 SS2022 密码? [Y/n]: " ans
    if [[ "${ans}" =~ ^[Nn]$ ]]; then
        # 用户自定义 PSK 时必须满足 method 对应长度
        while :; do
            read -r -s -p "请输入 SS2022 密码（base64 编码的 PSK，建议留空自动生成）: " password
            echo
            if [[ -z "${password}" ]]; then
                password="$(generate_ss2022_password "${method}")"
                break
            fi
            if validate_ss2022_psk_by_method "${password}" "${method}"; then
                break
            fi
            log_warn "PSK 校验未通过，请重新输入或留空自动生成"
        done
    else
        password="$(generate_ss2022_password "${method}")"
    fi
    [[ -z "${password}" ]] && { log_error "密码生成失败"; return 1; }
    if [[ "${password}" == "$(info_get '.shadowtls.password')" ]]; then
        log_error "SS2022 密码不可与 ShadowTLS 密码相同"
        return 1
    fi

    # mode（UDP 模式）
    echo "请选择 SS2022 转发模式："
    echo "  1) tcp_and_udp  (默认，TCP+UDP)"
    echo "  2) tcp_only     (仅 TCP；启用 ShadowTLS 时推荐)"
    echo "  3) udp_only     (仅 UDP，少用)"
    read -r -p "选择 [1-3，默认 1]: " mm
    local mode
    case "${mm}" in
        2) mode="tcp_only" ;;
        3) mode="udp_only" ;;
        *) mode="tcp_and_udp" ;;
    esac

    local frontend_port=""
    if [[ "$(info_get '.shadowtls.enabled')" == true ]]; then
        if [[ "${mode}" == udp_only ]]; then
            log_error "ShadowTLS 后端必须支持 TCP"
            return 1
        fi
        frontend_port="$(info_get '.shadowtls.port')"
        [[ "${mode}" != tcp_and_udp ]] || log_warn "启用 ShadowTLS 时 UDP 仅监听本机"
    fi
    while :; do
        if ! is_valid_port "${port}"; then
            log_error "端口非法"
        elif [[ "${port}" == "${frontend_port}" ]]; then
            log_warn "端口不能与 ShadowTLS 相同"
        elif check_ss_port "${port}" "${mode}"; then
            break
        fi
        read -r -p "请输入其它端口: " port || return 1
    done

    # 先确保二进制可用；下载失败时不覆盖之前保存的节点参数。
    if ! ssserver_usable; then
        [[ -e "${SS_BINARY}" ]] && log_warn "已有 ssserver 无法运行，将重新下载兼容的 musl 版本"
        download_shadowsocks_rust "" || { log_error "ssserver 安装失败"; return 1; }
    else
        log_info "ssserver 已存在，跳过下载（可通过主菜单「一键检查更新」更新）"
    fi

    apply_config_change install \
        .ss2022.method "\"${method}\"" .ss2022.password "\"${password}\"" \
        .ss2022.public_port "${port}" .ss2022.local_port "${port}" \
        .ss2022.mode "\"${mode}\"" || return 1
    if [[ "$(info_get '.shadowtls.enabled')" != true ]]; then
        open_firewall_port "${port}" "${mode%_only}"
    fi
    refresh_public_ips
    log_ok "SS2022 安装完成"

    # 自动安装快捷命令（成功/失败均不阻塞主流程；已存在非项目文件时函数自身会拒绝并提示）
    if shortcut_installed; then
        log_info "快捷命令 ss2022 已存在，无需重新创建"
    else
        if install_shortcut_command; then
            log_ok "快捷命令已创建，以后可直接输入 ss2022 打开管理菜单"
        else
            log_warn "快捷命令未能创建，可稍后在「高级设置 → 修复快捷命令」中重试"
        fi
    fi

    # 用户主动安装动作后直接展示完整结果（仅文字链接）
    show_install_result_full
}

uninstall_ss2022() {
    log_step "卸载 SS2022"

    # 依赖检查：ShadowTLS 依赖 SS2022 作为后端，避免悬空
    local stls_enabled stls_installed
    stls_enabled="$(info_get '.shadowtls.enabled')"
    stls_installed="$(info_get '.shadowtls.installed')"
    if [[ "${stls_enabled}" == "true" || "${stls_installed}" == "true" ]]; then
        log_warn "检测到 ShadowTLS 状态：enabled=${stls_enabled:-false} / installed=${stls_installed:-false}"
        log_warn "ShadowTLS 依赖 SS2022 作为后端，若仅卸载 SS2022 将导致 ShadowTLS 悬空（无法转发）"
        echo "请选择处理方式："
        echo "  1) 取消，先在「启用 / 配置 ShadowTLS」子菜单停用或卸载 ShadowTLS，再回来卸载 SS2022（推荐）"
        echo "  2) 现在同时卸载 ShadowTLS（将进入 ShadowTLS 卸载流程，仍需输入 YES）"
        echo "  3) 取消"
        read -r -p "选择 [1-3，默认 1]: " dep_choice
        case "${dep_choice}" in
            2)
                log_info "先进入 ShadowTLS 卸载流程..."
                uninstall_shadowtls || return 1
                if [[ "$(info_get '.shadowtls.installed')" == "true" ]]; then
                    log_warn "ShadowTLS 仍处于已安装状态，取消 SS2022 卸载以避免悬空"
                    return
                fi
                ;;
            *)
                log_info "已取消 SS2022 卸载"
                return
                ;;
        esac
    fi

    echo "将删除以下路径（仅限本项目）："
    echo "  ${SS_BINARY}"
    echo "  ${SS_CONFIG}"
    echo "  ${SS_SERVICE}"
    echo "  ${SS_DIR}（仅当为空）"
    read -r -p "请输入 YES 确认删除： " ans
    [[ "${ans}" == "YES" ]] || { log_info "已取消"; return; }
    backup_config "${SS_SERVICE}" || return 1
    backup_config "${SS_CONFIG}" || return 1
    stop_managed_unit "${SS_SERVICE_NAME}" "${SS_SERVICE}" || return 1
    rm -f -- "${SS_SERVICE}" "${SS_CONFIG}" "${SS_BINARY}" || return 1
    rmdir "${SS_DIR}" 2>/dev/null || true
    systemctl daemon-reload || return 1
    info_set .ss2022.installed false || return 1
    info_set .ss2022.binary_version null || return 1
    log_ok "SS2022 已卸载"
}

# -----------------------------------------------------------------------------
# ShadowTLS 启用 / 停用 / 卸载
# -----------------------------------------------------------------------------
test_tls13_domain() {
    local domain="$1" port="${2:-443}"
    if ! getent hosts "${domain}" >/dev/null 2>&1; then
        log_warn "域名 ${domain} 解析失败（仅警告）"
        return 1
    fi
    if command -v openssl >/dev/null 2>&1; then
        local out
        out="$(echo | timeout 6 openssl s_client -servername "${domain}" -connect "${domain}:${port}" -tls1_3 2>&1 | head -n 30)"
        if echo "${out}" | grep -q "TLSv1.3"; then
            return 0
        fi
        log_warn "未确认 ${domain}:${port} 支持 TLS 1.3（仅警告）"
        return 1
    fi
    return 0
}

enable_shadowtls() {
    log_step "启用 ShadowTLS v3"
    if ! is_ss2022_installed; then
        log_error "请先安装 SS2022"; return 1
    fi
    if ! install_dependencies; then
        log_error "必需依赖缺失，已中止 ShadowTLS 启用"
        return 1
    fi
    ensure_project_dirs
    hint_time_before_install

    check_unit_owner "${STLS_SERVICE_NAME}" "${STLS_SERVICE}" || return 1
    if ! shadowtls_usable; then
        download_shadowtls "" || { log_error "shadow-tls 安装失败"; return 1; }
    else
        log_info "shadow-tls 已存在，跳过下载（可通过主菜单「一键检查更新」更新）"
    fi

    # 端口
    local stls_port
    while :; do
        read -r -p "请输入 ShadowTLS 公网端口 [默认 8443，常见 443/8443/2053/2087]: " stls_port || return 1
        [[ -z "${stls_port}" ]] && stls_port=8443
        is_valid_port "${stls_port}" || { log_error "端口非法"; continue; }
        check_stls_port "${stls_port}" || continue
        break
    done

    # 伪装域名
    echo "推荐的伪装域名示例（仅建议，可自行输入其它支持 TLS 1.3 的域名）："
    local i=1
    for d in "${STLS_DEFAULT_DOMAINS[@]}"; do
        echo "  $i) ${d}"
        ((i++))
    done
    local domain
    while :; do
        read -r -p "请输入伪装域名（或选编号 1-${#STLS_DEFAULT_DOMAINS[@]}）: " domain
        if [[ "${domain}" =~ ^[0-9]+$ ]] && (( domain >= 1 && domain <= ${#STLS_DEFAULT_DOMAINS[@]} )); then
            domain="${STLS_DEFAULT_DOMAINS[$((domain-1))]}"
        fi
        is_valid_domain "${domain}" || { log_error "域名格式错误"; continue; }
        break
    done
    test_tls13_domain "${domain}" 443 || log_warn "继续使用 ${domain}（检测失败不阻止安装）"

    # 密码（不与 SS2022 重复）
    local stls_password ss_password
    ss_password="$(info_get '.ss2022.password')"
    while :; do
        stls_password="$(generate_shadowtls_password)"
        [[ -n "${stls_password}" ]] || { log_error "密码生成失败"; return 1; }
        [[ "${stls_password}" != "${ss_password}" ]] && break
    done
    read -r -p "是否自定义 ShadowTLS 密码? [y/N]: " ans
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
        local p1
        read -r -s -p "请输入 ShadowTLS 密码（留空使用自动生成）: " p1; echo
        if [[ -n "${p1}" ]]; then
            if [[ "${p1}" == "${ss_password}" ]]; then
                log_error "ShadowTLS 密码不可与 SS2022 密码相同"
                return 1
            fi
            stls_password="${p1}"
        fi
    fi

    # SS2022 本机端口
    local ss_local_port
    ss_local_port="$(info_get '.ss2022.local_port')"
    if [[ -z "${ss_local_port}" || "${ss_local_port}" == "0" ]]; then
        ss_local_port="$(info_get '.ss2022.public_port')"
    fi

    local mode old_mode old_pub_port
    old_mode="$(info_get '.ss2022.mode')"
    old_pub_port="$(info_get '.ss2022.public_port')"
    mode="${old_mode}"
    log_info "ShadowTLS 仅转发 TCP。启用后 SS2022 只监听本机，保留 UDP 也不能通过公网直连。"
    read -r -p "是否将 SS2022 切换为 tcp_only? [Y/n]: " ans
    if [[ ! "${ans}" =~ ^[Nn]$ ]]; then
        mode=tcp_only
    elif [[ "${mode}" == udp_only ]]; then
        log_error "ShadowTLS 后端必须支持 TCP"
        return 1
    fi
    check_ss_port "${ss_local_port}" "${mode}" || return 1
    apply_config_change enable \
        .shadowtls.enabled true .shadowtls.installed true .shadowtls.port "${stls_port}" \
        .shadowtls.password "$(jq -nr --arg v "${stls_password}" '$v|tojson')" \
        .shadowtls.tls_domain "\"${domain}\"" .shadowtls.tls_port 443 \
        .ss2022.local_port "${ss_local_port}" .ss2022.mode "\"${mode}\"" || return 1

    open_firewall_port "${stls_port}" tcp
    if [[ -n "${old_pub_port}" && "${old_pub_port}" != 0 && "${old_pub_port}" != "${stls_port}" ]]; then
        log_info "SS2022 旧公网端口 ${old_pub_port} 不再需要公网放行"
        suggest_close_ss_port "${old_pub_port}" "${old_mode}"
    fi
    log_ok "ShadowTLS v3 已启用"
    # 启用成功后直接展示完整推荐链接（仅文字链接）
    show_shadowtls_enable_result_full
}

disable_shadowtls() {
    log_step "停用 ShadowTLS（保留二进制和配置文件）"
    [[ "$(info_get '.shadowtls.enabled')" == true ]] || { log_info "ShadowTLS 当前未启用"; return; }
    if is_ss2022_installed; then
        local port mode
        port="$(info_get '.ss2022.public_port')"
        mode="$(info_get '.ss2022.mode')"
        check_ss_port "${port}" "${mode}" || return 1
        apply_config_change disable .shadowtls.enabled false || return 1
        open_firewall_port "${port}" "${mode%_only}"
        log_ok "ShadowTLS 已停用，SS2022 已切回公网监听"
    else
        stop_managed_unit "${STLS_SERVICE_NAME}" "${STLS_SERVICE}" || return 1
        info_set .shadowtls.enabled false || return 1
        log_warn "SS2022 未安装，已停用 ShadowTLS，跳过 SS2022 恢复与重启"
    fi
}

uninstall_shadowtls() {
    log_step "卸载 ShadowTLS"
    echo "将删除以下路径（仅限本项目）："
    echo "  ${STLS_BINARY}"
    echo "  ${STLS_ENV}"
    echo "  ${STLS_SERVICE}"
    echo "  ${STLS_DIR}（仅当为空）"
    read -r -p "请输入 YES 确认删除： " ans
    [[ "${ans}" == "YES" ]] || { log_info "已取消"; return; }
    backup_config "${STLS_SERVICE}" || return 1
    backup_config "${STLS_ENV}" || return 1
    if [[ "$(info_get '.shadowtls.enabled')" == true ]]; then
        disable_shadowtls || return 1
    else
        stop_managed_unit "${STLS_SERVICE_NAME}" "${STLS_SERVICE}" || return 1
    fi
    rm -f -- "${STLS_SERVICE}" "${STLS_ENV}" "${STLS_BINARY}" || return 1
    rmdir "${STLS_DIR}" 2>/dev/null || true
    systemctl daemon-reload || return 1
    info_set .shadowtls.installed false || return 1
    info_set .shadowtls.binary_version null || return 1
    log_ok "ShadowTLS 已卸载"
}

# -----------------------------------------------------------------------------
# 快捷命令 wrapper：/usr/local/bin/ss2022
# 用 wrapper 脚本而非软链接；通过标记 ${SHORTCUT_MARKER} 识别归属
# -----------------------------------------------------------------------------

# 返回 0 表示本项目的快捷命令已安装；其它情况返回 1
shortcut_installed() {
    [[ -f "${SHORTCUT_PATH}" ]] && grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null
}

# 创建 / 覆盖更新 wrapper
install_shortcut_command() {
    log_step "安装快捷命令 ${SHORTCUT_PATH}"
    # 解析当前脚本真实路径
    local real_path
    real_path="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null)"
    if [[ -z "${real_path}" || ! -f "${real_path}" ]]; then
        real_path="/root/ss2022-shadowtls-manager/ss2022-shadowtls-manager.sh"
        log_warn "无法解析当前脚本真实路径，回退到默认：${real_path}"
    fi

    # 已存在文件的归属判定
    if [[ -e "${SHORTCUT_PATH}" ]]; then
        if grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null; then
            log_info "已存在本项目创建的快捷命令，将覆盖更新"
        else
            log_error "${SHORTCUT_PATH} 已存在且不是本项目创建（缺少标记），拒绝覆盖"
            suggest "请手动检查该文件后再决定是否安装快捷命令"
            return 1
        fi
    fi

    # 通过临时文件写入，再 install -m 0755
    local tmp
    if ! tmp="$(mktemp -t ss2022-wrap.XXXXXX 2>/dev/null)" \
            || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    cat > "${tmp}" <<EOF
#!/usr/bin/env bash
# ${SHORTCUT_MARKER}
exec "${real_path}" "\$@"
EOF
    if ! install -m 0755 "${tmp}" "${SHORTCUT_PATH}"; then
        safe_remove_tmpfile "${tmp}"
        log_error "安装快捷命令失败：${SHORTCUT_PATH}"
        return 1
    fi
    safe_remove_tmpfile "${tmp}"
    log_ok "已安装快捷命令：${SHORTCUT_PATH}"
    log_info "以后可以直接输入 ss2022 打开管理菜单"
}

# 仅删除带本项目标记的 wrapper；其它同名文件一律不动
remove_shortcut_command() {
    log_step "删除快捷命令 ${SHORTCUT_PATH}"
    if [[ ! -e "${SHORTCUT_PATH}" ]]; then
        log_info "${SHORTCUT_PATH} 不存在，跳过"
        return 0
    fi
    if ! grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null; then
        log_error "${SHORTCUT_PATH} 不是本项目创建（缺少标记 \"${SHORTCUT_MARKER}\"），拒绝删除"
        suggest "请手动检查该文件后再决定是否删除"
        return 1
    fi
    if rm -f -- "${SHORTCUT_PATH}"; then
        log_ok "已删除：${SHORTCUT_PATH}"
    else
        log_error "删除失败：${SHORTCUT_PATH}"
        return 1
    fi
}

# 一键完整卸载：仅删除本项目创建的内容；不动 nftables / apt 包 / 其它代理
uninstall_all() {
    log_step "一键完整卸载"
    hr
    cat <<EOF
将停止并禁用以下服务（如存在）：
  - ${STLS_SERVICE_NAME}
  - ${SS_SERVICE_NAME}

将删除以下路径（仅限本项目）：
  - ${STLS_BINARY}
  - ${SS_BINARY}
  - ${SS_CONFIG}
  - ${STLS_ENV}
  - ${SS_SERVICE}
  - ${STLS_SERVICE}
  - ${PROJECT_ETC}/        （含 info.json / backup）
  - ${SS_DIR}/             （仅当为空时删除目录本身）
  - ${STLS_DIR}/           （仅当为空时删除目录本身）
  - ${SHORTCUT_PATH}        （仅当包含标记 "${SHORTCUT_MARKER}" 时；否则跳过）

不会删除：
  - 任何 nftables 规则 / /etc/nftables.conf
  - nftables-nat-rust-enhanced 项目
  - /usr/local/sbin/ 下非本项目文件
  - 其它代理程序
  - 已安装的 apt / dnf / yum 包（curl / jq / chrony / wget 等）
  - 防火墙的 ufw / firewalld 端口规则（请按需自行清理）

一键完整卸载将直接删除本项目配置和服务文件。
不会备份。
请确认你已经保存好节点信息。

此操作不可逆。

如需保留配置或后续可恢复，请改用：
  启用 / 配置 ShadowTLS → 卸载 ShadowTLS
  高级设置 → 修改 SS2022 → 卸载 SS2022（单独）

这两个单独卸载会自动备份配置。
EOF
    hr
    echo "请输入 YES 确认完整卸载:"
    read -r ans
    [[ "${ans}" == "YES" ]] || { log_info "已取消"; return; }

    # 0) 在停服前快照"将要释放的端口"
    local pre_ss_public_port pre_ss_local_port pre_stls_port pre_ss_mode
    pre_ss_public_port="$(info_get '.ss2022.public_port')"
    pre_ss_local_port="$(info_get '.ss2022.local_port')"
    pre_stls_port="$(info_get '.shadowtls.port')"
    pre_ss_mode="$(info_get '.ss2022.mode')"

    # v1.0.0：一键完整卸载按设计不再备份，直接进入清理流程

    # 1) 仅停止本项目的 systemd 单元
    stop_project_services_strict || return 1

    local services_state_ss services_state_stls
    if systemctl is-active --quiet "${SS_SERVICE_NAME}"   2>/dev/null; then
        services_state_ss="仍在运行（异常）"
    else
        services_state_ss="已停止 / 不存在"
    fi
    if systemctl is-active --quiet "${STLS_SERVICE_NAME}" 2>/dev/null; then
        services_state_stls="仍在运行（异常）"
    else
        services_state_stls="已停止 / 不存在"
    fi

    # 3) 删除本项目文件（每个路径明确写出，避免宽泛 rm -rf）
    local removed=()
    local skipped=()
    local cleanup_failed=0

    _safe_rm_file() {
        local p="$1"
        if [[ -e "${p}" || -L "${p}" ]]; then
            if rm -f -- "${p}"; then
                removed+=("${p}")
            else
                skipped+=("${p}（删除失败）")
                cleanup_failed=1
            fi
        else
            skipped+=("${p}（不存在）")
        fi
    }

    _safe_rm_file "${STLS_SERVICE}"
    _safe_rm_file "${SS_SERVICE}"
    _safe_rm_file "${STLS_ENV}"
    _safe_rm_file "${SS_CONFIG}"
    _safe_rm_file "${STLS_BINARY}"
    _safe_rm_file "${SS_BINARY}"

    # 快捷命令 wrapper：必须带项目标记才删除，否则跳过保护
    local shortcut_state
    if [[ -e "${SHORTCUT_PATH}" ]]; then
        if grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null; then
            if rm -f -- "${SHORTCUT_PATH}" 2>/dev/null; then
                removed+=("${SHORTCUT_PATH}")
                shortcut_state="已删除"
            else
                skipped+=("${SHORTCUT_PATH}（删除失败）")
                shortcut_state="删除失败"
                cleanup_failed=1
            fi
        else
            skipped+=("${SHORTCUT_PATH}（不是本项目创建，保留）")
            shortcut_state="不是本项目创建，保留"
        fi
    else
        skipped+=("${SHORTCUT_PATH}（不存在）")
        shortcut_state="不存在"
    fi

    # 4) PROJECT_ETC：项目自有目录，整目录删除（路径前缀严格校验，含 info.json / backup）
    local etc_state
    if [[ -d "${PROJECT_ETC}" && "${PROJECT_ETC}" == "/etc/ss2022-shadowtls-manager" ]]; then
        if rm -rf -- "${PROJECT_ETC}" 2>/dev/null; then
            removed+=("${PROJECT_ETC}/")
            etc_state="已删除"
        else
            skipped+=("${PROJECT_ETC}/（删除失败）")
            etc_state="删除失败"
            cleanup_failed=1
        fi
    else
        skipped+=("${PROJECT_ETC}/（不存在或路径不匹配，跳过）")
        etc_state="不存在"
    fi

    # 5) SS_DIR / STLS_DIR：仅当为空时删除目录本身
    if [[ -d "${SS_DIR}" ]]; then
        if rmdir "${SS_DIR}" 2>/dev/null; then
            removed+=("${SS_DIR}/")
        else
            skipped+=("${SS_DIR}/（非空或删除失败，保留）")
        fi
    fi
    if [[ -d "${STLS_DIR}" ]]; then
        if rmdir "${STLS_DIR}" 2>/dev/null; then
            removed+=("${STLS_DIR}/")
        else
            skipped+=("${STLS_DIR}/（非空或删除失败，保留）")
        fi
    fi

    # 6) systemd 重载 + reset-failed
    systemctl daemon-reload || cleanup_failed=1
    systemctl reset-failed "${SS_SERVICE_NAME}" "${STLS_SERVICE_NAME}" >/dev/null 2>&1 || true

    # 7) 仅报告占用，不按进程名推断归属
    _port_state_after_uninstall() {
        local port="$1" proto="${2:-tcp}"
        [[ -z "${port}" || "${port}" == "0" ]] && { echo "未配置"; return; }
        if ! _port_in_use "${port}" "${proto}"; then
            echo "已释放"
            return
        fi
        echo "仍有进程占用（详见下方明细，未终止进程）"
    }
    local port_state_ss_pub port_state_ss_local port_state_stls
    port_state_ss_pub="$(_port_state_after_uninstall "${pre_ss_public_port}" tcp)"
    port_state_ss_local="$(_port_state_after_uninstall "${pre_ss_local_port}" tcp)"
    port_state_stls="$(_port_state_after_uninstall "${pre_stls_port}" tcp)"

    # 8) 总结
    hr
    local result="一键完整卸载完成"
    if (( cleanup_failed )); then
        result="卸载未完成，请检查上方报错及下方路径"
        log_error "${result}"
    else
        log_ok "${result}"
    fi
    cat <<EOF

=== ${result} ===

已处理：
- SS2022 服务      ：${services_state_ss}
- ShadowTLS 服务   ：${services_state_stls}
- ssserver 二进制  ：$( [[ -e "${SS_BINARY}"   ]] && echo "仍存在（异常）" || echo "已删除/不存在" )
- shadow-tls 二进制：$( [[ -e "${STLS_BINARY}" ]] && echo "仍存在（异常）" || echo "已删除/不存在" )
- 快捷命令 ss2022  ：${shortcut_state}
- 项目状态目录     ：${etc_state}
- SS2022 公网端口 ${pre_ss_public_port:-未配置}/tcp ：${port_state_ss_pub}
- SS2022 本机端口 ${pre_ss_local_port:-未配置}/tcp  ：${port_state_ss_local}
- ShadowTLS 端口  ${pre_stls_port:-未配置}/tcp     ：${port_state_stls}

未备份：一键完整卸载按设计直接删除本项目配置。如需保留配置，请使用「启用 / 配置 ShadowTLS → 卸载 ShadowTLS」或「高级设置 → 修改 SS2022 → 卸载 SS2022（单独）」单独卸载。

说明：
- 时间同步是系统级状态（systemd-timesyncd / chronyd），与本项目无关；状态栏继续显示「已同步」属于正常。
- 本脚本不会删除 nftables 规则与 /etc/nftables.conf；nftables-nat-rust-enhanced 项目未触碰。
- ufw / firewalld 端口放行规则未自动清理，可按需手动 ufw delete / firewall-cmd --remove-port。
- sysctl BBR 配置文件 ${SYSCTL_CONF}（若曾启用）仍保留，可手动删除后 sysctl --system。
- 如端口仍被占用，请根据下方明细自行处理。

EOF

    if (( ${#removed[@]} > 0 )); then
        echo "已删除路径明细："
        printf '  - %s\n' "${removed[@]}"
        echo
    fi
    if (( ${#skipped[@]} > 0 )); then
        echo "跳过 / 保留路径明细："
        printf '  - %s\n' "${skipped[@]}"
        echo
    fi
    # 仍被占用的端口给出占用进程明细
    local p
    if [[ "${pre_ss_mode}" != tcp_only && -n "${pre_ss_local_port}" && "${pre_ss_local_port}" != 0 ]]; then
        echo "SS2022 端口 ${pre_ss_local_port}/udp：$(_port_state_after_uninstall "${pre_ss_local_port}" udp)"
        if _port_in_use "${pre_ss_local_port}" udp; then _port_occupiers "${pre_ss_local_port}" udp; fi
    fi
    for p in "${pre_ss_public_port}" "${pre_ss_local_port}" "${pre_stls_port}"; do
        [[ -z "${p}" || "${p}" == "0" ]] && continue
        if _port_in_use "${p}" tcp; then
            echo "端口 ${p}/tcp 当前占用者："
            _port_occupiers "${p}" tcp
            echo
        fi
    done
    hr
    return "${cleanup_failed}"
}

# -----------------------------------------------------------------------------
# SS2022 / ShadowTLS 参数修改
# -----------------------------------------------------------------------------
modify_ss2022_port() {
    is_ss2022_installed || { log_error "请先安装 SS2022"; return 1; }
    local old_pub old_local mode new
    old_pub="$(info_get '.ss2022.public_port')"
    old_local="$(info_get '.ss2022.local_port')"
    mode="$(info_get '.ss2022.mode')"
    while :; do
        read -r -p "请输入 SS2022 新端口（当前公网/本机: ${old_pub}/${old_local}）: " new || return 1
        is_valid_port "${new}" || { log_error "端口非法"; continue; }
        if is_shadowtls_enabled_real && [[ "${new}" == "$(info_get '.shadowtls.port')" ]]; then
            log_error "端口不能与 ShadowTLS 相同"; continue
        fi
        check_ss_port "${new}" "${mode}" && break
    done
    if is_shadowtls_enabled_real; then
        apply_config_change backend .ss2022.local_port "${new}" || return 1
    else
        apply_config_change ss .ss2022.local_port "${new}" .ss2022.public_port "${new}" || return 1
        open_firewall_port "${new}" "${mode%_only}"
        if [[ -n "${old_pub}" && "${old_pub}" != 0 && "${old_pub}" != "${new}" ]]; then
            suggest_close_ss_port "${old_pub}" "${mode}"
        fi
    fi
    log_ok "SS2022 端口已修改为 ${new}"
}

modify_ss2022_password() {
    is_ss2022_installed || { log_error "请先安装 SS2022"; return 1; }
    local method new
    method="$(info_get '.ss2022.method')"
    read -r -p "是否自动生成新密码? [Y/n]: " a
    if [[ "${a}" =~ ^[Nn]$ ]]; then
        # 用户自定义 PSK 时必须满足 method 对应长度
        while :; do
            read -r -s -p "请输入新密码（base64 PSK，留空取消修改）: " new; echo
            if [[ -z "${new}" ]]; then
                log_info "已取消修改"
                return
            fi
            if validate_ss2022_psk_by_method "${new}" "${method}"; then
                break
            fi
            log_warn "PSK 校验未通过，请重新输入或留空取消"
        done
    else
        new="$(generate_ss2022_password "${method}")"
    fi
    [[ -z "${new}" ]] && { log_error "密码为空"; return 1; }
    local stls_pw
    stls_pw="$(info_get '.shadowtls.password')"
    if [[ "${new}" == "${stls_pw}" ]]; then
        log_error "新密码与 ShadowTLS 密码相同，拒绝"
        return 1
    fi
    apply_config_change ss .ss2022.password "\"${new}\"" || return 1
    log_ok "SS2022 密码已更新"
}

modify_ss2022_method() {
    is_ss2022_installed || { log_error "请先安装 SS2022"; return 1; }
    echo "选择新的加密方式："
    echo "  1) 2022-blake3-aes-128-gcm"
    echo "  2) 2022-blake3-aes-256-gcm"
    read -r -p "选择 [1-2]: " m
    local method
    case "${m}" in
        1) method="2022-blake3-aes-128-gcm" ;;
        2) method="2022-blake3-aes-256-gcm" ;;
        *) log_error "无效选择"; return 1 ;;
    esac
    local new stls_pw
    stls_pw="$(info_get '.shadowtls.password')"
    # 重新生成 SS2022 密码，并确保不与 ShadowTLS 密码相同（H2-B 不变式）
    while :; do
        new="$(generate_ss2022_password "${method}")"
        [[ -z "${new}" ]] && { log_error "密码生成失败"; return 1; }
        [[ -z "${stls_pw}" || "${new}" != "${stls_pw}" ]] && break
    done
    apply_config_change ss .ss2022.method "\"${method}\"" .ss2022.password "\"${new}\"" || return 1
    log_ok "加密方式已更新为 ${method}，密码已重新生成"
}

modify_stls_port() {
    is_ss2022_installed && is_shadowtls_enabled_real || { log_error "请先安装 SS2022 并启用 ShadowTLS"; return 1; }
    local old new
    old="$(info_get '.shadowtls.port')"
    while :; do
        read -r -p "请输入 ShadowTLS 新端口（当前 ${old}）: " new || return 1
        is_valid_port "${new}" || { log_error "端口非法"; continue; }
        check_stls_port "${new}" && break
    done
    apply_config_change stls .shadowtls.port "${new}" || return 1
    open_firewall_port "${new}" tcp
    # 仅当旧端口非空、非 0、与新端口不同时才建议清理（H2-G 守卫）
    if [[ -n "${old}" && "${old}" != "0" && "${old}" != "${new}" ]]; then
        suggest_close_port "${old}" tcp
    fi
    log_ok "ShadowTLS 端口已修改为 ${new}"
}

modify_stls_password() {
    is_ss2022_installed && is_shadowtls_enabled_real || { log_error "请先安装 SS2022 并启用 ShadowTLS"; return 1; }
    local new ss_pw
    ss_pw="$(info_get '.ss2022.password')"
    read -r -p "是否自动生成新密码? [Y/n]: " a
    if [[ "${a}" =~ ^[Nn]$ ]]; then
        read -r -s -p "请输入新 ShadowTLS 密码: " new; echo
    else
        while :; do
            new="$(generate_shadowtls_password)"
            [[ "${new}" != "${ss_pw}" ]] && break
        done
    fi
    [[ -z "${new}" ]] && { log_error "密码为空"; return 1; }
    [[ "${new}" == "${ss_pw}" ]] && { log_error "不可与 SS2022 密码相同"; return 1; }
    apply_config_change stls .shadowtls.password "$(jq -nr --arg v "${new}" '$v|tojson')" || return 1
    log_ok "ShadowTLS 密码已更新"
}

modify_stls_domain() {
    is_ss2022_installed && is_shadowtls_enabled_real || { log_error "请先安装 SS2022 并启用 ShadowTLS"; return 1; }
    local d
    while :; do
        read -r -p "请输入新伪装域名: " d
        is_valid_domain "${d}" || { log_error "域名格式错误"; continue; }
        break
    done
    test_tls13_domain "${d}" 443 || log_warn "继续使用 ${d}"
    apply_config_change stls .shadowtls.tls_domain "\"${d}\"" || return 1
    log_ok "ShadowTLS 伪装域名已更新"
}

# -----------------------------------------------------------------------------
# 监听模式 / 域名 设置
# -----------------------------------------------------------------------------
set_listen_mode_interactive() {
    echo "监听模式："
    echo "  1) 仅 IPv4"
    echo "  2) 仅 IPv6"
    echo "  3) IPv4 + IPv6 双栈（默认）"
    read -r -p "选择 [1-3]: " m
    local mode
    case "${m}" in
        1) mode="ipv4" ;;
        2) mode="ipv6" ;;
        *) mode="dual" ;;
    esac

    # IPv6 / dual 时若未检测到公网 IPv6，先给出非阻塞提示（H2-H）
    if [[ "${mode}" == "ipv6" || "${mode}" == "dual" ]]; then
        local cur_v6
        cur_v6="$(info_get '.network.ipv6')"
        if [[ -z "${cur_v6}" ]]; then
            log_warn "当前未检测到公网 IPv6。IPv6 是否可用取决于 VPS、系统、防火墙和客户端网络。建议先使用「检测公网 IP」确认。"
        fi
    fi
    # 双栈情况下提示 bindv6only
    if [[ "${mode}" == "dual" ]]; then
        local v
        v="$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
        if [[ "${v}" == "1" ]]; then
            log_warn "系统 bindv6only=1，IPv6 socket 不会同时接受 IPv4，请确认是否手动开启 IPv4 监听"
        fi
    fi
    if [[ -n "${pending_info}" ]] || ! is_ss2022_installed; then
        info_set .network.listen_mode "\"${mode}\"" || return 1
    else
        apply_config_change listen .network.listen_mode "\"${mode}\"" || return 1
    fi
    log_info "监听模式：${mode}"
}

set_server_domain() {
    local d
    read -r -p "请输入服务器域名（留空清除）: " d
    if [[ -z "${d}" ]]; then
        info_set ".network.domain" "\"\"" || return 1
        log_ok "已清除域名设置"
        return
    fi
    is_valid_domain "${d}" || { log_error "域名格式错误"; return 1; }
    info_set ".network.domain" "\"${d}\"" || return 1
    log_ok "域名已设置：${d}"
}

# -----------------------------------------------------------------------------
# 链接 / 配置生成
# -----------------------------------------------------------------------------
# 生成普通 SS2022 ss:// 链接
generate_ss_uri() {
    local server="$1" port="$2" tag="$3"
    local method password userinfo b64 enc_tag
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    userinfo="${method}:${password}"
    b64="$(printf '%s' "${userinfo}" | b64_url_encode)"
    enc_tag="$(url_encode "${tag}")"
    local server_fmt
    server_fmt="$(format_server_address "${server}")"
    printf 'ss://%s@%s:%s#%s\n' "${b64}" "${server_fmt}" "${port}" "${enc_tag}"
}

# 生成 SS2022 + ShadowTLS 合并链接（SIP002 plugin URI）
generate_ss_shadowtls_uri() {
    local server="$1" port="$2" tag="$3"
    local method password stls_pw domain
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    stls_pw="$(info_get '.shadowtls.password')"
    domain="$(info_get '.shadowtls.tls_domain')"
    local userinfo b64 enc_tag
    userinfo="${method}:${password}"
    b64="$(printf '%s' "${userinfo}" | b64_url_encode)"
    enc_tag="$(url_encode "${tag}")"
    local server_fmt
    server_fmt="$(format_server_address "${server}")"
    local plugin_raw plugin_enc
    plugin_raw="shadow-tls;host=${domain};password=${stls_pw};version=3"
    plugin_enc="$(url_encode "${plugin_raw}")"
    printf 'ss://%s@%s:%s/?plugin=%s#%s\n' "${b64}" "${server_fmt}" "${port}" "${plugin_enc}" "${enc_tag}"
}

# sing-box 客户端配置（outbound 形式，shadowtls + shadowsocks detour）
generate_singbox_config() {
    local server="$1" port="$2" tag="$3"
    local method password stls_pw domain
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    stls_pw="$(info_get '.shadowtls.password')"
    domain="$(info_get '.shadowtls.tls_domain')"

    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        cat <<EOF
# ===== sing-box 配置（SS2022 + ShadowTLS v3） =====
# 注意：
#   - SS + ShadowTLS 合并链接（ss://...?plugin=...）并非所有客户端都支持
#   - 若客户端无法导入合并链接，请优先使用下方 sing-box 手动配置
#   - 建议 sing-box >= 1.8（utls + shadowtls outbound 在新版本上更稳定）
#   - sing-box 字段命名可能随版本变化，请以当前 sing-box 文档为准
#   - JSON 本身不支持 # 注释，复制使用时请删除以 # 开头的所有注释行
{
  "outbounds": [
    {
      "type": "shadowsocks",
      "tag": "${tag}",
      "server": "${server}",
      "server_port": ${port},
      "method": "${method}",
      "password": "${password}",
      "detour": "shadowtls-${tag}"
    },
    {
      "type": "shadowtls",
      "tag": "shadowtls-${tag}",
      "server": "${server}",
      "server_port": ${port},
      "version": 3,
      "password": "${stls_pw}",
      "tls": {
        "enabled": true,
        "server_name": "${domain}",
        "utls": { "enabled": true, "fingerprint": "chrome" }
      }
    }
  ]
}
# ===== sing-box 配置结束 =====
EOF
    else
        cat <<EOF
# ===== sing-box 配置（SS2022 纯直连） =====
# 注意：JSON 本身不支持 # 注释，复制使用时请删除以 # 开头的所有注释行
{
  "outbounds": [
    {
      "type": "shadowsocks",
      "tag": "${tag}",
      "server": "${server}",
      "server_port": ${port},
      "method": "${method}",
      "password": "${password}"
    }
  ]
}
# ===== sing-box 配置结束 =====
EOF
    fi
}

# mihomo / Clash Meta 配置（YAML，格式可能随版本变化）
generate_mihomo_config() {
    local server="$1" port="$2" tag="$3"
    local method password stls_pw domain
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    stls_pw="$(info_get '.shadowtls.password')"
    domain="$(info_get '.shadowtls.tls_domain')"

    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        cat <<EOF
# ===== mihomo / Clash Meta 配置（SS2022 + ShadowTLS v3） =====
# 注意：
#   - SS + ShadowTLS 合并链接（ss://...?plugin=...）并非所有客户端都支持
#   - 若客户端无法导入合并链接，请优先使用下方 mihomo / Clash Meta 手动配置
#   - 建议使用较新 mihomo 内核（约 >= 1.18）；Clash Premium 不一定支持 ShadowTLS plugin
#   - plugin / plugin-opts 字段命名可能随 mihomo / Clash Meta 版本变化，请以当前文档为准
#   - server / cipher 加双引号以避免 IPv6 字面量与含 "-" 的字符串在 YAML 中被误解析
proxies:
  - name: "${tag}"
    type: ss
    server: "${server}"
    port: ${port}
    cipher: "${method}"
    password: "${password}"
    plugin: shadow-tls
    client-fingerprint: chrome
    plugin-opts:
      host: "${domain}"
      password: "${stls_pw}"
      version: 3
# ===== mihomo / Clash Meta 配置结束 =====
EOF
    else
        cat <<EOF
# ===== mihomo / Clash Meta 配置（SS2022 纯直连） =====
# 注意：server 加双引号以避免 IPv6 字面量在 YAML 中被误解析
proxies:
  - name: "${tag}"
    type: ss
    server: "${server}"
    port: ${port}
    cipher: "${method}"
    password: "${password}"
# ===== mihomo / Clash Meta 配置结束 =====
EOF
    fi
}

# -----------------------------------------------------------------------------
# 节点信息展示（默认遮蔽敏感信息）
# -----------------------------------------------------------------------------
mask_secret() {
    local s="$1"
    local n=${#s}
    if (( n <= 6 )); then
        printf '******'
    else
        printf '%s***%s' "${s:0:3}" "${s: -3}"
    fi
}

print_endpoints_header() {
    # H3-F：在函数开头一次性读取常用字段，复用 resolve_recommended_port 端口决策
    local v4 v6 domain stls_enabled port type_label
    v4="$(info_get '.network.ipv4')"
    v6="$(info_get '.network.ipv6')"
    domain="$(info_get '.network.domain')"
    stls_enabled="$(info_get '.shadowtls.enabled')"
    port="$(resolve_recommended_port)"
    if [[ "${stls_enabled}" == "true" ]]; then
        type_label="ShadowTLS v3"
    else
        type_label="SS2022 (公网直连)"
    fi
    hr
    echo "服务器入口："
    echo "  类型：${type_label}"
    echo "  端口：${port}"
    [[ -n "${v4}" ]]     && echo "  IPv4 ：${v4}"
    [[ -n "${v6}" ]]     && echo "  IPv6 ：${v6}"
    [[ -n "${domain}" ]] && echo "  域名 ：${domain}"
    hr
}

# 收集可用 server 列表 (ipv4 / ipv6 / domain)
collect_servers() {
    local v4 v6 domain mode
    v4="$(info_get '.network.ipv4')"
    v6="$(info_get '.network.ipv6')"
    domain="$(info_get '.network.domain')"
    mode="$(info_get '.network.listen_mode')"
    local out=""
    case "${mode}" in
        ipv4) [[ -n "${v4}" ]] && out+="ipv4|${v4}|IPv4"$'\n' ;;
        ipv6) [[ -n "${v6}" ]] && out+="ipv6|${v6}|IPv6"$'\n' ;;
        *)
            [[ -n "${v4}" ]] && out+="ipv4|${v4}|IPv4"$'\n'
            [[ -n "${v6}" ]] && out+="ipv6|${v6}|IPv6"$'\n'
            ;;
    esac
    [[ -n "${domain}" ]] && out+="domain|${domain}|Domain"$'\n'
    printf '%s' "${out}"
}

# H3-E 公共 helper：
#   - resolve_recommended_port: ShadowTLS 启用→ stls.port；否则→ ss2022.public_port
#   - resolve_recommended_mode_label: "SS2022 + ShadowTLS" 或 "SS2022"
#   - get_available_servers: collect_servers 的语义别名（便于阅读）
resolve_recommended_port() {
    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        info_get '.shadowtls.port'
    else
        info_get '.ss2022.public_port'
    fi
}
resolve_recommended_mode_label() {
    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        echo "SS2022 + ShadowTLS"
    else
        echo "SS2022"
    fi
}
get_available_servers() {
    collect_servers
}

# 推荐节点地址（用于 Shadowrocket / Surge 手动配置等单值场景）
#   优先级：用户设置的域名 → 公网 IPv4 → 公网 IPv6 → 空
#   返回原始字符串；IPv6 不带括号（手动配置字段通常不需要 [ ]）
resolve_preferred_server() {
    local d v4 v6
    d="$(info_get '.network.domain')"
    v4="$(info_get '.network.ipv4')"
    v6="$(info_get '.network.ipv6')"
    if [[ -n "${d}" ]]; then
        printf '%s' "${d}"
    elif [[ -n "${v4}" ]]; then
        printf '%s' "${v4}"
    elif [[ -n "${v6}" ]]; then
        printf '%s' "${v6}"
    else
        printf ''
    fi
}

check_node_ready() {
    is_ss2022_installed || { log_warn "SS2022 未安装或安装不完整"; return 1; }
    if [[ "$(info_get '.shadowtls.enabled')" == true ]] && ! is_shadowtls_enabled_real; then
        log_warn "ShadowTLS 安装不完整，请修复或停用后再查看节点"
        return 1
    fi
}

# 显示节点信息（遮蔽）；可选 $1=full 显示完整
show_node_info_impl() {
    local full="$1"
    check_node_ready || return 1
    print_endpoints_header
    local method password stls_pw stls_domain stls_enabled stls_port port
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    stls_pw="$(info_get '.shadowtls.password')"
    stls_domain="$(info_get '.shadowtls.tls_domain')"
    stls_enabled="$(info_get '.shadowtls.enabled')"
    stls_port="$(info_get '.shadowtls.port')"
    port="$(info_get '.ss2022.public_port')"

    if [[ "${full}" == "full" ]]; then
        echo "SS2022 加密方式：${method}"
        echo "SS2022 密码    ：${password}"
    else
        echo "SS2022 加密方式：${method}"
        echo "SS2022 密码    ：$(mask_secret "${password}")  (在「查看节点信息」中确认后可显示完整)"
    fi

    if [[ "${stls_enabled}" == "true" ]]; then
        echo "ShadowTLS 端口 ：${stls_port}"
        echo "ShadowTLS 域名 ：${stls_domain}"
        if [[ "${full}" == "full" ]]; then
            echo "ShadowTLS 密码 ：${stls_pw}"
        else
            echo "ShadowTLS 密码 ：$(mask_secret "${stls_pw}")"
        fi
        # 遮蔽版才提示 SS2022 本地后端（排障用途；不作为公网节点）
        if [[ "${full}" != "full" ]]; then
            local _local_port
            _local_port="$(info_get '.ss2022.local_port')"
            echo "SS2022 本地后端：127.0.0.1:${_local_port}  (仅供排障，不作为公网节点导入)"
        fi
    fi
    hr

    # 链接
    local conn_port
    if [[ "${stls_enabled}" == "true" ]]; then
        conn_port="${stls_port}"
    else
        conn_port="${port}"
    fi

    if [[ "${full}" == "full" ]]; then
        # 注意：推荐 URI 由 show_recommended_uri 单独输出，
        # 这里只保留客户端配置模板，避免重复打印同一条 URI。
        local row server label preferred_server addr_field
        preferred_server="$(resolve_preferred_server)"
        if [[ -n "${preferred_server}" ]]; then
            addr_field="${preferred_server}"
        else
            addr_field='未检测，请先在「网络与时间 → 检测公网 IP」或「设置服务器域名」中配置'
        fi

        if [[ "${stls_enabled}" == "true" ]]; then
            echo "兼容性提示：SS + ShadowTLS 合并链接非所有客户端都支持；导入失败时请使用下方 sing-box / mihomo 配置"
            echo
            echo "=== sing-box 配置示例 ==="
            local first=""
            while IFS='|' read -r kind server label; do
                [[ -z "${kind}" ]] && continue
                if [[ -z "${first}" ]]; then
                    first="${server}"
                    generate_singbox_config "${server}" "${conn_port}" "SS-STLS-${label}"
                fi
            done < <(collect_servers)

            echo
            echo "=== mihomo / Clash Meta 配置示例 ==="
            local first2=""
            while IFS='|' read -r kind server label; do
                [[ -z "${kind}" ]] && continue
                if [[ -z "${first2}" ]]; then
                    first2="${server}"
                    generate_mihomo_config "${server}" "${conn_port}" "SS-STLS-${label}"
                fi
            done < <(collect_servers)

            cat <<EOF

=== Shadowrocket 手动配置 ===
  类型：Shadowsocks
  加密：${method}
  地址：${addr_field}
  端口：${stls_port}
  密码：${password}
  插件：ShadowTLS（需客户端支持）
  ShadowTLS version：3
  host / SNI：${stls_domain}
  ShadowTLS password：${stls_pw}

=== Surge 手动配置（实验性 / 需手动验证） ===
  Proxy = ss, ${addr_field}, ${stls_port}, encrypt-method=${method}, password=${password}, shadow-tls-password=${stls_pw}, shadow-tls-sni=${stls_domain}, shadow-tls-version=3
  说明：
    - Surge 是否支持 ShadowTLS 取决于当前版本，请以客户端实际配置项为准
    - 不同 Surge iOS / Surge Mac 版本之间字段命名可能不同
    - 上方为参考模板，可能需要根据 Surge 实际版本 UI 调整
EOF
        else
            # 非 ShadowTLS：普通 SS2022 的 Shadowrocket / Surge 配置
            cat <<EOF

=== Shadowrocket 手动配置（普通 SS2022） ===
  类型：Shadowsocks
  加密：${method}
  地址：${addr_field}
  端口：${port}
  密码：${password}

=== Surge 手动配置（普通 SS2022） ===
  Proxy = ss, ${addr_field}, ${port}, encrypt-method=${method}, password=${password}
EOF
        fi
    else
        echo "（仅展示遮蔽信息，确认后将显示推荐完整链接 / 客户端配置）"
    fi
    hr
}

show_node_info()       { show_node_info_impl "mask"; }
show_full_node_info()  { show_node_info_impl "full"; }

# 单独菜单：仅生成各种链接 / 配置
gen_ss_uri_only() {
    check_node_ready || return 1
    print_endpoints_header
    local stls_enabled port
    stls_enabled="$(info_get '.shadowtls.enabled')"
    if [[ "${stls_enabled}" == "true" ]]; then
        # H2-A：ShadowTLS 启用时不再生成"看似普通 SS2022 公网链接但端口指向 ShadowTLS"的误导性 URI
        log_warn "已启用 ShadowTLS：公网入口为 ShadowTLS，请使用主菜单「查看节点信息」获取 SS + ShadowTLS 合并链接"
        log_warn "若需 SS2022 内部后端 ss:// 链接（仅本机调试 / 排障使用），请在「查看节点信息」中确认显示完整信息"
        return
    fi
    port="$(info_get '.ss2022.public_port')"
    while IFS='|' read -r kind server label; do
        [[ -z "${kind}" ]] && continue
        generate_ss_uri "${server}" "${port}" "SS2022-${label}"
    done < <(collect_servers)
}

gen_ss_stls_uri_only() {
    check_node_ready || return 1
    if ! is_shadowtls_enabled_real; then
        log_warn "ShadowTLS 未启用，请先在主菜单「启用 / 配置 ShadowTLS」中启用 ShadowTLS v3"
        return
    fi
    local port; port="$(info_get '.shadowtls.port')"
    print_endpoints_header
    while IFS='|' read -r kind server label; do
        [[ -z "${kind}" ]] && continue
        generate_ss_shadowtls_uri "${server}" "${port}" "SS-STLS-${label}"
    done < <(collect_servers)
}

gen_singbox_only() {
    check_node_ready || return 1
    local port;
    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        port="$(info_get '.shadowtls.port')"
    else
        port="$(info_get '.ss2022.public_port')"
    fi
    while IFS='|' read -r kind server label; do
        [[ -z "${kind}" ]] && continue
        echo "# ===== ${label} (${server}) ====="
        generate_singbox_config "${server}" "${port}" "SS-${label}"
        echo
    done < <(collect_servers)
}

gen_mihomo_only() {
    check_node_ready || return 1
    local port;
    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        port="$(info_get '.shadowtls.port')"
    else
        port="$(info_get '.ss2022.public_port')"
    fi
    while IFS='|' read -r kind server label; do
        [[ -z "${kind}" ]] && continue
        echo "# ===== ${label} (${server}) ====="
        generate_mihomo_config "${server}" "${port}" "SS-${label}"
        echo
    done < <(collect_servers)
}

# -----------------------------------------------------------------------------
# 节点链接输出（仅文字链接，不输出任何图形 / 图片格式）
# -----------------------------------------------------------------------------
confirm_show_secret() {
    hr
    echo "是否显示完整链接?"
    echo "完整链接包含密码，请勿公开分享。"
    echo "[y/N]"
    read -r a
    [[ "${a}" =~ ^[Yy]$ ]]
}

# 根据 ShadowTLS 状态选择"推荐公网导入用"的 URI 并显示完整文字链接。
#   - ShadowTLS 启用：使用 SS + ShadowTLS 合并链接（SIP002 plugin URI）
#   - 否则：使用普通 SS2022 ss:// 链接
# 不接收参数；从 info.json + collect_servers 自动取数。
show_recommended_uri() {
    check_node_ready || return 1
    local stls_enabled port
    stls_enabled="$(info_get '.shadowtls.enabled')"
    port="$(resolve_recommended_port)"
    echo
    if [[ "${stls_enabled}" == "true" ]]; then
        log_warn "ShadowTLS 已启用，公网连接请优先使用 SS + ShadowTLS 配置。"
        echo "=== 推荐：SS2022 + ShadowTLS 合并链接 ==="
        while IFS='|' read -r kind server label; do
            [[ -z "${kind}" ]] && continue
            local uri
            uri="$(generate_ss_shadowtls_uri "${server}" "${port}" "SS-STLS-${label}")"
            printf '\n--- %s (%s:%s) ---\n' "${label}" "${server}" "${port}"
            echo "${uri}"
        done < <(get_available_servers)
    else
        echo "=== 推荐：SS2022 ss:// 链接 ==="
        while IFS='|' read -r kind server label; do
            [[ -z "${kind}" ]] && continue
            local uri
            uri="$(generate_ss_uri "${server}" "${port}" "SS2022-${label}")"
            printf '\n--- %s (%s:%s) ---\n' "${label}" "${server}" "${port}"
            echo "${uri}"
        done < <(get_available_servers)
    fi
}

# 主入口：先显示遮蔽信息，询问后再显示完整链接 + 客户端配置模板
show_node_info_with_confirm() {
    show_node_info || return 1
    if confirm_show_secret; then
        show_recommended_uri
        show_full_node_info
    else
        log_info "已取消显示完整链接"
    fi
}

# 直接展示推荐 URI（不询问），仅在用户主动安装/启用动作后调用
show_recommended_full_uri_no_confirm() {
    log_warn "以下内容包含完整节点密码，请勿公开分享。"
    show_recommended_uri
}

# 安装 SS2022 完成后的完整结果展示
show_install_result_full() {
    hr
    echo "=== SS2022 安装完成 ==="
    print_endpoints_header
    local method password
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    echo "SS2022 加密方式：${method}"
    echo "SS2022 密码    ：${password}"
    hr
    show_recommended_full_uri_no_confirm
    hr
    log_info "客户端配置示例（sing-box / mihomo / Shadowrocket / Surge）可在主菜单「查看节点信息」中查看"
    if shortcut_installed; then
        log_info "快捷命令 ss2022 已就绪：以后直接输入 ss2022 进入管理菜单"
    fi
}

# 启用 ShadowTLS 完成后的完整结果展示
show_shadowtls_enable_result_full() {
    hr
    echo "=== ShadowTLS v3 启用完成 ==="
    print_endpoints_header
    local method password stls_pw stls_domain stls_port
    method="$(info_get '.ss2022.method')"
    password="$(info_get '.ss2022.password')"
    stls_pw="$(info_get '.shadowtls.password')"
    stls_domain="$(info_get '.shadowtls.tls_domain')"
    stls_port="$(info_get '.shadowtls.port')"
    echo "SS2022 加密方式  ：${method}"
    echo "SS2022 密码      ：${password}"
    echo "ShadowTLS 端口   ：${stls_port}"
    echo "ShadowTLS 域名   ：${stls_domain}"
    echo "ShadowTLS 密码   ：${stls_pw}"
    hr
    show_recommended_full_uri_no_confirm
    hr
    log_info "客户端配置示例（sing-box / mihomo / Shadowrocket / Surge）可在主菜单「查看节点信息」中查看"
}

# -----------------------------------------------------------------------------
# UDP 模式 / BBR
# -----------------------------------------------------------------------------
set_udp_mode() {
    is_ss2022_installed || { log_error "请先安装 SS2022"; return 1; }
    local mode port old_mode m
    menu_sep
    cat <<'EOF'
UDP 模式:
  1) tcp_only：禁用 UDP（启用 ShadowTLS 时推荐）
  2) udp_only：仅 UDP 直连（需停用 ShadowTLS）
  3) tcp_and_udp：同端口 TCP+UDP（启用 ShadowTLS 时 UDP 仅限本机）
  0) 返回
EOF
    menu_sep
    read_menu_choice m
    case "${m}" in
        0) return ${MENU_RC_SKIP_PAUSE} ;;
        1) mode=tcp_only ;;
        2) mode=udp_only ;;
        3) mode=tcp_and_udp ;;
        *) log_error "无效选择"; return 1 ;;
    esac
    old_mode="$(info_get '.ss2022.mode')"
    if is_shadowtls_enabled_real; then
        [[ "${mode}" != udp_only ]] || { log_error "ShadowTLS 后端必须支持 TCP"; return 1; }
        [[ "${mode}" != tcp_and_udp ]] || log_warn "ShadowTLS 不转发 UDP，UDP 仅监听本机"
        port="$(info_get '.ss2022.local_port')"
    else
        port="$(info_get '.ss2022.public_port')"
    fi
    check_ss_port "${port}" "${mode}" || return 1
    apply_config_change ss .ss2022.mode "\"${mode}\"" || return 1
    if ! is_shadowtls_enabled_real; then
        open_firewall_port "${port}" "${mode%_only}"
        if [[ "${mode}" == tcp_only && "${old_mode}" != tcp_only ]]; then suggest_close_port "${port}" udp; fi
        if [[ "${mode}" == udp_only && "${old_mode}" != udp_only ]]; then suggest_close_port "${port}" tcp; fi
    fi
    log_ok "已设置为 ${mode}"
}

show_udp_mode() {
    is_ss2022_installed || { log_error "请先安装 SS2022"; return 1; }
    echo "当前 SS2022 mode：$(info_get '.ss2022.mode')"
    if [[ "$(info_get '.shadowtls.enabled')" == "true" ]]; then
        log_warn "ShadowTLS 已启用，仅 TCP 被伪装；UDP（若开启）走 SS2022 本机端口，无法穿越 ShadowTLS"
    fi
}

# 计算 BBR 持久化配置的来源：
#   project   - 本项目写入的 SYSCTL_CONF 存在
#   system    - 系统当前已 bbr+fq 但本项目文件不存在（来自内核默认 / 其它配置文件）
#   none      - 未启用，且本项目文件不存在
_bbr_persistence_source() {
    local cc qd
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    qd="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
    if [[ -f "${SYSCTL_CONF}" ]]; then
        echo "project"
    elif [[ "${cc}" == "bbr" && "${qd}" == "fq" ]]; then
        echo "system"
    else
        echo "none"
    fi
}

enable_bbr() {
    log_step "BBR / 系统优化"
    local cc qd src
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    qd="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
    src="$(_bbr_persistence_source)"
    echo "当前 tcp_congestion_control: ${cc}"
    echo "当前 default_qdisc        : ${qd}"

    if [[ "${cc}" == "bbr" && "${qd}" == "fq" ]]; then
        log_ok "BBR 已启用，无需重复设置。"
        case "${src}" in
            project)
                echo "持久化配置：本项目（${SYSCTL_CONF}）"
                ;;
            system)
                echo "持久化配置：非本项目管理 / 系统已有配置"
                echo "说明：当前系统已经启用 BBR，不需要重复写入本项目 sysctl 文件。"
                read -r -p "是否仍然写入本项目 sysctl 文件以接管持久化? [y/N]: " a
                [[ "${a}" =~ ^[Yy]$ ]] || return 0
                ;;
        esac
    else
        read -r -p "是否启用 BBR? [y/N]: " a
        [[ "${a}" =~ ^[Yy]$ ]] || { log_info "已取消"; return; }
    fi

    backup_config "${SYSCTL_CONF}" || return 1
    cat > "${SYSCTL_CONF}" <<EOF || { log_error "写入 sysctl 文件失败"; return 1; }
# Managed by ${SCRIPT_NAME}
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    log_info "已写入 sysctl 文件：${SYSCTL_CONF}（不会修改其它 sysctl 配置）"
    sysctl --system >/dev/null 2>&1 || true
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    qd="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
    echo "现在 tcp_congestion_control: ${cc}"
    echo "现在 default_qdisc        : ${qd}"
    if [[ "${cc}" == "bbr" && "${qd}" == "fq" ]]; then
        log_ok "BBR 已启用（bbr + fq）"
    else
        log_warn "BBR 看起来未完全启用，可检查内核是否支持 bbr / sysctl --system 是否成功"
    fi
}

show_sys_opt() {
    local cc qd src
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
    qd="$(sysctl -n net.core.default_qdisc 2>/dev/null)"
    src="$(_bbr_persistence_source)"
    echo "tcp_congestion_control: ${cc:-未知}"
    echo "default_qdisc         : ${qd:-未知}"
    if [[ "${cc}" == "bbr" && "${qd}" == "fq" ]]; then
        echo "BBR 状态             : 已启用（bbr + fq）"
    else
        echo "BBR 状态             : 未启用"
    fi
    case "${src}" in
        project)
            echo "持久化配置           : 本项目"
            echo "                       ${SYSCTL_CONF}"
            ;;
        system)
            echo "持久化配置           : 非本项目管理 / 系统已有配置"
            echo "                       (当前系统已 bbr + fq，不需要重复写本项目 sysctl 文件)"
            ;;
        none)
            echo "持久化配置           : 未创建"
            echo "                       (选择「启用 BBR」后，本脚本会创建 ${SYSCTL_CONF})"
            ;;
    esac
    echo "ipv6 bindv6only       : $(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)"
    echo "fs.file-max           : $(sysctl -n fs.file-max 2>/dev/null)"
}

# -----------------------------------------------------------------------------
# 时间同步 / 时区
# 准确的系统时间有助于 TLS、证书校验、日志排障和部分客户端兼容性，建议保持时间同步。
# -----------------------------------------------------------------------------

# 返回时间同步状态：
#   synced   - timedatectl 报告 System clock synchronized: yes
#   unsynced - timedatectl 报告 no（NTP 启用与否另算）
#   unknown  - 无法判定（timedatectl 不可用或解析失败）
check_time_status() {
    if ! command -v timedatectl >/dev/null 2>&1; then
        echo "unknown"
        return
    fi
    local synced
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" || synced=""
    if [[ "${synced}" != yes && "${synced}" != no ]]; then
        synced="$(_timedatectl_status_value 'System clock synchronized')"
    fi
    case "${synced}" in
        yes) echo "synced" ;;
        no)  echo "unsynced" ;;
        *)   echo "unknown" ;;
    esac
}

# 简短中文状态，用于主菜单状态栏
time_status_label() {
    case "$(check_time_status)" in
        synced)   printf '已同步（系统报告）' ;;
        unsynced) printf '未同步（系统报告）' ;;
        *)        printf '未检测' ;;
    esac
}

# 读取当前时区；失败返回空
_current_timezone() {
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl show -p Timezone --value 2>/dev/null
    fi
}

# 把 "+0800" 这样的 +%z 格式化为 "UTC+8" / "UTC+5:30" 之类的人类可读偏移
_human_tz_offset() {
    local off h m sign
    off="$(date +%z 2>/dev/null)"
    [[ -z "${off}" ]] && { echo ""; return; }
    sign="${off:0:1}"
    h=$((10#${off:1:2}))
    m=$((10#${off:3:2}))
    if (( m == 0 )); then
        printf 'UTC%s%d' "${sign}" "${h}"
    else
        printf 'UTC%s%d:%02d' "${sign}" "${h}" "${m}"
    fi
}

# NTP 守护服务的运行状态（按发行版差异自动选择 systemd-timesyncd / chronyd / chrony）
# 输出格式："服务名=状态" 或空
_ntp_service_unit() {
    local unit="${1%.service}"
    [[ -z "${unit}" ]] && return 1
    printf '%s.service' "${unit}"
}

_ntp_unit_exists() {
    local unit svc load_state
    unit="${1%.service}"
    [[ -z "${unit}" ]] && return 1
    svc="$(_ntp_service_unit "${unit}")"
    load_state="$(systemctl show --property=LoadState --value "${svc}" 2>/dev/null)" || return 1
    [[ "${load_state}" == loaded || "${load_state}" == masked ]]
}

_ntp_unit_active() {
    local svc
    svc="$(_ntp_service_unit "$1")" || return 1
    systemctl is-active --quiet "${svc}" 2>/dev/null
}

_ntp_service_state_label() {
    case "$1" in
        active)       printf '运行中' ;;
        inactive)     printf '未运行' ;;
        activating)   printf '启动中' ;;
        deactivating) printf '停止中' ;;
        failed)       printf '失败' ;;
        *)            printf '%s' "${1:-未知}" ;;
    esac
}

_ntp_service_state() {
    local unit svc s first="" candidates=(systemd-timesyncd chronyd chrony ntp ntpd ntpsec openntpd)
    if ! command -v systemctl >/dev/null 2>&1; then
        echo ""
        return
    fi
    for unit in "${candidates[@]}"; do
        if _ntp_unit_exists "${unit}"; then
            svc="$(_ntp_service_unit "${unit}")"
            s="$(systemctl is-active "${svc}" 2>/dev/null)" || true
            if [[ "${s}" == active ]]; then
                printf '%s=%s' "${svc}" "${s}"
                return 0
            fi
            [[ -n "${first}" ]] || first="${svc}=${s:-unknown}"
        fi
    done
    printf '%s' "${first}"
}

ntp_status_label() {
    local state
    state="$(_ntp_service_state)"
    if [[ -n "${state}" ]]; then
        printf '%s（%s）' "${state%%=*}" "$(_ntp_service_state_label "${state#*=}")"
    else
        printf '未检测到已知服务（或无法读取）'
    fi
}

_timedatectl_status_value() {
    local key="$1"
    LC_ALL=C timedatectl status 2>/dev/null \
        | grep -Ei "^[[:space:]]*${key}:" \
        | head -n 1 \
        | sed -E 's/^[^:]+:[[:space:]]*//'
}

show_time_status() {
    log_step "系统时间与时区"

    local local_time utc_time tz offset
    local ntp synced ntp_service svc_state svc_unit svc_status svc_status_label
    local ntp_feature sync_result service_line note
    local_time="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    utc_time="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    offset="$(_human_tz_offset)"

    if ! command -v timedatectl >/dev/null 2>&1; then
        cat <<EOF
本地时间      : ${local_time}
UTC 时间      : ${utc_time}
当前时区      : 未检测
时区偏移      : ${offset:-未知}

NTP 功能      : 未检测
NTP 服务      : 未检测到
同步结果      : 未检测

说明：
timedatectl 不可用，无法读取 systemd 时间同步状态。
本地时间与 UTC 时间不同是正常现象，差值来自时区偏移。

EOF
        return
    fi

    tz="$(timedatectl show -p Timezone           --value 2>/dev/null)"
    ntp="$(timedatectl show -p NTP               --value 2>/dev/null)"
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
    ntp_service="$(_timedatectl_status_value 'NTP service')"
    if [[ -z "${synced}" ]]; then
        synced="$(_timedatectl_status_value 'System clock synchronized')"
    fi
    svc_state="$(_ntp_service_state)"
    service_line="未检测到已知服务（或无法读取）"
    svc_status=""
    if [[ -n "${svc_state}" ]]; then
        svc_unit="${svc_state%%=*}"
        svc_status="${svc_state##*=}"
        svc_status_label="$(_ntp_service_state_label "${svc_status}")"
        service_line="${svc_unit}（${svc_status_label}）"
    fi

    ntp_feature="未检测"
    case "${ntp}" in
        yes) ntp_feature="已启用" ;;
        no)  ntp_feature="未启用" ;;
    esac
    [[ "${ntp_service}" == "active" || "${svc_status}" == "active" ]] && ntp_feature="已启用"

    case "${synced}" in
        yes)
            sync_result="已同步（系统报告）"
            note="同步结果来自系统报告，不代表本机 NTP 服务正在运行；服务状态单独列出。本地时间与 UTC 时间的差值来自时区。"
            ;;
        no)
            if [[ "${svc_status}" == active || "${ntp_service}" == active ]]; then
                sync_result="尚未同步完成"
                note="NTP 服务已运行，但首次同步可能需要几十秒。"
            elif [[ -z "${svc_state}" && ( "${ntp_service}" == "n/a" || -z "${ntp_service}" ) ]]; then
                sync_result="未同步"
                note="未检测到已知本机 NTP 服务或无法读取状态，请先检查服务；仅执行 timedatectl set-ntp true 不一定生效。"
            else
                sync_result="未同步"
                note="已检测到本机 NTP 服务，但未确认其正在运行，请检查上方服务状态。"
            fi
            ;;
        *)
            sync_result="未检测"
            note="未能读取同步结果。可在详细诊断中查看 timedatectl / chronyc 输出。"
            ;;
    esac

    cat <<EOF
本地时间      : ${local_time}
UTC 时间      : ${utc_time}
当前时区      : ${tz:-未知}
时区偏移      : ${offset:-未知}

NTP 功能      : ${ntp_feature}
NTP 服务      : ${service_line}
同步结果      : ${sync_result}

说明：
${note}

EOF
}

# 检测系统当前 NTP 守护进程 unit 名（按优先级首选可用者）；返回空 = 未发现
# Debian/Ubuntu 默认优先 systemd-timesyncd；RHEL 系优先 chronyd
detect_ntp_unit() {
    local prefer_order
    if ! command -v systemctl >/dev/null 2>&1; then
        echo ""
        return
    fi
    if [[ "${OS_FAMILY}" == "rhel" ]]; then
        prefer_order=(chronyd chrony systemd-timesyncd ntpd ntp ntpsec openntpd)
    else
        prefer_order=(systemd-timesyncd chronyd chrony ntp ntpd ntpsec openntpd)
    fi
    local unit first=""
    for unit in "${prefer_order[@]}"; do
        if _ntp_unit_exists "${unit}"; then
            if _ntp_unit_active "${unit}"; then
                _ntp_service_unit "${unit}"
                return 0
            fi
            [[ -n "${first}" ]] || first="$(_ntp_service_unit "${unit}")"
        fi
    done
    printf '%s' "${first}"
}

enable_ntp_unit() {
    local unit svc enable_rc=0
    unit="$1"
    svc="$(_ntp_service_unit "${unit}")" || return 1
    log_info "正在启用 NTP 服务：${svc}"
    timedatectl set-ntp true 2>/dev/null || log_warn "timedatectl set-ntp 失败"
    systemctl enable --now "${svc}" 2>/dev/null || enable_rc=$?
    if [[ ${enable_rc} -ne 0 ]]; then
        if _ntp_unit_active "${svc}"; then
            log_info "NTP 服务已在运行：${svc}"
            return 0
        fi
        log_warn "启用 ${svc} 失败，请手动检查："
        echo "  systemctl status ${svc} --no-pager"
        return 1
    fi
    if _ntp_unit_active "${svc}"; then
        log_info "NTP 服务已在运行：${svc}"
        return 0
    fi
    log_warn "启用 ${svc} 后服务仍未运行，请手动检查："
    echo "  systemctl status ${svc} --no-pager"
    return 1
}

try_chrony_makestep() {
    local unit="${1%.service}"
    case "${unit}" in
        chrony|chronyd)
            if _have_cmd chronyc; then
                if chronyc makestep >/dev/null 2>&1; then
                    log_info "已尝试 chronyc makestep"
                else
                    log_warn "chronyc makestep 未成功，等待 NTP 自动同步。"
                fi
            fi
            ;;
    esac
}

wait_for_time_sync() {
    local i synced
    [[ "$(check_time_status)" == "synced" ]] && return 0
    for i in 1 2 3 4 5 6; do
        sleep 5
        synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
        if [[ -z "${synced}" ]]; then
            synced="$(_timedatectl_status_value 'System clock synchronized')"
        fi
        if [[ "${synced}" == "yes" ]]; then
            return 0
        fi
    done
    return 1
}

_chronyc_sources_all_unknown() {
    local sources_out="$1"
    echo "${sources_out}" | grep -Eq '^[[:space:]]*\^\?' || return 1
    echo "${sources_out}" | grep -Eq '^[[:space:]]*\^[*+~x-]' && return 1
    return 0
}

_chronyc_sources_empty() {
    local sources_out="$1"
    ! echo "${sources_out}" | grep -q '[^[:space:]]'
}

_chronyc_sources_has_selected() {
    local sources_out="$1"
    echo "${sources_out}" | grep -Eq '^[[:space:]]*\^\*'
}

_chronyc_sources_has_candidate() {
    local sources_out="$1"
    echo "${sources_out}" | grep -Eq '^[[:space:]]*\^\+'
}

_chronyc_selected_source_line() {
    local sources_out="$1"
    echo "${sources_out}" | grep -E '^[[:space:]]*\^\*' | head -n 1
}

_chronyc_source_name_from_line() {
    local line="$1"
    echo "${line}" | sed -E 's/^[[:space:]]*\^[^[:space:]]+[[:space:]]+([^[:space:]]+).*/\1/'
}

_print_chrony_basic_checks() {
    local svc="$1"
    cat <<EOF

可检查：
  chronyc sources -v
  chronyc tracking
  journalctl -u ${svc} -n 80 --no-pager

EOF
}

_print_chrony_source_change_suggestions() {
    local svc="$1"
    cat <<EOF
可能原因：
  - DNS 异常
  - UDP/123 被阻断
  - IPv6 路由异常
  - 机房网络限制
  - NTP 源不可达

可尝试修改 /etc/chrony/chrony.conf，加入：
  server time.cloudflare.com iburst
  server ntp.aliyun.com iburst
  server pool.ntp.org iburst

然后执行：
  systemctl restart ${svc}
  chronyc makestep
  timedatectl

EOF
}

print_ntp_unsynced_diagnostics() {
    local svc unit sources_out tracking_out selected_line selected_source
    svc="$(_ntp_service_unit "$1")" || return 0
    unit="${svc%.service}"

    case "${unit}" in
        chrony|chronyd)
            if _have_cmd chronyc; then
                printf '\n>>> chrony 诊断\n\n'
                printf 'chronyc tracking:\n'
                tracking_out="$(chronyc tracking 2>&1 || true)"
                printf '%s\n' "${tracking_out}"
                printf '\nchronyc sources -v:\n'
                sources_out="$(chronyc sources -v 2>&1 || true)"
                printf '%s\n' "${sources_out}"
                printf '\n'
                if _chronyc_sources_has_selected "${sources_out}"; then
                    selected_line="$(_chronyc_selected_source_line "${sources_out}")"
                    selected_source="$(_chronyc_source_name_from_line "${selected_line}")"
                    cat <<EOF
当前最佳时间源：${selected_source:-${selected_line}}
chrony 已检测到可用时间源，通常等待一段时间即可完成同步。

可检查：
  chronyc tracking
  timedatectl

EOF
                elif _chronyc_sources_has_candidate "${sources_out}"; then
                    cat <<'EOF'
chrony 已检测到可用时间源，通常等待一段时间即可完成同步。

可检查：
  chronyc tracking
  timedatectl

EOF
                else
                    if _chronyc_sources_empty "${sources_out}"; then
                        cat <<'EOF'
chronyc sources -v 输出为空。

EOF
                    elif _chronyc_sources_all_unknown "${sources_out}"; then
                        cat <<'EOF'
chrony 服务已运行，但没有可用上游时间源。

EOF
                    else
                        cat <<'EOF'
chrony 服务已运行，但暂未检测到可用上游时间源。

EOF
                    fi
                    _print_chrony_basic_checks "${svc}"
                    _print_chrony_source_change_suggestions "${svc}"
                fi
            else
                printf '\n>>> chrony 诊断\n\n'
                cat <<EOF
chronyc 命令不存在，无法输出 chrony 上游时间源诊断。

可检查：
  journalctl -u ${svc} -n 80 --no-pager

EOF
            fi
            ;;
        systemd-timesyncd)
            printf '\n>>> 时间同步诊断\n\n'
            cat <<'EOF'
可检查：
  timedatectl timesync-status
  journalctl -u systemd-timesyncd -n 80 --no-pager

EOF
            ;;
    esac
}

show_time_raw_diagnostics() {
    log_step "详细时间诊断"
    if command -v timedatectl >/dev/null 2>&1; then
        printf '\ntimedatectl:\n'
        timedatectl 2>/dev/null || true
    else
        printf '\ntimedatectl: 未检测到命令\n'
    fi

    if _have_cmd chronyc; then
        printf '\nchronyc tracking:\n'
        chronyc tracking 2>&1 || true
        printf '\nchronyc sources -v:\n'
        chronyc sources -v 2>&1 || true
    else
        printf '\nchronyc: 未检测到命令\n'
    fi

    local unit
    unit="$(detect_ntp_unit)"
    if [[ -n "${unit}" ]]; then
        cat <<EOF

可继续检查：
  journalctl -u ${unit} -n 80 --no-pager

EOF
    else
        cat <<'EOF'

未检测到 NTP unit。

可继续检查：
  timedatectl
  chronyc tracking
  chronyc sources -v

EOF
    fi
}

# 主菜单内不自动安装 chrony：「自动校准时间」仅使用系统已有 NTP 服务。
# 缺少 NTP 服务时只显示手动安装命令并返回菜单，不询问 y/N、不执行 apt/dnf/yum、不写日志。
# install.sh bootstrap 阶段同样只提示手动命令，不自动安装 chrony。
print_missing_ntp_service_hint() {
    cat <<'EOF'

当前系统没有可用 NTP 服务。
timedatectl 显示 NTP service: n/a 时，仅执行 set-ntp true 通常不会生效。

请先手动安装 chrony：

Debian/Ubuntu:
  apt-get update
  apt-get install -y chrony
  systemctl enable --now chrony

CentOS/RHEL:
  dnf install -y chrony
  systemctl enable --now chronyd

安装完成后重新运行：
  ss2022

然后进入：
  网络与时间 → 自动校准时间

EOF
}

sync_time_auto() {
    log_step "自动校准系统时间"
    if ! command -v timedatectl >/dev/null 2>&1; then
        log_error "timedatectl 不可用（systemd 缺失）"
        suggest "可手动选择安装 chrony 进行时间同步"
        return 1
    fi

    show_time_status

    local before_state
    before_state="$(check_time_status)"

    # 选择本机可用的 NTP 守护
    local unit
    unit="$(detect_ntp_unit)"
    if [[ -z "${unit}" ]]; then
        print_missing_ntp_service_hint
        return 1
    fi

    log_info "使用 NTP 服务：${unit}"
    if ! enable_ntp_unit "${unit}"; then
        show_time_status
        return 1
    fi
    try_chrony_makestep "${unit}"

    local after_state
    if wait_for_time_sync; then
        after_state="synced"
    else
        after_state="$(check_time_status)"
    fi

    if [[ "${before_state}" == "synced" && "${after_state}" == "synced" ]]; then
        log_ok "系统时间本来已经同步，本地时间显示可能不会明显变化。"
        log_info "提示：本地时间与 UTC 不同是正常的，差值来自时区偏移（$(_human_tz_offset)）。"
        return 0
    fi
    case "${after_state}" in
        synced) log_ok "系统时间已同步。" ;;
        *)
            show_time_status
            if _ntp_unit_active "${unit}"; then
                log_warn "NTP 服务已运行，但尚未完成同步。"
                log_info "首次同步可能需要几十秒，请稍后再次查看。"
                print_ntp_unsynced_diagnostics "${unit}"
            else
                log_warn "NTP 服务未运行，请手动检查："
                echo "  systemctl status ${unit} --no-pager"
                return 1
            fi
            ;;
    esac
}

set_timezone_interactive() {
    log_step "设置时区"
    if ! command -v timedatectl >/dev/null 2>&1; then
        log_error "timedatectl 不可用"
        return 1
    fi
    local before_tz
    before_tz="$(_current_timezone)"
    menu_sep
    echo "当前时区：${before_tz:-未知}"
    cat <<'EOF'
设置时区:
  1) Asia/Shanghai
  2) Asia/Hong_Kong
  3) Asia/Taipei
  4) Asia/Tokyo
  5) UTC
  6) 自定义输入
  0) 返回
EOF
    menu_sep
    read_menu_choice ch
    local tz=""
    case "${ch}" in
        0) return ${MENU_RC_SKIP_PAUSE} ;;
        1) tz="Asia/Shanghai" ;;
        2) tz="Asia/Hong_Kong" ;;
        3) tz="Asia/Taipei" ;;
        4) tz="Asia/Tokyo" ;;
        5) tz="UTC" ;;
        6) read -r -p "请输入时区（如 Europe/Berlin，留空取消）: " tz
           [[ -z "${tz}" ]] && return ${MENU_RC_SKIP_PAUSE}
           ;;
        *) log_error "无效选择"; return 1 ;;
    esac
    [[ -z "${tz}" ]] && { log_error "时区为空"; return 1; }

    if [[ -n "${before_tz}" && "${before_tz}" == "${tz}" ]]; then
        log_info "当前已经是该时区（${tz}），无需修改。"
        return 0
    fi

    local err
    if ! err="$(timedatectl set-timezone "${tz}" 2>&1)"; then
        log_error "设置时区失败：${tz}"
        [[ -n "${err}" ]] && printf '  %s\n' "${err}"
        suggest "确认时区字符串是否合法（参考 timedatectl list-timezones）"
        return 1
    fi
    local after_tz
    after_tz="$(_current_timezone)"
    log_ok "时区已修改：${before_tz:-未知} -> ${after_tz:-${tz}}"
    echo "  本地时间  ：$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "  UTC 时间  ：$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "  时区偏移  ：$(_human_tz_offset)"
    log_info "本地时间与 UTC 时间不同是正常的，差值来自时区偏移。"
}

set_time_manual() {
    log_step "手动设置系统时间"
    if ! command -v timedatectl >/dev/null 2>&1; then
        log_error "timedatectl 不可用"
        return 1
    fi
    log_warn "手动设置会自动关闭 NTP；建议优先使用「自动校准系统时间」"
    read -r -p "请输入时间 (YYYY-MM-DD HH:MM:SS): " when
    if ! [[ "${when}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
        log_error "格式错误，应为 YYYY-MM-DD HH:MM:SS"
        return 1
    fi
    if ! timedatectl set-time "${when}" 2>/dev/null; then
        log_error "设置时间失败"
        suggest "请确认 NTP 已关闭：timedatectl set-ntp false"
        return 1
    fi
    log_ok "系统时间已设置为：${when}"
    date
}

# 安装前的时间提示（不强制阻止）
hint_time_before_install() {
    case "$(check_time_status)" in
        synced)   : ;;
        unsynced) log_warn "系统时间未同步：准确的时间有助于 TLS、证书校验、日志排障，建议先在「网络与时间」菜单中校准" ;;
        unknown)  log_warn "未能确认时间同步状态：建议在「网络与时间」菜单中查看与校准" ;;
    esac
}

# -----------------------------------------------------------------------------
# 更新
# -----------------------------------------------------------------------------
update_shadowsocks_rust() {
    local latest="$1"
    managed_unit "${SS_SERVICE_NAME}" || { log_error "无法确认 SS2022 服务归属"; return 1; }
    download_shadowsocks_rust "${latest}" "${SS_SERVICE_NAME}"
}

update_shadowtls() {
    local latest="$1" unit=""
    managed_unit "${STLS_SERVICE_NAME}" || { log_error "无法确认 ShadowTLS 服务归属"; return 1; }
    if is_shadowtls_enabled_real; then unit="${STLS_SERVICE_NAME}"; fi
    download_shadowtls "${latest}" "${unit}"
}

# -----------------------------------------------------------------------------
# 一键检查更新（管理脚本 / shadowsocks-rust / shadow-tls / 快捷命令）
# -----------------------------------------------------------------------------

# 远端管理脚本版本探测：从 raw URL 抓首 100 行
# 先查 MANAGER_VERSION（当前命名），未命中再查 SCRIPT_VERSION（v0.1.5 及更早）
# 失败返回空串；不打 log_error（仅 log_info），让 check_and_update_all 做更友好的分流
_fetch_remote_manager_version() {
    local body
    body="$(curl -fsSL --max-time 15 "${MANAGER_UPDATE_URL}" 2>/dev/null | head -n 100 || true)"
    [[ -z "${body}" ]] && return 1
    local ver
    ver="$(echo "${body}" | grep -E '^readonly MANAGER_VERSION=' | head -n 1 | sed -E 's/.*"(.*)".*/\1/')"
    [[ -z "${ver}" ]] && \
        ver="$(echo "${body}" | grep -E '^readonly SCRIPT_VERSION=' | head -n 1 | sed -E 's/.*"(.*)".*/\1/')"
    [[ -z "${ver}" ]] && return 1
    printf '%s' "${ver}"
}

# 从本地脚本文件提取版本号（先 MANAGER_VERSION，回退 SCRIPT_VERSION）
# 用法：_extract_manager_version_from_file <path>
_extract_manager_version_from_file() {
    local f="$1"
    [[ -n "${f}" && -f "${f}" ]] || { echo ""; return 1; }
    local ver
    ver="$(grep -E '^readonly MANAGER_VERSION=' "${f}" | head -n 1 | sed -E 's/.*"(.*)".*/\1/')"
    [[ -z "${ver}" ]] && \
        ver="$(grep -E '^readonly SCRIPT_VERSION=' "${f}" | head -n 1 | sed -E 's/.*"(.*)".*/\1/')"
    printf '%s' "${ver}"
    [[ -n "${ver}" ]]
}

# 解析 wrapper 文件中 `exec "..."` 后的目标路径；失败返回空串
_extract_wrapper_target() {
    local f="$1"
    [[ -n "${f}" && -f "${f}" ]] || { echo ""; return 1; }
    grep -E '^exec ' "${f}" 2>/dev/null \
      | head -n 1 \
      | sed -E 's/^exec[[:space:]]+"([^"]+)".*/\1/'
}

# 识别"真正的主脚本路径"：
#   - 如果 $BASH_SOURCE[0] 指向带本项目标记的 wrapper（/usr/local/bin/ss2022），
#     从 wrapper 的 exec 行解析出主脚本路径并返回
#   - 否则使用 readlink -f "$BASH_SOURCE[0]"
#   - 最后回退到 /root/ss2022-shadowtls-manager.sh
#   - 必须通过签名校验：文件包含 MANAGER_VERSION（或老式 SCRIPT_VERSION）声明
#   - 校验失败返回非 0
get_manager_script_path() {
    local src wrapper_target
    src="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null)"

    # 如果 src 指向带项目标记的 wrapper，挖出 wrapper 的 exec 目标
    if [[ -n "${src}" && -f "${src}" && "${src}" == "${SHORTCUT_PATH}" ]] \
        && grep -q "${SHORTCUT_MARKER}" "${src}" 2>/dev/null; then
        wrapper_target="$(_extract_wrapper_target "${src}")"
        if [[ -n "${wrapper_target}" && -f "${wrapper_target}" ]]; then
            src="$(readlink -f -- "${wrapper_target}" 2>/dev/null || echo "${wrapper_target}")"
        fi
    fi

    # 最终回退
    if [[ -z "${src}" || ! -f "${src}" ]]; then
        src="/root/ss2022-shadowtls-manager.sh"
    fi

    # 签名校验：必须含 MANAGER_VERSION（或老式 SCRIPT_VERSION）声明
    if [[ ! -f "${src}" ]] || \
       ! grep -qE '^readonly (MANAGER_VERSION|SCRIPT_VERSION)=' "${src}" 2>/dev/null; then
        echo ""
        return 1
    fi

    printf '%s' "${src}"
    return 0
}

# 如果 wrapper 的 exec 目标与当前主脚本不一致，自动重写 wrapper；
# 非本项目创建的同名文件不动
sync_wrapper_to_target() {
    local target="$1"
    [[ -n "${target}" && -f "${target}" ]] || return 1

    if [[ ! -f "${SHORTCUT_PATH}" ]]; then
        log_info "快捷命令缺失（可在安装 SS2022 后自动创建）：${SHORTCUT_PATH}"
        return 0
    fi
    if ! grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null; then
        log_warn "${SHORTCUT_PATH} 存在但非本项目创建（缺少标记），跳过同步"
        return 0
    fi

    local current_target
    current_target="$(_extract_wrapper_target "${SHORTCUT_PATH}")"
    if [[ "${current_target}" == "${target}" ]]; then
        return 0
    fi
    log_warn "快捷命令 wrapper 指向 ${current_target:-未知}，与当前主脚本 ${target} 不一致，自动同步..."

    local tmp
    if ! tmp="$(mktemp -t ss2022-wrap.XXXXXX 2>/dev/null)" \
            || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败，跳过 wrapper 同步"
        return 1
    fi
    cat > "${tmp}" <<EOF
#!/usr/bin/env bash
# ${SHORTCUT_MARKER}
exec "${target}" "\$@"
EOF
    if install -m 0755 "${tmp}" "${SHORTCUT_PATH}"; then
        log_ok "快捷命令 wrapper 已同步：${SHORTCUT_PATH} → ${target}"
    else
        log_error "快捷命令 wrapper 同步失败"
    fi
    safe_remove_tmpfile "${tmp}"
}

# 只信任对应程序明确报告的版本。纠正旧版回滚遗留的记录，不改节点参数。
check_component_version() {
    local component="$1" binary key prefix repo output recorded
    # 通过名称引用把当前版本、远端版本、状态写回调用方。
    local -n current="$2" latest="$3" status="$4"
    case "${component}" in
        ss2022)
            binary="${SS_BINARY}" repo="${SS_RUST_REPO}"
            prefix='(shadowsocks|shadowsocks-rust|ssserver)' ;;
        shadowtls)
            binary="${STLS_BINARY}" repo="${STLS_REPO}"
            prefix='(shadow-tls|shadowtls)' ;;
        *) return 1 ;;
    esac
    key=".${component}.binary_version"
    current=""
    latest="$(github_latest_tag "${repo}" 2>/dev/null || true)"
    local pattern="^${prefix}[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+(-[0-9a-zA-Z.-]+)?)[[:space:]]*$"
    if ! output="$("${binary}" --version 2>&1)"; then
        if [[ "${component}" == shadowtls ]] && shadowtls_usable; then
            status="版本未知"
        elif [[ -z "${latest}" ]]; then
            status="无法检测（${binary##*/} 无法运行）"
        else
            status="需修复（${binary##*/} 无法运行）"
        fi
        return 0
    elif [[ ! "${output}" =~ ${pattern} ]]; then
        status="版本未知"
        return 0
    fi
    current="v${BASH_REMATCH[2]}"
    recorded="$(info_get "${key}")"
    if [[ "${current}" != "${recorded}" ]]; then
        if ! info_set "${key}" "\"${current}\""; then
            status="版本记录保存失败，请检查磁盘空间和权限"
            return 0
        fi
        log_info "已校正 ${binary##*/} 版本记录：${recorded:-未知} → ${current}"
    fi
    if [[ -z "${latest}" ]]; then
        status="无法检测"
    elif [[ "${current}" == "${latest}" ]]; then
        status="已最新"
    else
        # shellcheck disable=SC2034  # status 是调用方的状态变量。
        status="可更新"
    fi
}

# 下载并应用管理脚本更新；下载内容通过 bash -n 校验后才覆盖
update_manager_script() {
    # 1) 识别真实主脚本路径（即使通过 /usr/local/bin/ss2022 wrapper 启动也能正确解析）
    local expected="$1" target
    target="$(get_manager_script_path)" || target=""
    if [[ -z "${target}" || ! -f "${target}" ]]; then
        log_error "无法识别当前主脚本真实路径"
        log_warn "请使用 curl 或 scp 手动同步管理脚本到 /root/ss2022-shadowtls-manager.sh 后重试"
        return 1
    fi
    log_step "更新管理脚本：${target}"

    # 2) 备份当前脚本
    local ts backup_path=""
    ts="$(date +%Y%m%d-%H%M%S)"
    if [[ -d "${PROJECT_BACKUP_DIR}" ]]; then
        backup_path="${PROJECT_BACKUP_DIR}/$(basename "${target}").${ts}.bak"
    else
        backup_path="${target}.bak.${ts}"
    fi
    if cp -a -- "${target}" "${backup_path}" 2>/dev/null; then
        log_info "已备份当前脚本：${backup_path}"
    else
        log_error "备份当前脚本失败，已中止更新：${backup_path}"
        return 1
    fi

    # 3) 下载远程脚本到临时文件
    local tmp
    if ! tmp="$(mktemp -t ss2022-manager-update.XXXXXX 2>/dev/null)" \
            || [[ -z "${tmp}" || ! -f "${tmp}" ]]; then
        log_error "创建临时文件失败"
        return 1
    fi
    if ! curl -fsSL --max-time 60 -o "${tmp}" "${MANAGER_UPDATE_URL}"; then
        safe_remove_tmpfile "${tmp}"
        log_error "管理脚本远程更新失败"
        log_warn "如果仓库是 Private，请使用 scp 或 git pull 手动更新"
        return 1
    fi
    if [[ ! -s "${tmp}" ]]; then
        safe_remove_tmpfile "${tmp}"
        log_error "远程脚本下载内容为空"
        return 1
    fi

    # 4) bash -n 校验
    if ! bash -n "${tmp}" 2>/dev/null; then
        safe_remove_tmpfile "${tmp}"
        log_error "远程脚本 bash -n 校验失败，拒绝覆盖"
        return 1
    fi

    # 5) 提取远程版本号（必须存在；否则不允许覆盖）
    local remote_ver
    remote_ver="$(_extract_manager_version_from_file "${tmp}")"
    if [[ -z "${remote_ver}" ]]; then
        safe_remove_tmpfile "${tmp}"
        log_error "无法从远程脚本提取 MANAGER_VERSION，拒绝覆盖"
        return 1
    fi
    if [[ "${remote_ver}" != "${expected}" ]]; then
        safe_remove_tmpfile "${tmp}"
        log_error "下载版本与检查版本不一致（${remote_ver} / ${expected}），请稍后重试"
        return 1
    fi
    log_info "远程版本：${remote_ver}"

    # 6) 覆盖到目标
    if ! install -m 0755 "${tmp}" "${target}"; then
        safe_remove_tmpfile "${tmp}"
        log_error "覆盖目标失败：${target}"
        return 1
    fi
    safe_remove_tmpfile "${tmp}"

    # 7) 覆盖后核验：bash -n + 版本号必须等于远程版本
    if ! bash -n "${target}" 2>/dev/null; then
        log_error "覆盖后 bash -n 失败；尝试回滚到备份"
        if [[ -n "${backup_path}" && -f "${backup_path}" ]] && \
           cp -af -- "${backup_path}" "${target}" 2>/dev/null; then
            log_info "已回滚到：${backup_path}"
        fi
        return 1
    fi
    local installed_ver
    installed_ver="$(_extract_manager_version_from_file "${target}")"
    if [[ "${installed_ver}" != "${remote_ver}" ]]; then
        log_error "覆盖后版本核对失败：目标实际版本 ${installed_ver:-未知}，远程版本 ${remote_ver}"
        log_error "可能的原因：脚本路径识别错误，写入的不是当前运行的主脚本。"
        echo "  - 目标脚本路径：${target}"
        if [[ -f "${SHORTCUT_PATH}" ]]; then
            echo "  - 快捷命令路径：${SHORTCUT_PATH}"
            echo "  - 快捷命令内容（前 5 行）："
            sed -n '1,5p' "${SHORTCUT_PATH}" | sed 's/^/      /'
        else
            echo "  - 快捷命令路径：未安装"
        fi
        if [[ -n "${backup_path}" && -f "${backup_path}" ]] && \
           cp -af -- "${backup_path}" "${target}" 2>/dev/null; then
            log_info "已回滚到：${backup_path}"
        fi
        return 1
    fi
    log_ok "管理脚本已更新到 ${installed_ver}（路径：${target}）"

    # 8) 同步快捷命令 wrapper（仅当带项目标记时）
    sync_wrapper_to_target "${target}"

    # 不能让旧进程继续使用旧版的下载、校验和回滚逻辑。
    log_info "正在加载新版管理脚本并重新检查组件..."
    exec "${target}" --continue-update
    return 1
}

# 一键检查更新：先处理管理脚本，再由当前版本检查组件。
check_and_update_all() {
    log_step "一键检查更新"

    # ---------- 管理脚本 ----------
    local mgr_cur mgr_remote mgr_state mgr_run_path mgr_shortcut_path mgr_shortcut_target
    mgr_cur="${MANAGER_VERSION}"
    if [[ "${1:-}" == --continue-update ]]; then
        # 已在替换前、替换后核对过版本，本轮不再自更新。
        mgr_remote="${mgr_cur}"
    else
        mgr_remote="$(_fetch_remote_manager_version 2>/dev/null || true)"
    fi
    mgr_run_path="$(get_manager_script_path 2>/dev/null || true)"
    if [[ -f "${SHORTCUT_PATH}" ]]; then
        mgr_shortcut_path="${SHORTCUT_PATH}"
        if grep -q "${SHORTCUT_MARKER}" "${SHORTCUT_PATH}" 2>/dev/null; then
            mgr_shortcut_target="$(_extract_wrapper_target "${SHORTCUT_PATH}")"
            [[ -z "${mgr_shortcut_target}" ]] && mgr_shortcut_target="（未能解析 exec 目标）"
        else
            mgr_shortcut_target="（非本项目创建，未解析）"
        fi
    else
        mgr_shortcut_path="未安装"
        mgr_shortcut_target="N/A"
    fi
    if [[ -z "${mgr_run_path}" ]]; then
        mgr_state="路径异常（无法识别真实主脚本）"
    elif [[ -z "${mgr_remote}" ]]; then
        mgr_state="无法检测（仓库可能为 Private，或网络受限）"
    elif [[ "${mgr_remote}" == "${mgr_cur}" ]]; then
        mgr_state="已最新"
    else
        mgr_state="可更新"
    fi

    hr
    cat <<EOF
管理脚本：
  - 当前版本: ${mgr_cur}
  - 远程版本: ${mgr_remote:-未知}
  - 当前运行路径: ${mgr_run_path:-未识别}
  - 快捷命令路径: ${mgr_shortcut_path}
  - 快捷命令指向: ${mgr_shortcut_target}
  - 状态: ${mgr_state}

EOF
    local a
    if [[ "${mgr_state}" == 可更新 ]]; then
        hr
        echo "是否先更新管理脚本，再由新版检查组件? [y/N]"
        read -r a
        [[ "${a}" =~ ^[Yy]$ ]] || { log_info "已取消"; return; }
        update_manager_script "${mgr_remote}" || { log_error "管理脚本更新失败，已停止组件更新"; return 1; }
        return 0
    fi

    # 未安装不请求上游。状态残留、版本未知或查询失败不能算作已最新。
    local ss_cur="—" ss_latest="—" ss_state="未安装"
    if is_ss2022_installed; then
        check_component_version ss2022 ss_cur ss_latest ss_state
    elif [[ "$(info_get '.ss2022.installed')" == true || -e "${SS_CONFIG}" || -e "${SS_SERVICE}" ]]; then
        ss_state="安装不完整，请重新安装"
    fi

    local stls_cur="—" stls_latest="—" stls_state="未安装"
    if is_shadowtls_installed; then
        check_component_version shadowtls stls_cur stls_latest stls_state
    elif [[ "$(info_get '.shadowtls.installed')" == true || "$(info_get '.shadowtls.enabled')" == true || -e "${STLS_SERVICE}" || -e "${STLS_ENV}" ]]; then
        stls_state="安装不完整，请重新启用"
    fi

    # ---------- 快捷命令 ----------
    local sc_state
    if shortcut_installed; then
        sc_state="正常"
    elif [[ -e "${SHORTCUT_PATH}" ]]; then
        sc_state="存在但非本项目创建（保留，不修复）"
    else
        sc_state="缺失（建议修复）"
    fi

    # ---------- 报表 ----------
    cat <<EOF
shadowsocks-rust：
  - 当前版本: ${ss_cur:-未知}
  - 最新版本: ${ss_latest:-未知}
  - 状态: ${ss_state}

shadow-tls：
  - 当前版本: ${stls_cur:-未知}
  - 最新版本: ${stls_latest:-未知}
  - 状态: ${stls_state}

快捷命令：
  - 路径: ${SHORTCUT_PATH}
  - 状态: ${sc_state}
EOF
    hr

    local has_update=0 incomplete=0 failed=0 state
    for state in "${mgr_state}" "${ss_state}" "${stls_state}" "${sc_state}"; do
        case "${state}" in
            可更新|需修复*|缺失*) has_update=1 ;;
            已最新|未安装|正常) ;;
            *) incomplete=1 ;;
        esac
    done
    if (( incomplete )); then
        log_warn "部分项目未能确认或需要手动处理，请查看上方状态"
    fi
    if (( ! has_update )); then
        (( ! incomplete )) || return 1
        log_ok "全部已是最新（或不需要修复）"
        return 0
    fi

    echo "是否执行可用更新? [y/N]"
    read -r a
    [[ "${a}" =~ ^[Yy]$ ]] || { log_info "已取消"; return; }

    if [[ "${ss_state}" == 可更新 || "${ss_state}" == 需修复* ]]; then
        update_shadowsocks_rust "${ss_latest}" || { log_warn "shadowsocks-rust 更新失败"; failed=1; }
    fi
    if [[ "${stls_state}" == 可更新 || "${stls_state}" == 需修复* ]]; then
        update_shadowtls "${stls_latest}" || { log_warn "shadow-tls 更新失败"; failed=1; }
    fi
    if [[ "${sc_state}" == 缺失* ]]; then
        install_shortcut_command || { log_warn "快捷命令修复失败"; failed=1; }
    fi
    if (( failed || incomplete )); then log_warn "部分项目未能完成更新或检查"; fi

    (( ! failed && ! incomplete )) || return 1
    log_ok "更新流程结束。"
}

# -----------------------------------------------------------------------------
# 主菜单
# -----------------------------------------------------------------------------
status_line() {
    # v0.1.6：用综合判定（info + 配置文件 + service 文件 + 二进制），
    # 防止 info.json 残留 / service 文件残留导致状态误判
    local v4 v6 ss_port stls_port mode ss_mode stls_dom
    v4="$(info_get '.network.ipv4')"
    v6="$(info_get '.network.ipv6')"
    ss_port="$(info_get '.ss2022.public_port')"
    stls_port="$(info_get '.shadowtls.port')"
    mode="$(info_get '.network.listen_mode')"
    ss_mode="$(info_get '.ss2022.mode')"
    stls_dom="$(info_get '.shadowtls.tls_domain')"

    local ss_installed=0 stls_installed=0 stls_enabled=0
    is_ss2022_installed       && ss_installed=1
    is_shadowtls_installed    && stls_installed=1
    is_shadowtls_enabled_real && stls_enabled=1

    local ss_active stls_active
    if (( ss_installed )) && systemctl is-active --quiet "${SS_SERVICE_NAME}" 2>/dev/null; then
        ss_active="运行中"
    else
        ss_active="未运行"
    fi
    if (( stls_installed )) && systemctl is-active --quiet "${STLS_SERVICE_NAME}" 2>/dev/null; then
        stls_active="运行中"
    else
        stls_active="未运行"
    fi

    # 未安装时端口 / 模式显示 N/A，避免给残留 info.json 留下读数错觉
    local ss_label stls_label ss_port_disp ss_mode_disp stls_port_disp stls_dom_disp
    if (( ss_installed )); then
        ss_label="已安装"
        if (( stls_enabled )); then ss_port="$(info_get '.ss2022.local_port')"; fi
        ss_port_disp="${ss_port:-N/A}"
        ss_mode_disp="${ss_mode:-N/A}"
    else
        ss_label="未安装"
        ss_port_disp="N/A"
        ss_mode_disp="N/A"
    fi
    if (( stls_installed )); then
        stls_label="已安装"
        stls_port_disp="${stls_port:-N/A}"
        stls_dom_disp="${stls_dom:-N/A}"
    else
        stls_label="未安装"
        stls_port_disp="N/A"
        stls_dom_disp="N/A"
    fi

    echo "版本: ${MANAGER_VERSION}  监听模式: ${mode:-dual}"
    echo "IPv4: ${v4:-未检测}"
    echo "IPv6: ${v6:-未检测}"
    echo "SS2022: ${ss_label} / ${ss_active}  端口: ${ss_port_disp}  模式: ${ss_mode_disp}"
    if (( stls_enabled )); then
        echo "ShadowTLS: 已启用 / ${stls_active}  端口: ${stls_port_disp}  伪装: ${stls_dom_disp}"
    else
        echo "ShadowTLS: ${stls_label} / ${stls_active}  端口: ${stls_port_disp}"
    fi
    echo "系统时钟: $(time_status_label)  快捷命令: $(shortcut_status_label)"
    echo "NTP 服务: $(ntp_status_label)"
}

# 快捷命令 3 态：
#   - 本项目 wrapper（带标记） → 显示 "ss2022"（绿）
#   - 路径不存在               → 显示 "未安装"（黄）
#   - 路径存在但缺少标记       → 显示 "冲突"（红）
shortcut_status_label() {
    if shortcut_installed; then
        printf 'ss2022'
    elif [[ -e "${SHORTCUT_PATH}" ]]; then
        printf '冲突'
    else
        printf '未安装'
    fi
}

menu_sep() {
    hr
}

read_menu_choice() {
    echo "请输入选项:"
    read -r "$1"
}

print_main_menu() {
    cat <<EOF
SS2022 + ShadowTLS 管理脚本 ${MANAGER_VERSION}
EOF
    status_line
    menu_sep
    cat <<'EOF'
主菜单:
  1) 一键安装 / 重装
  2) 启用 / 配置 ShadowTLS
  3) 查看节点信息
  4) 服务管理
  5) 网络与时间
  6) 高级设置
  7) 一键检查更新
  8) 一键完整卸载
  0) 退出
EOF
    menu_sep
}

# ----------- 子菜单 -----------

submenu_shadowtls() {
    while :; do
        menu_sep
        cat <<'EOF'
ShadowTLS v3:
  1) 启用 ShadowTLS v3
  2) 停用 ShadowTLS（保留二进制和配置）
  3) 卸载 ShadowTLS（删除二进制和配置）
  0) 返回主菜单
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) enable_shadowtls ;;
            2) disable_shadowtls ;;
            3) uninstall_shadowtls ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_service() {
    while :; do
        menu_sep
        cat <<'EOF'
服务管理:
  1) 重启全部服务（SS2022 + ShadowTLS）
  2) 查看服务状态
  3) 查看日志（最近 100 行 / 实时跟踪，Ctrl+C 返回）
  4) 启动服务
  5) 停止服务
  0) 返回主菜单
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1|4)
               local op=restart_service
               [[ "${c}" != 4 ]] || op=start_service
               if ! is_ss2022_installed; then
                   log_warn "SS2022 未安装或安装不完整"
               elif "${op}" "${SS_SERVICE_NAME}" && is_shadowtls_enabled_real; then
                   "${op}" "${STLS_SERVICE_NAME}"
               fi
               ;;
            2) status_service "${SS_SERVICE_NAME}"
               echo
               is_shadowtls_installed && status_service "${STLS_SERVICE_NAME}"
               ;;
            3) log_menu; continue ;;
            5) is_shadowtls_installed && stop_service "${STLS_SERVICE_NAME}"
               is_ss2022_installed && stop_service "${SS_SERVICE_NAME}"
               ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_network_time() {
    while :; do
        menu_sep
        cat <<'EOF'
网络与时间:
  1) 检测公网 IP（IPv4 / IPv6）
  2) 设置服务器域名
  3) 设置监听模式（IPv4 / IPv6 / 双栈）
  4) 查看时间状态
  5) 自动校准时间
  6) 详细时间诊断
  7) 设置时区
  0) 返回主菜单
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) refresh_public_ips ;;
            2) set_server_domain ;;
            3) set_listen_mode_interactive ;;
            4) show_time_status ;;
            5) sync_time_auto ;;
            6) show_time_raw_diagnostics ;;
            7) set_timezone_interactive
               # 用户在时区菜单按 0 / 留空 → 返回 MENU_RC_SKIP_PAUSE，跳过 press_any_key
               [[ $? -eq ${MENU_RC_SKIP_PAUSE} ]] && continue
               ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_modify_ss2022() {
    while :; do
        menu_sep
        cat <<'EOF'
修改 SS2022 设置:
  1) 修改端口
  2) 修改密码
  3) 修改加密方式
  4) 卸载 SS2022（保留 ShadowTLS / 不动其它）
  0) 返回上一级
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) modify_ss2022_port ;;
            2) modify_ss2022_password ;;
            3) modify_ss2022_method ;;
            4) uninstall_ss2022 ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_modify_shadowtls() {
    while :; do
        menu_sep
        cat <<'EOF'
修改 ShadowTLS 设置:
  1) 修改端口
  2) 修改密码
  3) 修改伪装域名
  0) 返回上一级
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) modify_stls_port ;;
            2) modify_stls_password ;;
            3) modify_stls_domain ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_udp_bbr() {
    while :; do
        menu_sep
        cat <<'EOF'
UDP / BBR 设置:
  1) 设置 UDP 模式
  2) 启用 BBR
  3) 查看系统优化状态
  0) 返回上一级
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) set_udp_mode
               # 用户在 UDP 模式菜单按 0 → MENU_RC_SKIP_PAUSE，跳过 press_any_key
               [[ $? -eq ${MENU_RC_SKIP_PAUSE} ]] && continue
               ;;
            2) enable_bbr ;;
            3) show_sys_opt ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
        press_any_key
    done
}

submenu_advanced() {
    while :; do
        menu_sep
        cat <<'EOF'
高级设置:
  1) 修改 SS2022 设置
  2) 修改 ShadowTLS 设置
  3) UDP / BBR 设置
  0) 返回主菜单
EOF
        menu_sep
        read_menu_choice c
        case "${c}" in
            1) submenu_modify_ss2022 ;;
            2) submenu_modify_shadowtls ;;
            3) submenu_udp_bbr ;;
            0) return ;;
            *) log_error "无效选项：${c}" ;;
        esac
    done
}

dispatch() {
    local c="$1"
    case "${c}" in
        1) install_ss2022 ;;
        2) submenu_shadowtls ;;
        3) show_node_info_with_confirm ;;
        4) submenu_service ;;
        5) submenu_network_time ;;
        6) submenu_advanced ;;
        7) check_and_update_all ;;
        8) uninstall_all ;;
        0) exit 0 ;;
        *) log_error "无效选项：${c}" ;;
    esac
}

main_loop() {
    while :; do
        print_main_menu
        read_menu_choice choice
        dispatch "${choice}"
        # 子菜单内部自己处理 press_any_key；主菜单的一键动作再补一次
        case "${choice}" in
            1|3|7|8) press_any_key ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# 入口
# -----------------------------------------------------------------------------
main() {
    check_root
    detect_os
    detect_arch
    ensure_project_dirs
    if [[ "${1:-}" == --continue-update ]]; then
        check_and_update_all --continue-update
        press_any_key
    fi
    main_loop
}

main "$@"
