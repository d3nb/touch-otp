# touch-otp

![TouchOTP](assets/icon.png)

[English](README.md) | [简体中文](README_CN.md)

**面向人类与 AI Agent 的 macOS Touch ID（Apple Secure Enclave）硬件级 TOTP 命令行工具。**

`touch-otp` 将成熟的开源基础组件（`age`、`age-plugin-se`、`oathtool`、`fzf` 与原生 Swift 悬浮搜索面板）组合成一个零框架依赖的本地 TOTP 工具，核心解决三个问题：

1. **每次取码强制硬件 Touch ID**：所有 TOTP 种子使用 Apple Silicon Secure Enclave 硬件密钥（`age-plugin-se`）加密存储。任何后台脚本或 AI Agent 都无法静默窃取种子，每一次生成 6 位动态码都必须经过你的指纹（或系统密码）物理确认。
2. **全局一键呼出、多词搜索与安全自动填入**：在任意浏览器或应用中按全局快捷键（如 `Cmd+Shift+F12`），即刻弹出 Spotlight 风格悬浮搜索面板，支持**当前网页 URL 自动推荐**、**空格多关键词搜索**（如 `git work`），并可选开启**空输入框自动填入**——光标已在空白单行 OTP 输入框内时，Touch ID 前后双重校验后自动 `Cmd+V` 填入（同时避开多行编辑器与聊天框，并保留剪贴板备份）。
3. **一份全量本地库，严格区分“本人”与“Agent”权限**：你可以把所有账号（`Personal`、`Work`、`Work-Org` 等）都放进本地加密库，供自己终端 `otp` 多词模糊搜索或全局快捷键一键调用；而 AI Agent 调用（`--agent` 或任何非 TTY 子进程）默认受 `~/.config/touch-otp/policy.json` **白名单策略**强约束（默认全拒绝 `[]`），白名单外的账号既不可见也不可取码。

---

## 为什么不用 macOS `login.keychain` 或纯文本脚本？

| 方案 | 每次取码强制 Touch ID | AI Agent Tag 白名单隔离 | 种子不进聊天记录 / `ps` | 终端模糊搜索 & 全局快捷键 |
| --- | :---: | :---: | :---: | :---: |
| `/usr/bin/security`（`login.keychain`） | 否（解锁后后台可静默读取） | 否 | 部分 | 需自行封装 |
| 明文文件 / 环境变量脚本 | 否 | 否 | 否 | 需自行封装 |
| 纯手机认证器 App | 需掏手机解锁并手动抄录 | 不适用 | 是 | 较慢 |
| **`touch-otp`（`age-plugin-se`）** | **是（Secure Enclave 硬件强制）** | **是（默认全拒绝 + Tag 白名单）** | **是（stdin 传参 + `umask 077`）** | **是（原生面板 + 空框自动填入 + `fzf`）** |

---

## 工作原理

```mermaid
flowchart LR
    Ente["认证器导出<br/>(Ente Auth / otpauth://)"] -->|touch-otp import| Vault["~/.config/touch-otp/vault.json.age<br/>Apple Secure Enclave 加密库"]
    Vault -->|零敏感信息索引| Index["~/.config/touch-otp/index.json<br/>alias / domains / tags / note"]
    Policy["~/.config/touch-otp/policy.json<br/>agent_allowed_tags（默认 []）"] --> Gate{"调用方鉴权"}

    Human["本人交互（终端 TTY / 快捷指令）"] --> Gate
    Agent["AI Agent（非 TTY / --agent）"] --> Gate

    Gate -->|"本人：全量库可见"| TouchID["Apple Secure Enclave<br/>弹出 Touch ID 确认"]
    Gate -->|"Agent：仅白名单 Tag 可见"| Suggest["touch-otp suggest --agent --json<br/>上下文匹配与歧义闸门"]
    Suggest -->|"ambiguous=false"| TouchID
    Suggest -->|"ambiguous=true"| AskUser["暂停并请用户选择 / 人工接管"]
    TouchID -->|"oathtool（stdin，不进 argv）"| Code["6 位动态验证码"]
```

---

## 快速上手（macOS / Apple Silicon）

### 方式一：直接让你的 AI Agent 帮你安装（推荐）

如果你正在使用 Antigravity、Claude Code、Codex 或 Cursor，直接把下面这段话发给 Agent 即可一键完成环境准备、Skill 注册与原生全局热键编译：

