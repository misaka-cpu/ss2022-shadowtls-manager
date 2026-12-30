# ss2022-shadowtls-manager

SS2022 + ShadowTLS v3 一体化管理脚本，适用于 Debian / Ubuntu / CentOS 9 系列。

## 当前状态

- 当前版本：**v1.0.26**
- 状态：**稳定版**
- 已在 Debian / Ubuntu / CentOS 9 上经过实测；仍建议先在干净 Debian / Ubuntu / CentOS 测试后再用于长期环境

## 功能特点

1. **一键安装 / 管理 Shadowsocks 2022**：基于 `shadowsocks-rust`，systemd 托管
2. **可选启用 ShadowTLS v3**：基于 `ihciah/shadow-tls`，TCP 流伪装为 TLS 1.3 握手
3. **自动创建 `ss2022` 快捷命令**：安装成功后自动写入 `/usr/local/bin/ss2022`，并通过项目标记保护，绝不覆盖他人同名文件
4. **安装/启用完成直接显示完整文字链接**：只在终端输出推荐 ss:// / SS+ShadowTLS 合并链接，无需再去其它菜单，亦不渲染图像、不保存任何文件
5. **支持 IPv4 / IPv6 / 双栈**：URI 自动加 `[ ]`、`[::]:port` 监听拼接精确
6. **支持 sing-box / mihomo / Clash Meta / Shadowrocket / Surge 客户端配置输出**
7. **支持时间同步检查和校准**：分别显示系统报告的时钟状态和本机 NTP 服务状态；识别 `systemd-timesyncd` / `chronyd` / `chrony` / `ntp` / `ntpd` / `ntpsec` / `openntpd`，优先选择运行中的服务；不自动安装 chrony
8. **统一一键检查更新**：管理脚本本体 + `shadowsocks-rust` + `shadow-tls` + 快捷命令 wrapper 一表呈现，下载后 `bash -n` 校验通过才覆盖
9. **一键完整卸载**：仅停止本项目的 systemd 服务，检查端口释放情况，删除项目配置且不备份。卸载前需自行保存节点信息
10. **安全边界**：
    - **不执行** `nft flush ruleset` / `nft -f` / `nft delete`
    - **不修改** `/etc/nftables.conf`
    - **不自动修改**现有 nftables 规则（仅提示检查端口，不输出未经验证的规则命令）
    - **不修改** `nftables-nat-rust-enhanced` 项目
    - **不删除** `/usr/local/sbin/` 下任何非本项目文件
    - 删除任何项目内文件前均显示路径，整盘删除需用户输入 `YES` 二次确认

## 支持系统

- Debian 11 / 12
- Ubuntu 20.04 / 22.04 / 24.04
- CentOS / RHEL / Rocky / AlmaLinux 9 系列
- 架构：amd64 / arm64

从 **v1.0.21** 起，shadowsocks-rust 使用上游 `x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl` 静态发布包，避免 GNU 包因系统 glibc 版本较旧而无法启动。下载后先运行 `ssserver --version` 验证可运行性，通过后才安装；无需手动升级系统 glibc。

> v1.0.x 已在 Debian 12、Ubuntu 24.04、CentOS 9 上实测；其它发行版/版本组合可能仍有差异，遇到问题请提 Issue 并附带 `lsb_release -a` 或 `cat /etc/os-release`，以及 `journalctl -u ss2022 -n 80 --no-pager`。

## 一行安装

