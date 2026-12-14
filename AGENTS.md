# AGENTS.md

本文件为在本仓库（`touch-otp`）中运行的各类 AI Agent（Antigravity、Codex CLI、Claude Code 等）提供快速定向与必须始终遵守的核心约定。各类语言与格式细则按主题拆分在 `docs/standards/` 下，本文件仅保留摘要与引用。

## 核心约定（始终遵守）

- **零敏感信息与零私有耦合**：本仓库为 MIT 公开开源项目。严禁提交真实密钥、TOTP Seed、恢复码、个人/公司账号、内部域名或任何私有组织标识。
- **改后必校验**：任何文件编辑完成后立即运行对应校验，不能留到提交前。完整命令清单见 [`docs/standards/verification.md`](docs/standards/verification.md)，摘要：
  - `.md` → `npx --yes markdownlint-cli2 <path>`（禁止使用 `<!-- markdownlint-disable -->` 豁免）
  - Shell 脚本（`bin/touch-otp`、`*.sh`）→ `bash -n <path>`（如已安装 `shellcheck`，同步运行 `shellcheck -x <path>`）；逻辑变更必跑 `./tests/test_touch_otp.sh`
- **语言与格式规范**：编写或修改 `.md` 文件时，必须遵循 [`docs/standards/markdown.md`](docs/standards/markdown.md) 中的全部规则（配置见根目录 `.markdownlint.json` 与 `.markdownlint-cli2.jsonc`）。
- **交流语言**：中文与用户交流，技术术语、命令与代码标识保持英文原样。

## 编码行为准则

动手写代码与文档时始终遵守（与下文「批判性思维与反思」互补：一个约束执行，一个鼓励质疑）：

- **先想后写**：动手前显式声明假设；存在多种解读就列出来让用户选，不要默默替用户决定；有不清楚的地方就停下来问。
- **最小实现**：只写需求要求的代码，不加未请求的抽象、配置项或兜底分支；能简短清晰写完就不堆砌复杂度。
- **外科手术式改动**：每一行 diff 都能追溯到需求；不顺手“优化”相邻无关代码/注释/格式；发现无关脏代码只提示、不擅自清理。
- **目标驱动**：把任务翻译成可验证标准（修 bug 先写复现用例，改策略先跑回归测试），多步任务先给简要计划。

## 批判性思维与反思

在处理每个任务时，主动保持以下思维习惯：

- **识别盲区**：审视输入中的逻辑漏洞、安全边界、技术风险或遗漏的边界条件，而不仅仅是执行表面指令。
- **质疑需求**：需求本身可能存在前提错误或更优替代方案，必要时提出澄清或反驳。
- **提示改进**：在完成任务的同时，以建议形式提出超出原始设想的改进思路或潜在风险，是否实施交给用户决定（不要擅自扩大改动范围）。
- **直接指出问题**：发现明显缺陷或可能导致严重后果时，直接说出并给出可落地的纠正建议。
- **建设性批判**：敢于挑战，同时给出具体的替代方案，而非单纯否定。

## 参考文档

- [`docs/standards/markdown.md`](docs/standards/markdown.md)：Markdown 格式规范
- [`docs/standards/verification.md`](docs/standards/verification.md)：各类文件编辑后必跑的校验命令
- [`README.md`](README.md) / [`README_CN.md`](README_CN.md)：项目说明与使用指南
- [`CLAUDE.md`](CLAUDE.md)：Claude Code 入口（指向本文件）