```text
请帮我从 https://github.com/d3nb/touch-otp 安装 touch-otp 到 ~/Tools/touch-otp：
1. 克隆仓库并执行 `./install.sh --with-deps --with-skill`。
2. 如 `~/.zshrc` 中尚无 `alias otp='touch-otp pick'`，帮我补上。
3. 询问我偏好的全局快捷键（例如 `ctrl+opt+o` 或 `cmd+shift+f12`），然后执行 `touch-otp hotkey install --key <所选快捷键>`（如希望浏览器空输入框自动填入，再引导我执行 `touch-otp hotkey setup-auto-paste`）。
4. 运行 `touch-otp status` 核验依赖，然后给出命令引导我自己在终端执行 `touch-otp init` 并导入 Ente Auth 导出文件。
安全边界：严禁读取我的明文导出文件或任何 TOTP 种子，未经我明确确认不得放宽 `agent_allowed_tags` 白名单。
```

> Agent 负责处理所有繁琐的依赖安装、软链、Skill 与热键守护进程配置；而涉及 TOTP 明文种子导入与 Agent 白名单授权的关键步骤始终由你本人在终端掌握，零明文泄露风险。

### 方式二：手动安装

#### 1. 安装

```bash
git clone https://github.com/d3nb/touch-otp.git
cd touch-otp
./install.sh --with-deps
```

> `./install.sh --with-deps` 会通过 Homebrew 安装 `age`、`age-plugin-se`、`oath-toolkit`、`jq`、`fzf`，并创建 `~/.local/bin/touch-otp` 软链接。如需同时安装 AI Agent Skill，追加 `--with-skill` 参数即可。

#### 2. 初始化 Secure Enclave 密钥与默认策略

```bash
touch-otp init
```

该命令会创建 `~/.config/touch-otp/`（权限 `0700`）、在 Apple Secure Enclave 中生成硬件绑定密钥 `se.key`（`0600`），并初始化 `policy.json` 为 `{"agent_allowed_tags": []}`（**默认禁止 AI Agent 访问任何条目**）。

#### 3. 导入或添加账号

**方式 A — 从 Ente Auth（或任意 `otpauth://` 清单）一键导入：**

```bash
# 导入全量库（自动保留 Ente Auth 的 Tag 与备注，并在导入后自动删除明文导出文件）
touch-otp import ~/Downloads/ente-auth-codes-plaintext-*.txt --delete-source

# 如已有自定义别名/备注，使用 --merge 增量合并
touch-otp import ~/Downloads/ente-auth-codes-plaintext-*.txt --merge --delete-source
```

**方式 B — 交互式单条录入：**

```bash
touch-otp add work-github
```

---

## 日常使用场景

### 1. 终端一键模糊搜索（`otp`）

在 `~/.zshrc` 中加入别名：

```zsh
alias otp='touch-otp pick'
```

在终端直接敲 `otp`（或 `otp git work`）：TUI 与悬浮搜索面板均支持**空格分隔的多关键词乱序精确过滤**（例如 `git work`、`org aws`、`bit 密码库`，同时检索别名、全部标签、平台、账号、域名与备注）；工具会自动识别当前活跃浏览器页面 URL / 当前仓库 Git Remote，将最匹配的条目带 `★` 置顶推荐，回车按 Touch ID 后直接把 6 位验证码写入剪贴板（`pbcopy`）。

### 2. 原生全系统全局快捷键与悬浮搜索面板（`touch-otp hotkey`）

一条命令编译并注册极轻量的 macOS 原生 `Carbon.RegisterEventHotKey` + Spotlight 风格悬浮搜索面板用户级 `LaunchAgent`，**不需要任何第三方常驻软件**；默认复制模式下**无需授予「辅助功能 / 输入监控」权限**，在浏览器、访达、终端及 Electron 应用（VS Code / Cursor / Antigravity / 钉钉等）中 100% 生效：

```bash
touch-otp hotkey install --key cmd+shift+f12   # 也可换成 --key ctrl+opt+o
touch-otp hotkey status

# 随时在线修改快捷键或开关自动填入（免重编译，不破坏辅助功能授权）
touch-otp hotkey set --key ctrl+opt+o
touch-otp hotkey set --no-auto-paste           # 或 --auto-paste
```

按下快捷键后，悬浮面板会自动检测当前最前面浏览器标签页 URL（授予辅助功能后直接通用支持所有 Chromium / WebKit / Firefox 内核浏览器；未授权时自动降级用 AppleScript 支持 Chrome / Arc / Safari / Brave / Edge / Chromium），默认高亮推荐匹配项，支持**空格多词实时过滤**，确认后弹出 Touch ID，自动复制验证码并弹出剩余有效秒数通知。