在 VPS 上以 **root** 身份执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/misaka-cpu/ss2022-shadowtls-manager/main/install.sh)
```

这条命令从 **main 主分支**下载安装器和管理脚本。修复只有合并到 main 后才会通过此命令生效。

进入菜单后，选择 `1) 一键安装 / 重装`，按提示配置端口、密码和转发模式。针对 glibc 兼容性问题，应确认管理脚本为 **v1.0.21 或更新版本**，下载文件名包含 `unknown-linux-musl.tar.xz`。

从 **v1.0.23** 起，shadowsocks-rust / ShadowTLS 发布文件下载单次最多 600 秒、连接最多 20 秒；持续 60 秒低于 1 KiB/s 会中断并重试。网络中断、超时或可重试 HTTP 错误最多尝试 3 次，间隔 2 秒，在**本次安装内**利用已下载部分续传；服务端不支持续传时从头下载。最终失败仍清理临时文件，不跨安装保留下载缓存。遇到旧版 `curl: (28)` / 120 秒超时，可重新执行一行安装加载新版后再选 `1`，无需完整卸载。

从 **v1.0.24** 起，安装提示与主菜单使用相同的安装判断。首次安装只有在配置和服务文件写入、服务启动成功后才记录“已安装”；旧版下载失败留下的单独标记会在重试安装时纠正。如果已有配置但安装不完整，仍须确认覆盖并备份已有配置。正常重装仍保留确认流程；重装失败不会清除原有的已安装标记，也不会报告本次安装成功。

从 **v1.0.25** 起，配置变更会先备份受影响的文件到 `/etc/ss2022-shadowtls-manager/backup/change.*`，备份失败则停止。服务启动成功后才保存新参数，出错时尝试恢复原文件和服务状态。若提示恢复不完整，请按提示检查备份和服务日志。

启用 ShadowTLS 时，SS2022 后端只监听 `127.0.0.1`，重装或更换本机端口会同步更新转发目标。要使用公网 UDP，请先停用 ShadowTLS，再选择 `udp_only` 或 `tcp_and_udp`。

**旧版更新失败、回滚后仍提示“已最新”：** 退出旧菜单，重新执行上方一行安装命令。确认菜单版本为 **v1.0.26 或更高**，再选择 `7) 一键检查更新`。脚本会按实际二进制纠正版本记录，再询问是否更新。无需卸载、重装 SS2022 或修改 glibc。旧版已经运行中的更新流程仍使用旧逻辑。

**已执行一键完整卸载：** 重新运行上面的命令，按全新安装流程配置即可。完整卸载不会保留或自动恢复原端口、密码等配置；安装完成后，按新节点信息更新客户端。

**仍保留安装但遇到 `GLIBC_2.38` / `GLIBC_2.39 not found`：** 先运行上面的命令加载新版管理脚本，再选择 `7) 一键检查更新`。当 shadowsocks-rust 显示 `需修复（ssserver 无法运行）` 时，确认执行更新，即使版本号相同也会重新下载可运行的程序，保留现有端口、密码和配置。

`install.sh` 负责 bootstrap：

1. 检查 root
2. **自动准备主脚本运行所需的全部必需依赖**（`ca-certificates curl jq xz-utils iproute2 openssl tar` / RHEL 系为 `... xz iproute openssl tar`），并做二次检查
3. 分别读取系统时钟同步报告和已知 NTP 服务；通过 `systemctl show` 的 `LoadState` 属性检测服务，不解析服务列表。未检测到已知服务或无法读取状态时，只给出可选手动安装 `chrony` 的命令，不询问 y/N、不自动安装
4. 下载主脚本到 `/tmp` 临时文件并执行 `bash -n` 校验
5. 备份旧版本并安装主脚本
6. 创建或更新本项目的 `ss2022` 快捷命令
7. `exec /root/ss2022-shadowtls-manager.sh` 直接进入交互菜单

> 依赖自动安装集中在 `install.sh` bootstrap 阶段完成。**主菜单内不会执行 `apt`/`dnf`/`yum`**，因此一键安装 SS2022 时不会出现菜单卡住或 apt/dpkg 输出与菜单提示混在一起的错乱问题。
>
> 若进入菜单后仍提示缺依赖，请重新运行上面的一行安装命令让 `install.sh` 自动修复，或按提示手动安装依赖后再运行 `ss2022`。

> SS2022 对系统时间较敏感。“已同步（系统报告）”不等于“本机 NTP 服务正在运行”，未检测到已知服务也不等于时钟未同步；请分别查看两项状态。已有可用校时服务时无需再安装 chrony。**主菜单的「网络与时间 → 自动校准时间」只使用系统已有 NTP 服务、不会执行 `apt`/`dnf`/`yum`**；确实缺少校时服务时，可按提示手动安装 chrony 后再回菜单校准时间。

> 仓库 Private 时 `raw.githubusercontent.com` 无法直接访问，请改用 `scp` 或 `git pull` 把 `ss2022-shadowtls-manager.sh` 同步到 `/root/`，然后 `chmod +x && /root/ss2022-shadowtls-manager.sh`。

## 备用安装命令（Public 仓库长格式）

```bash
curl -fsSL https://raw.githubusercontent.com/misaka-cpu/ss2022-shadowtls-manager/main/ss2022-shadowtls-manager.sh \
    -o /root/ss2022-shadowtls-manager.sh \
  && chmod +x /root/ss2022-shadowtls-manager.sh \
  && /root/ss2022-shadowtls-manager.sh
