# Codex ISP

在 Windows 10/11 上为 **OpenAI Codex Desktop 桌面版** 提供独立的 `VPS (VLESS+Reality) → 静态住宅 ISP` 链式代理启动器：**不改 Windows 全局代理、不开 TUN 虚拟网卡、不影响浏览器/游戏/其他软件**。

> 本项目是独立工具，与 OpenAI 官方无关联；不提供代理节点、账号或 Mihomo 二进制。首次运行 `setup.ps1` 时会从官方 GitHub Release 下载并按固定 SHA-256 校验 `Mihomo v1.19.34`（详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。

---

## 工作方式

```text
Codex Desktop (MSIX 包内进程 + codex-app-server) / 隔离登录浏览器 / 专属终端
                                  │
                                  ▼
                         127.0.0.1:17897
                 私有 mihomo.exe（仅回环、无 TUN、Keep-Alive 15s）
                 ├── UDP → REJECT（防 QUIC 漏流）
                 ├── 出口检测 & OpenAI/Codex 域 → Relay (VLESS+Reality) → StaticISP
                 ├── 局域网/本地私网（或可选 CN GeoData）→ DIRECT
                 └── 其余海外流量 → Relay（VPS 中转）
```

核心隔离保障：
- **零全局系统代理侵入**：`allow-lan: false`、`bind-address: 127.0.0.1`、`tun.enable: false`、`dns.enable: false`，并自动剥离多余 `listeners`/`tunnels`/`external-controller`，绝不写入 Windows 系统代理或用户/系统级环境变量。
- **启动与重拉前出口强锁（Fail-Closed）**：首次启动及托盘每次重拉 Codex / 登录浏览器 / 终端前都会核对代理存活与实际出口 IP；若配置了 `expected_exit_ip` 且不匹配，直接熔断拒绝启动，绝不裸连。
- **Windows MSIX 双层代理隔离**：
  1. **Electron 外壳层**：优先通过 Windows 原生 `Invoke-CommandInDesktopPackage -PreventBreakaway` 在 `OpenAI.Codex` 包身份内启动 GUI 主程序，注入进程级 `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` 与 `--proxy-server`、`--disable-quic`，并核对新拉起的 GUI 进程；
  2. **后台 Agent 层**：运行期间自动在 `%USERPROFILE%\.codex\.env` 中写入带起止标记的托管代理块（不覆盖你原有条目），退出或代理意外停止时立即清理托管块与临时运行凭据，避免下次普通启动遇到 `Reconnecting / os error 10061` 卡死。
- **内置隔离登录浏览器**：托盘右键即可打开独立 Profile 的 Edge/Chrome 窗口走同一 ISP 出口完成首次 ChatGPT/OAuth 登录，完全不影响日常浏览器。
- **复用 Mac 端 Mihomo 配置**：可直接导入已有的 Mihomo `config.json`（自动识别 `dialer-proxy` 主出口/中转节点名；若未拷 `geoip.dat`/`geosite.dat`，自动安全降级为私网 `IP-CIDR` 直连；若原配置为 `log-level: silent`，运行态自动提升为 `info` 方便核验分流）。

---

## 快速上手（3 步）

### 前置准备
1. 安装官方 Windows 版 Codex Desktop（Microsoft Store 搜索 OpenAI Codex，或 PowerShell 运行）：
   ```powershell
   winget install --id 9PLM9XGG6VKS -s msstore
   ```
2. **推荐开启 Windows「开发人员模式」**（一次设置，无需重启）：
   - 打开 **设置 → 系统 → 开发者选项 → 开启「开发人员模式」**。
   - 原因：Windows Store / MSIX 包通过 `Invoke-CommandInDesktopPackage` 透传 Electron 代理参数时通常需要开启开发人员模式；若未开启，启动器会明确提示而不会悄悄裸连。

