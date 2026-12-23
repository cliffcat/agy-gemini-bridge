# AGENTS.md — agy-gemini-bridge

## 项目定位
macOS 本地 MCP 桥（Node 零依赖 stdio JSON-RPC + Swift `AXUIElement` helper），把本地 Agent 的任务派给 Gemini 桌面端。**不是反向代理、不调 API**，是 Apple 辅助功能自动化，全程不抢焦点。

## 构建与验证
- 改 `src/gemini-ax.swift` → 必跑 `./bin/build.sh`（产物 `.build/gemini-ax`，gitignore）；只改源码不编译 = 没改。
- 改 `src/server.mjs` / prompt / 测试 → `node --check src/server.mjs` + `node --test test/server.test.mjs` 全绿。
- prompt / schema / 回执路径 / CLI 参数等对外契约改动，同批同步：源码 + `skills/gemini-bridge/SKILL.md` + `README.md` + `README.en.md` + `test/server.test.mjs` 断言。
- 汇报里说「验过了」必须能指到具体构建：`.build/gemini-ax` mtime 晚于源码，或写明实机跑的 taskId / 进程 pid。

## 红线
- 公开仓（MIT）只推**单一快照 commit**（当前树 `commit-tree` 无父提交 + force push），本地开发历史留在本地分支。
- `.learnings/` 绝不进公开仓（已 `.gitignore`）；跳过 pre-commit 沉淀闸时在提交说明写明原因（本地已记 `.learnings/`）。
- 不 `git push` / 不发公开快照，除非公子明确要求发布。
- 不把本机路径、个人邮箱、真实对话 ID、凭据写进仓库（文档示例用占位符）。
- 删除文件挪废纸篓（`mv ~/.Trash/`），不直接 `rm`。

## 流程与协作
- 改流程/规则 → 先改本文件（AGENTS.md），再同步 `SKILL.md` 与固定 prompt；「这次做了什么」写 README / docs / `.learnings/`。
- 审查与验收只报问题 + 证据（文件:行号 / 命令输出），不顺手改代码、不给修法方案；发现的问题由发起方直接修完。
- 进 `main` 前 ≥2 个不同角色只读对抗审查；发版/打包前 ≥3 个不同角色；审查对象是本批全部 diff；审查后直接修，修完再交。
- 长任务复用同一 Gemini 对话（`gemini_revise` 或 `gemini_dispatch(conversationId=...)`）；主 Agent 审查反馈只给问题描述不给建议。
- 模型默认 `model=auto`：task 做任务走第 1 档 `fast`（氦，提开发速度）；方案/审查/调研/分析类走第 2 档 `deep`（Neon）；第 3 档仅 Ultra 开关放行。
- 给 Gemini 的固定 prompt 保持精简：只留机械约束（worktree 边界、commit 允许但禁 push、回执协议），不重复 Gemini 记忆/项目 AGENTS.md 已有的通用开发规则。

## 文档约定
- 中英 README 同步（新增/改动特性、参数表、错误码、实测记录）。
- 调用流程与逻辑在 README「调用流程与逻辑 / Call flow and logic」一节维护（架构链 + mermaid 时序图 + 逻辑要点），机制变了同批更新。
- Gemini 侧测试记录（`test/server.test.mjs` 数量）在 README「实测记录」同步。
