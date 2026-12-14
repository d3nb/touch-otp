# 改后校验命令

**任何文件编辑完成后必须立即运行对应校验命令**，不能留到提交前再补。有告警或报错时直接修复，不要用注释屏蔽规则。

## 校验矩阵

| 文件类型 | 必跑命令 | 说明 |
| --- | --- | --- |
| `.md` | `npx --yes markdownlint-cli2 <path>` | 规则见 [`markdown.md`](markdown.md)，配置在根目录 `.markdownlint.json` 与 `.markdownlint-cli2.jsonc` |
| Shell 脚本（`bin/touch-otp`、`*.sh`） | `bash -n <path>` | 若本机已安装 `shellcheck`，同步运行 `shellcheck -x <path>` |
| CLI 行为 / 安全策略变更 | `./tests/test_touch_otp.sh` | 隔离临时库回归测试，覆盖加密、Tag 白名单、非 TTY 防绕过与歧义判定 |

## 常用全量校验命令

```bash
# 全仓 Markdown 校验
npx --yes markdownlint-cli2 "**/*.md"

# 全仓 Shell 语法与回归测试
bash -n bin/touch-otp install.sh tests/test_touch_otp.sh
./tests/test_touch_otp.sh
```

## 跳过条件

仅当本次改动完全不触及对应类型文件时才可跳过；改了一行 `.md` 也必须跑 `markdownlint-cli2`，改了一行 Shell 也必须跑语法检查。