### 第 1 步：下载仓库并运行一次性初始化
将本仓库克隆（`git clone https://github.com/Walnutwax/codex-isp.git`）或下载 ZIP 解压到 Windows 本地目录（例如 `D:\Tools\codex-isp`），在仓库根目录打开 PowerShell 运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1
```

> 若 Windows 首次运行连不上 GitHub 下载内核，可手动下载官方 [mihomo-windows-amd64-compatible-v1.19.34.zip](https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-windows-amd64-compatible-v1.19.34.zip)（ARM64 选 `mihomo-windows-arm64-v1.19.34.zip`）后离线安装并校验 SHA-256：
> ```powershell
> powershell -ExecutionPolicy Bypass -File .\setup.ps1 -LocalMihomoZip "C:\Downloads\mihomo-windows-amd64-compatible-v1.19.34.zip"
> ```

### 第 2 步：放入你的 VPS + 静态 ISP 配置
目标文件路径为：
```text
%LOCALAPPDATA%\CodexISP\config.json
```

以下任选一种方式生成即可：
- **方式 A（从模板填写，最通用）**：
  编辑 `%LOCALAPPDATA%\CodexISP\config.json`（初始化时已从 [config/config.example.json](config/config.example.json) 复制），把 `<YOUR_...>` 占位符替换为你的真实 VPS (`VLESS+Reality`) 与静态 ISP 凭据。
- **方式 B（复用 Mac 端现有 Mihomo 配置）**：
  - 若你用的是公开版 macOS `Antigravity ISP`：先在 Mac 启动转发，在运行期间从 `~/Library/Application Support/AntigravityISP/runtime/<运行目录>/config.json` 安全复制一份到 Windows（该文件停止后会自动清理）；
  - 若你本地维护有独立的持久化 `config.json`（如 `~/Library/Application Support/Antigravity-ISP/config.json`）：直接安全传到 Windows 覆盖目标路径即可（可选一并拷贝 `geoip.dat`、`geosite.dat`，不拷也能正常工作）。

**强烈建议顺手锁定静态 ISP 出口 IP**：编辑 `%LOCALAPPDATA%\CodexISP\profile.json`，填入你的静态 ISP IP：
```json
{
  "proxy_host": "127.0.0.1",
  "proxy_port": 17897,
  "expected_exit_ip": "你的静态ISP出口IP",
  "manage_codex_env": true,
  "auto_exit_with_codex": false
}
```

可先做一次纯离线语法与内核规则预检（不影响正在运行的实例，不拉起 Codex）：
```powershell
.\Start-Codex-ISP.cmd -CheckOnly
```

### 第 3 步：启动使用
- **日常使用**：双击桌面自动生成的 **「Codex ISP」** 快捷方式（或双击 `Start-Codex-ISP.vbs`，无黑框闪烁）。
- 启动后会常驻右下角**系统托盘**（绿色圆点表示出口校验通过且已确认隔离；琥珀色表示降级或仅部分隔离；红色表示私有代理异常停止），右键菜单支持：
  - **打开 / 重拉 Codex Desktop**（每次重拉均会复核出口 IP 与旧实例）
  - **打开 ISP 隔离登录浏览器 (ChatGPT / OAuth)**（首次登录或查网页专用）
  - **打开 Codex ISP 专属终端 (PowerShell)**（已注入代理变量，可直接跑 `codex` CLI 或 `curl.exe`）
  - **立即复测出口 IP** / **查看 `proxy.log`** / **打开数据目录**
  - **退出并关闭私有代理**（会自动停掉 `mihomo.exe`、删除临时运行配置并清理 `.codex\.env` 托管块）
- **排查日志**：命令行运行 `.\Start-Codex-ISP.cmd` 可实时打印每一步状态；如需强制收尾清理，运行 `.\Stop-Codex-ISP.cmd`。

---

## 常见问题

1. **首次启动提示无法连接 `127.0.0.1:17897`（AppContainer 回环拦截）**
   若系统拦截了 Store 应用访问本机回环，用**管理员 PowerShell**执行一次放行命令即可（`setup.ps1` 会自动打印准确包名）：
   ```powershell
   $pfn = (Get-AppxPackage -Name '*OpenAI.Codex*' | Select-Object -First 1).PackageFamilyName
   CheckNetIsolation LoopbackExempt -a -n="$pfn"
   ```
2. **提示 `Invoke-CommandInDesktopPackage` 未成功**
   先检查 Windows **设置 → 系统 → 开发者选项 → 开发人员模式** 是否已开启；开启后无需重启电脑，重新双击「Codex ISP」即可。
3. **如何验证流量确实走了静态 ISP 且没影响全局？**
   - 右键托盘 → **打开 Codex ISP 专属终端** → 运行 `curl.exe https://www.cloudflare.com/cdn-cgi/trace`，看到的 `ip=` 应是你的静态 ISP IP；
   - 在你平时的普通命令行或普通浏览器里直接访问同一地址，看到的应仍是你本机宽带出口 IP；
   - 右键托盘 → **查看代理日志 (`proxy.log`)**，可以看到 `chatgpt.com` / `api.openai.com` / `auth.openai.com` 等域名命中静态 ISP 节点。
4. **自建 Xray VLESS Reality 服务端兼容性**
   本工具内置校验 `Mihomo v1.19.34`，自建 Xray 服务端建议使用 `v26.6.27` 并关闭入站 `"sniffing": {"enabled": false}`。

---

## 安全与许可证

- 所有运行态凭据与日志仅保存在本机 `%LOCALAPPDATA%\CodexISP\` 下，切勿将你的真实 `config.json`、`profile.json` 或 `proxy.log` 上传至公开仓库或 Issue。
- 正常退出或检测到私有代理异常停止时，会自动删除包含凭据的临时运行文件 `%LOCALAPPDATA%\CodexISP\runtime\mihomo.runtime.json` 并移除 `%USERPROFILE%\.codex\.env` 中的托管代理块。
- 本项目自有脚本与文档使用 [MIT 许可证](LICENSE)；第三方组件声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