```

## 快捷命令

SS2022 安装成功后，主脚本会自动创建：

```
/usr/local/bin/ss2022
```

包含以下标记，便于本项目识别归属（绝不覆盖同名非本项目文件）：

```
# managed by ss2022-shadowtls-manager
```

以后直接：

```bash
ss2022
```

即可进入管理菜单。

## 主菜单

```
SS2022 + ShadowTLS 管理脚本 v1.0.26
版本: v1.0.26  监听模式: dual
IPv4: x.x.x.x
IPv6: xxxx::xxxx
SS2022: 已安装 / 运行中  端口: 18388  模式: tcp_only
ShadowTLS: 已启用 / 运行中  端口: 8443  伪装: www.bing.com
系统时钟: 已同步（系统报告）  快捷命令: ss2022
NTP 服务: systemd-timesyncd.service（运行中）
------------------------------------------------------------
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
------------------------------------------------------------
请输入选项:
```

## 一键检查更新

主菜单 → `7) 一键检查更新`：

- 优先检查管理脚本。有新版时先询问是否更新，备份原脚本并校验语法和版本。更新成功后立即加载新版，由新版检查 `shadowsocks-rust`、`shadow-tls` 和快捷命令。取消或更新管理脚本失败时，本轮不再更新组件。
- 检查时自动按组件的 `--version` 输出校正 `info.json` 中的版本字段，不更改节点配置或重启服务。无法识别时保留原记录，提示版本未知。
- **安装组件更新仍须确认 `y`**。选择取消，已校正的版本记录仍会保留。
- shadowsocks-rust 会检查已有程序能否运行；无法运行时显示 `需修复（ssserver 无法运行）`，确认后支持同版本修复并保留配置
- 二进制更新先下载并验证，验证通过、备份成功后才替换文件并重启服务。启动或版本保存失败时尝试恢复旧文件和服务，保留原版本记录。停用中的 ShadowTLS 更新后仍保持停用
- 未安装的组件跳过查询。安装不完整、版本未知、远程查询失败会分别提示，不会汇总为“全部已是最新”

## 一键完整卸载

主菜单 → `8) 一键完整卸载`，输入 `YES` 二次确认。

**完整卸载不备份配置，且会删除项目内已有的 `backup` 目录。** 请提前将需保留的配置或节点信息另存到项目目录之外。

**会做**：

- 直接删除本项目配置、状态文件及项目内备份
- 检查 systemd 单元路径和项目标记，仅停止并禁用本项目服务。无法确认归属时中止清理
- 删除项目自有文件（含 `/usr/local/bin/ss2022` wrapper，前提是包含 `managed by ss2022-shadowtls-manager` 标记）
- 报告端口的释放状态和占用进程明细，不按进程名终止其它实例

**不会做**：

- 不动 nftables 规则与 `/etc/nftables.conf`
- 不动 `nftables-nat-rust-enhanced` 项目
- 不卸载 apt 包（curl / jq / chrony / wget 全部保留）
- 不删 ufw / firewalld 端口规则（提示用户自行检查）
- 不删 `${SYSCTL_CONF}`（BBR 配置）—— 提示用户自行清理
- 不删任何非本项目创建的文件

## 安全约束

本脚本与 `nftables-nat-rust-enhanced` 等其它 nftables 管理项目**完全隔离**：

| 类别 | 行为 |
|---|---|
| `nft flush ruleset` / `nft -f` / `nft delete` | **禁止**（静态扫描 0 处真实调用） |
| 修改 `/etc/nftables.conf` | **禁止** |
| 覆盖 `/usr/local/sbin/` 下非本项目文件 | **禁止** |
| 宽泛 `rm -rf` | **禁止**；所有 `rm` 走路径白名单 / 标记校验 / 项目常量比对 |

防火墙检测：检测到 `nft` 命令时，仅显示普通信息提示，说明未检查或修改现有规则；这不代表端口已被拦截，也不判断规则由哪个项目管理。TCP+UDP 模式合并提示一次，不再输出假定表名和链名的 `nft add rule` 示例。`ufw` / `firewalld` 仍先输出手动命令并逐协议询问 `[y/N]`，只有在用户明确输入 `y` 时才执行对应命令。安装流程默认零防火墙改动。

## 常见问题

| 现象 | 排查路径 |
|---|---|
| 一键完整卸载后端口仍被占用 | 查看卸载总结中的占用进程，核实所属服务后手动处理。脚本不会按名称批量结束进程 |
| 重新安装同端口提示被占用 | 按转发模式分别检查 TCP、UDP。只有能确认全部占用者都是本项目对应服务主进程时才能复用，请检查其它进程或更换端口 |
| `GLIBC_2.38` / `GLIBC_2.39 not found` | GNU 二进制与系统 glibc 不兼容；按「一行安装」中的说明加载 v1.0.21 或更新管理脚本，再安装或执行同版本修复，使用 musl 包 |
| `ssserver` 其它启动失败 | `journalctl -u ss2022 -n 80 --no-pager`；根据具体错误检查二进制可运行性、端口占用、配置和 PSK 长度 |
| `shadow-tls` 启动失败 | 检查 `/etc/shadowtls/config.env` 中 `SERVER_ADDR` 是否指向 SS2022 本机端口；`shadow-tls --help` 验证二进制 |
| IPv6 不通 | 确认 VPS 是否分配 IPv6；`cat /proc/sys/net/ipv6/bindv6only`；客户端网络是否双栈 |
| 合并链接导入失败 | 主菜单「查看节点信息」中确认后查看 sing-box / mihomo 配置模板 |
| 时间同步异常 | 「网络与时间 → 自动校准时间」；systemd-timesyncd 不可用时可改用 chrony |
| GitHub API 限流导致无法检测最新版本 | 一键检查更新会自动回退到 `releases/latest` 302 跳转抓 tag；都失败时友好提示，旧版本不受影响 |

## 版本规划

- **v0.1.x-alpha**：内部测试 + 公开测试
- **v0.2.x-beta**：第一个 beta release，配套 `install.sh` 一行安装
- **v1.0.0**：稳定版，已在 Debian / Ubuntu / CentOS 9 上实测；一行安装自动建快捷命令、依赖安装多发行版超时、时间显示明确解释 UTC 偏移、一键完整卸载默认不备份、BBR 状态友好化
- **v1.0.1**：修复依赖安装在网络源慢时长时间卡住的体验问题——必需依赖批量安装并收紧超时（索引 60s / 安装 120s）、`qrencode` / `chrony` 改为可选不再默认阻塞、超时/失败给出软件源诊断与手动命令
- **v1.0.2**：修复 v1.0.1 残留逻辑漏洞——必需依赖安装失败 / 超时后脚本必定停止并返回菜单（绝不再输出"依赖检查完成"）、错误提示与软件源诊断改为短行分块、缺失命令以 `jq / xz/xzcat / dig/nslookup / ip / ss` 等用户可读形式列出；时间同步路径不再自动安装 chrony
- **v1.0.3**：彻底移除终端二维码渲染功能与对 `qrencode` 的依赖；安装 / 启用完成与「查看节点信息」均只输出完整文字链接 + 客户端配置模板。安装流程进一步轻量化：防火墙改为打印手动命令 + `[y/N]` 默认 No；BBR / 客户端模板大段输出 / 一键检查更新 / chrony 等可选功能全部不在安装路径中触发，仅在对应高级菜单按需调用
- **v1.0.4**：主脚本取消自动安装系统依赖，避免软件源慢导致主流程长时间卡住。缺少必需依赖时打印按发行版分组的手动安装命令并停止当前安装流程返回菜单，不再进入加密方式选择；`install.sh` 仍保留 curl / ca-certificates 的最小 bootstrap
- **v1.0.6**：优化缺依赖时的新手引导。缺少必需依赖时先询问是否自动安装，默认 No；只有输入 `y` 才按当前系统批量安装必需依赖，并在安装后二次检查。手动修复命令只显示当前系统对应的一行命令，自动安装失败或依赖仍缺失时不会继续进入 SS2022 安装流程
- **v1.0.7**：同步安装器版本常量 `INSTALLER_VERSION`，统一 `MANAGER_VERSION` / `SCRIPT_VERSION` / `INSTALLER_VERSION`，避免 GitHub 文件列表和版本显示不一致
- **v1.0.8**：修复自动安装依赖后因包管理器返回码 / timeout 误报失败的问题。自动安装后以二次依赖检查结果为准，并优化依赖失败提示排版，减少终端错位输出
- **v1.0.9**：修复 `timedatectl` 显示 `NTP service: n/a` 时自动校准时间无效的问题。网络与时间菜单可在用户确认后安装 chrony；一键安装 SS2022 主流程仍不安装 chrony
- **v1.0.10**：修复 chrony 安装后因包管理器返回码 / timeout 误报失败的问题；安装后以 `detect_ntp_unit` 二次检测为准；修复 Debian/Ubuntu `chrony.service` 识别；优化 NTP 手动安装提示排版
- **v1.0.11**：修复 NTP unit 已 active 时仍误报启用失败的问题；自动校准时间后最多等待 30 秒同步；chrony/chronyd 已运行但尚未同步时提示等待而非失败；优化 `timedatectl` synchronized=no 的说明
- **v1.0.12**：自动校准时间等待后仍未同步时增加 chrony / systemd-timesyncd 排障提示；chrony/chronyd 会输出 `chronyc tracking` 与 `chronyc sources -v`，并提示上游时间源不可达的常见原因
- **v1.0.13**：优化 chrony sources 诊断逻辑，存在 `^*` / `^+` 可用时间源时不再提示修改 `chrony.conf`；仅在无可用 NTP 源时显示更换 NTP 源建议
- **v1.0.14**：优化自动安装依赖时的终端输出，包管理器原始输出写入临时日志；成功/失败提示改为简洁块状输出，避免 apt/dpkg 输出与菜单提示混在一起
- **v1.0.15**：修复自动校准时间输出错乱；时间状态默认改为简洁块状输出，raw `timedatectl` 仅在详细诊断中显示；chrony 安装命令超时但 NTP 服务已可用时不再误导性警告
- **v1.0.16**：将依赖自动安装移动到 `install.sh` bootstrap 阶段并做二次检查；主脚本菜单内不再执行 `apt`/`dnf`/`yum`，缺依赖时只显示当前系统对应修复命令并停止安装；彻底避免 apt/dpkg 输出与菜单提示混在一起，保持主安装流程干净稳定
- **v1.0.17**：主菜单内彻底取消 chrony 自动安装，「网络与时间 → 自动校准时间」只使用系统已有 NTP 服务、缺失时只显示手动安装命令并返回菜单；chrony 的可选安装移至 `install.sh` bootstrap 阶段（检测无 NTP 服务时询问，默认安装、可跳过、失败不阻塞进入菜单）
- **v1.0.18**：简化 `install.sh` bootstrap 阶段终端输出；依赖和 chrony 日志路径改为单独块状显示；避免新机器一行安装时长中文提示在 SSH 终端横向错位；进入主菜单前增加清晰分隔
- **v1.0.19**：紧急修复主菜单和子菜单在 SSH 终端中的错乱显示；菜单输出改为固定左对齐文本；移除菜单区域的清屏、颜色状态词、动态宽度和补空格排版；避免中文宽度导致菜单错位；功能逻辑不变
- **v1.0.20**：`install.sh` 取消 chrony 交互安装；无 NTP 服务时仅提示手动安装命令；避免新机器首次安装时 chrony 路径导致输出错乱；bootstrap 只负责主脚本必需依赖
- **v1.0.21**：改用 musl 静态版 ssserver，安装前验证二进制能否运行；重装及一键更新可修复同版本的 glibc 不兼容二进制。
- **v1.0.22**：nftables 改为普通信息提示，移除未经检测的管理项目名称及固定表/链的示例命令；TCP+UDP 合并提示，保留 ufw/firewalld 的逐协议确认流程。
- **v1.0.23**：NTP 检测改读服务属性并优先运行中的服务，分开显示时钟与服务状态；发布文件下载延长超时、有限重试和本次安装内断点续传。
- **v1.0.24**：修复安装失败却提示已安装；统一安装判断、延后成功标记、纠正旧失败标记，同时保留已有配置的覆盖确认。
- **v1.0.25**：配置变更失败尝试恢复，优化二进制更新、端口检查、服务归属判断和依赖检测。
- **v1.0.26**（当前）：按实际程序版本纠正回滚后的错误记录，管理脚本自更新后由新版接手检查组件。
- **v1.0.x**：仅修复缺陷，不引入 breaking change

## 贡献 / 反馈

- Issue：欢迎提 bug 与改进建议，请附 OS / 版本号 / 复现步骤
- 测试清单见 [`TESTING.md`](./TESTING.md)
- 变更记录见 [`CHANGELOG.md`](./CHANGELOG.md)

## 许可

本仓库源代码遵循当前 LICENSE 文件（如无则视为暂未声明）。脚本所安装的上游组件遵循各自 LICENSE：

- [shadowsocks/shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust)
- [ihciah/shadow-tls](https://github.com/ihciah/shadow-tls)