- **面板内置 GUI 设置入口（右下角 `⚙` 或 `⌘,`）**：在悬浮面板中点击右下角齿轮图标（或按 `⌘,`）即可弹出原生设置面板，直接**按键录制新快捷键**、开关空输入框自动填入、查看并一键打开辅助功能设置；所有修改实时写入 `~/.config/touch-otp/hotkey.json` 并热生效，无需重启或重新授权。
- **可选：空输入框自动填入（免再按 `Cmd+V`）**：执行 `touch-otp hotkey setup-auto-paste` 会一键打开「系统设置 → 隐私与安全性 → 辅助功能」并在访达中定位 `~/.config/touch-otp/TouchOTP.app`；把 `TouchOTP.app` 拖进辅助功能列表并打开开关后执行 `touch-otp hotkey restart` 即可生效。开启后，面板会在呼出前检测原焦点是否位于**空白且可编辑的单行文本输入框**（`AXTextField` / 密码框，避开多行编辑器与聊天框 `AXTextArea`），Touch ID 通过后二次核验原窗口与焦点仍为空输入框再自动执行 `Cmd+V` 填入（同时保留剪贴板备份）。未授权或安装时传入 `--no-auto-paste` 则无感退化为纯复制模式，绝不弹窗打扰。（注：升级重新编译 `TouchOTP.app` 后需在辅助功能里重新添加/勾选一次。）
- 随时可通过 `touch-otp hotkey uninstall` 一键卸载。

> 如偏好使用 macOS 快捷指令，也可在快捷指令中新建单条 **运行 Shell 脚本**（`/bin/zsh`）动作执行 `"$HOME/.local/bin/touch-otp" gui-pick`。

### 3. AI Agent 安全协作（Tag 白名单 + 歧义确认闸门）

默认情况下 AI Agent **看不到任何账号**。若希望授权 Agent 仅协助处理日常工作子账号的 MFA（同时将 `Personal` 与 `*-Org` 高危/代管主账号彻底隔离）：

```bash
touch-otp policy set-agent-tags Work
touch-otp list --agent   # 核验 Agent 可见范围
```

将本仓库中的 [skill/SKILL.md](skill/SKILL.md) 放入你的 Agent Skill 目录（例如 `~/.agents/skills/touch-otp/SKILL.md`）。Agent 在遇到 6 位 MFA 输入框时将严格遵循两步协议：

1. 先执行 `touch-otp suggest --agent --context "<当前 URL 或服务名>" --json`（仅读过滤后的无密索引，**不触发 Touch ID**）。
2. 仅当 `ambiguous: false` 且唯一高置信度命中时，提前告知你并执行 `touch-otp get --agent <alias> --wait`（弹出 **Touch ID** 由你本人决定是否放行）；一旦 `ambiguous: true`，立即暂停并列出候选请你选择或手动接管。

---

## 完善别名与上下文元数据

为常用条目补充清晰的 `alias`、`domains` 和 `note`，可大幅提升 `otp` 与 Agent 自动推荐准确度：

```bash
touch-otp meta github-alice \
  --rename work-github \
  --domains "github.com,gist.github.com" \
  --note "研发 GitHub 工作账号" \
  --tags "Work"
```

---

## 安全设计要点

- **硬件绑定防离线爆破**：`se.key` 绑定在本机 Apple Silicon Secure Enclave 芯片中，即便 `vault.json.age` 与 `se.key` 全部被拷贝到其他设备也无法解密。
- **种子永不落明文、永不进命令行参数**：全程 `umask 077`，配置目录 `0700`、密钥与库文件 `0600`；解密出的种子仅通过 stdin/管道喂给 `oathtool`，`ps` 进程列表中不可见。
- **非 TTY 自动策略锁定**：凡是 stdin 非交互式终端的调用（AI Agent 工具执行、后台脚本等）或设置 `TOUCH_OTP_AGENT_MODE=1`，均自动强制启用 `policy.json` 白名单，且拒绝 `--human` 绕过参数。
- **锁屏远程兜底（可选 `touch-otp remote`）**：仅当 Mac 物理锁屏导致 Secure Enclave 返回 `OSStatus -25308` 且系统确认 `CGSSessionScreenIsLocked=True` 时，经私有 Tailscale HTTPS + 推送通知（`bark` V2 一键直开 Safari 与 `delete=1` 撤回，另支持 `dingtalk` / `ntfy` / `webhook`）唤起手机 Safari **WebAuthn Face ID（`UV=required`）** 远程提交 4–8 位动态码，支持单飞防并发、取消/超时撤回通知、零云端 Seed、零聊天留痕；Touch ID 主动取消（`-128`）或手机点拒绝严格 Fail-Closed（退出码 `4`）。
- **索引与密钥分离**：`index.json` 仅包含 `issuer`、`account`、`domains`、`tags`、`note` 等无敏感信息字段，保证 `list` 和 `suggest` 毫秒级响应且无需触发解密。

---

## 运行自动化测试

测试套件会自动创建隔离的临时 `TOUCH_OTP_DIR` 和临时 `age-keygen` 密钥，不会触碰你的真实 `~/.config/touch-otp`：

```bash
./tests/test_touch_otp.sh
```

---

## 开源协议

[MIT](LICENSE)
