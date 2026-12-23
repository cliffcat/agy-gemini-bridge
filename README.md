# agy-gemini-bridge

简体中文 | [English](README.en.md)

Antigravity（agy）、Pi、Codex、Claude Code 等本地 MCP 客户端与 macOS Gemini 桌面端之间的零依赖 stdio MCP 协作桥。

**不是反向代理、不调 API：本项目是 macOS「辅助功能（Apple Accessibility）」自动化——模拟鼠标键盘操作 Gemini 桌面端界面。**

核心闭环：**主 Agent 写需求 → 派发给 Gemini 桌面端（任务模式）改代码并自行 `git commit`（禁 push）→ 返回带回执（含基线/最新 commit hash）→ 主 Agent 审查 worktree 的 `git log` / `git diff <基线>..HEAD` → 有问题则发回同一对话继续修改（`maxRounds` 默认 5、上限 50）**。

也支持普通对话（`chat`）、生图落盘（`image`）与 Gemini Notebook 提问（`notebook`）。

![Gemini 桌面端收到的协作任务与回执文件](assets/demo.png)

## 核心特性

- **零抢焦点**：通过 Swift 原生 `AXUIElement`（`src/gemini-ax.swift`）操作 Gemini 桌面端，全程 `stolen=false`；新建对话、模式与模型切换均采用 **AX 优先 + 后台快捷键（`⌘⇧O` / `⌘.` / `⌘⇧]` / `Esc`）兜底**，降低改版失效风险。
- **任务模式与挂载边界**：
  - `task` 模式自动切到任务模式（`chat-input-mode-assign`），在 Gemini 桌面端配置好的本地 MCP 连接器在任务模式下会自动挂载（无需额外挂载 MCP 所在文件夹）；回执根目录（默认 `<仓库>/receipts`，可被 `GEMINI_BRIDGE_RECEIPTS_DIR` 覆盖）由服务端自动并入 task 模式挂载集合（每任务写入 `<taskId>/r<n>.done.md`，只需该根目录预授权一次）。
  - 项目文件夹按任务多目录同步：支持 `workspace` + `workspaces` 数组（CLI 可重复 `--workspace` / `--folder`）；先打开文件夹 `AXMenu` 做全量预授权校验（缺任意一个即按 `Esc` 关闭并返回 `folder_not_authorized` 与 `missingFolders`，不动现有挂载），仅取消不在期望集合内的已选项并逐个补挂缺失项，兼容单芯片与多选折叠芯片（如 `<目录名> +2`）校验。固定 prompt 只保留精简机械约束：允许在已挂载仓库的 git worktree（含自选 `/tmp/...`）中修改并自行 `git commit`（禁 `git push`）、禁止直接修改原工作区、按任务书/方案执行（偏离需说明理由），回执记录基线/最新 commit hash 供 `git log`/`git diff` 复核；Gemini 自身记忆与项目 `AGENTS.md` 里的开发规则不在 prompt 重复。
- **同一对话续接与接管**：派单时捕获侧边栏 `sidebar.conversation.c_*` ID，修订时自动切回同一对话（`AXPress` 失败时回退 `AXRow.AXSelected` 并双重校验标题与聊天输入框）；长任务后续阶段可用 `gemini_dispatch(conversationId=...)` 复用同一对话（不新开；task 模式需传全量 `workspaces`，新 `taskId` 的轮次/预算独立计）；也支持直接传 `conversationId` + `workspace` 接管手动打开的已有对话。
- **零弹窗生图**：调用原生自定义 action `复制图片`（避开会弹保存窗的 `下载图片`），完整备份/恢复剪贴板，保存高清 PNG 到 `~/Downloads/agy-gemini-images/`。
- **按任务自动选模型**：`dispatch` 支持 `model: "auto" | "fast" | "deep" | "complex" | "keep"`（按菜单顺序映射 3 档，不写死代号）；`auto` 默认 task 做任务走第 1 档 `fast`（氦）提开发速度，方案/审查/调研/分析类走第 2 档 `deep`（Neon）。因 AX 树中第 3 档锁定图标无 `AXEnabled=false` 标记，**默认（Pro 及以下）硬封顶第 2 档 `deep`，绝不点击第 3 档**；仅显式设置 `GEMINI_BRIDGE_PLAN=ultra` 或 `GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL=1` 时放行。
- **防卡死、续租与并发隔离**：派单/修订/读界面均通过短互斥锁保护（崩溃死 pid 自动回收），`wait` 轮询期间释放锁并按 `conversationId` / `notebook` 校验切回各自会话再抓结果，避免多 Agent 并发串扰；单次等待切片默认上限 `150s`，可通过 `GEMINI_BRIDGE_MAX_WAIT_SEC` 适配短超时宿主（如 Pi 设为 `30`）。任务总预算由主 Agent 按任务规模显式传 `budgetSec`（参考 `SKILL.md`；不传则按模式中性兜底：`chat`/`image` 180s、`notebook` 240s、`task` 600s），超预算但仍活跃时自动续租并透传 `lease` / `nextWaitSec` / `suggestedAction`；`task` 模式检测到目标对话已空闲且宽限 `3s` 仍无回执时自动抓取最后回复兜底。
- **零外部依赖**：Node.js 原生 stdio JSON-RPC + Swift 原生 helper（`bin/build.sh` 自动编译）。

## MCP 工具

| 工具名 | 参数 | 说明 |
|---|---|---|
| `gemini_status` | 无 | 检查 Gemini 进程、AX 权限、忙/闲状态、模式、已挂项目文件夹芯片、侧边栏 `notebooks` 列表、锁状态与近期任务。 |
| `gemini_dispatch` | `task`, `mode?("task"\|"chat"\|"image"\|"notebook")`, `model?("auto"\|"fast"\|"deep"\|"complex"\|"keep")`, `workspace?`, `workspaces?`, `notebook?`, `conversationId?`, `taskId?`, `budgetSec?`, `waitSec?`, `maxRounds?(默认 5，上限 50)`, `receiptMaxChars?` | 四模式派发 + 按难度自动选模型（默认 `auto`，Pro 及以下封顶第 2 档）：`task`（支持多目录同步挂载 + worktree 隔离 prompt + 文件回执 + 自动总预算）；`chat`（普通对话+返回正文）；`image`（生图+无弹窗复制原图保存 PNG 到 `~/Downloads/agy-gemini-images/`）；`notebook`（切入指定笔记本基于来源提问+返回正文）。 |
| `gemini_wait` | `taskId`, `round?`, `waitSec?`, `receiptMaxChars?` | 单次切片轮询（受 `GEMINI_BRIDGE_MAX_WAIT_SEC` 约束），未完成返回 `pending` 与 `lease` 自动续租状态；`task` 轮询回执文件（空闲 `3s` 无回执兜底抓 `lastReply`）；`chat`/`notebook` 抓回复正文；`image` 自动保存 PNG 并返回 `images` 路径与尺寸。 |
| `gemini_revise` | `feedback`, `taskId?`, `conversationId?`, `workspace?`, `workspaces?`, `budgetSec?`, `maxRounds?(默认 5，上限 50)`, `waitSec?`, `receiptMaxChars?` | 切回同一对话发送审查意见，写下一轮回执；支持传 `taskId` 续接，或传 `conversationId` + `workspace`/`workspaces` 接管手动打开的已有对话并建档；达到 `maxRounds` 拒绝。 |

## 调用流程与逻辑

### 架构图

![agy-gemini-bridge 架构图：Local Agent → server.mjs → gemini-ax → Gemini 桌面端](assets/architecture.svg)

### 长任务闭环流程图

![长任务闭环流程图：dispatch → worktree/commit/回执 → 审查 → revise 或合入](assets/flow.svg)

**逻辑要点**

- **请求-响应，非推送**：Gemini 不会主动唤醒主 Agent；`dispatch`/`revise` 只负责拼 prompt 并点发送，结果靠 `gemini_wait` 轮询回执文件（`chat`/`notebook` 抓回复正文，`image` 抓图片卡片并由 server 复制保存 PNG）。
- **状态全落盘**：`state/tasks/<taskId>.json` 记录 `round`、`maxRounds`、`conversationId`、`workspaces`、`lease`（每轮 `receiptPath` 在 `history[]` 里）；中断或上下文压缩后可按 `taskId` 续等，不会重发。
- **短锁 + 并发隔离**：`state/.bridge.lock` 只在操作界面的瞬间持有（崩死 pid 自动回收）；`wait` 阶段释放锁，读取前按 `conversationId` / `notebook` 切回各自会话再校验，避免多 Agent 串读。
- **忙闲判定**：停止按钮存在且最后一条 AI 回复未出现完成标志（操作栏 / 回执卡 / 已停止提示）才算忙；UI 卡住残留停止按钮时按空闲处理并记 `busy_override`。
- **预算与续租**：`budgetSec` 到期但 Gemini 仍活跃时自动续租（最多 6 次），`wait` 每次切片受 `GEMINI_BRIDGE_MAX_WAIT_SEC` 钳制；`task` 模式空闲 3s 仍无回执则返回 `no_receipt` + `lastReply` 兜底。
- **修订轮次**：`gemini_revise` 切回同一 `conversationId` 发反馈，每轮写一份新回执；达 `maxRounds`（默认 5、上限 50）拒绝。

## 安装与多 Agent 接入

```bash
git clone https://github.com/cliffcat/agy-gemini-bridge.git
cd agy-gemini-bridge
```

### 前置依赖

- macOS（需在「系统设置 → 隐私与安全性 → 辅助功能」授权拉起 MCP 的宿主应用）
- **Xcode Command Line Tools**（提供 `swiftc`：`xcode-select --install`）
- **Node.js 18+**（使用内置 `node:test` 与原生 ESM）
- 已安装并登录 macOS 版 **Gemini.app**

### 1. 构建 helper 与自测

```bash
./bin/build.sh
node --test test/server.test.mjs
```

> 启动器 `bin/agy-gemini-mcp` 会在 `.build/gemini-ax` 缺失或源码更新时（且未设置 `GEMINI_BRIDGE_AX_BIN`）自动调用 `bin/build.sh` 加锁原子重编，日志走 `stderr` 不污染 stdio。

### 2. 注册到各 Agent（可选安装 Skill）

统一命令路径（替换为你的实际克隆路径）：

```bash
CMD=/path/to/agy-gemini-bridge/bin/agy-gemini-mcp
```

| Agent | 配置文件 / 命令 |
|---|---|
| **Antigravity (`agy`)** | 编辑 `~/.gemini/config/mcp_config.json`（见下 JSON） |
| **Pi** | `pi mcp add gemini-bridge -- "$CMD"` |
| **Codex** | `codex mcp add gemini-bridge -- "$CMD"` |
| **Claude Code** | `claude mcp add gemini-bridge "$CMD"` |

`agy` / 通用 stdio MCP 客户端 JSON 片段：

```json
{
  "mcpServers": {
    "agy-gemini-bridge": {
      "command": "/path/to/agy-gemini-bridge/bin/agy-gemini-mcp",
      "args": []
    }
  }
}
```

可选：安装配套 Skill（让 Agent 遇到「派给 Gemini 改代码并审查」时自动走标准闭环）：

```bash
mkdir -p ~/.agents/skills && ln -s /path/to/agy-gemini-bridge/skills/gemini-bridge ~/.agents/skills/gemini-bridge
```

### 3. 方向说明：不要填进 Gemini 桌面端弹窗

| 工具 | 方向 | 装在哪里 |
|---|---|---|
| `agy-gemini-bridge`（本仓库） | **Agent → Gemini**（派单/生图/Notebook） | `agy` / `pi` / `codex` / `claude` 的 MCP 配置 |
| 本地 MCP Hub（如 [gemini-local-master-hub](https://github.com/441777523/gemini-local-master-hub)） | **Gemini → 本机**：给 Gemini 桌面端装上手和脚 —— 能调本机工具读写文件、跑终端、用 `dispatch_agent` 派 CLI Agent，让 Gemini 直接在本地做开发任务 | Gemini 桌面端「本地 MCP」连接器弹窗 |

- 想让 Gemini 亲手做开发任务（改文件、跑命令、派子 Agent）就装它：在 Gemini 桌面端配置本地 MCP Hub 后，Gemini 用 `dispatch_agent` 派单、配合 `wait_task` 拿结果。
- 防递归套娃：给子 Agent 派任务时注明在本地完成，不要反向再调 `gemini-bridge`（即使误调也会被 `state/.bridge.lock` 拦截并返回 `bridge_busy`）。

### 4. CLI 直接调用

```bash
./bin/agy-gemini-mcp --status
./bin/agy-gemini-mcp --dispatch --workspace /abs/path/to/repo --task "实现 X" --wait 120
./bin/agy-gemini-mcp --dispatch --mode chat --task "用一句话解释 X" --wait 60
./bin/agy-gemini-mcp --dispatch --mode image --task "生成一张极简蓝色圆形图标" --wait 120
./bin/agy-gemini-mcp --dispatch --mode notebook --notebook "你的笔记本名称" --task "总结核心主题" --wait 90
./bin/agy-gemini-mcp --wait --task-id <taskId> --wait 120
./bin/agy-gemini-mcp --revise --task-id <taskId> --feedback "审查意见..." --wait 120
# 接管手动打开的 Gemini 对话（conversationId 可从 --status 的 topConversations 获取）
./bin/agy-gemini-mcp --revise --conversation-id c_0123456789abcdef --workspace /abs/path/to/repo --feedback "继续修改..." --wait 120
```

## 环境变量与日志

| 环境变量 | 默认值 | 用途 |
|---|---|---|
| `GEMINI_BRIDGE_MAX_WAIT_SEC` | `150` | 单次 `waitSec` 切片上限（范围 `5..600`）；短超时宿主（如 Pi ~50s）建议设为 `30` |
| `GEMINI_BRIDGE_CONNECTOR` | 空（提示词使用泛化描述） | 可选：指定 Gemini 端已挂载的本地 MCP 连接器名称（写入回执提示词） |
| `GEMINI_BRIDGE_PLAN` | 空（视为 Pro 及以下） | 设为 `ultra` 时允许选择模型菜单第 3 档（默认禁选，自动降级为第 2 档） |
| `GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL` | `0` | 设为 `1`/`true` 同样允许选择第 3 档模型 |
| `GEMINI_BRIDGE_IMAGES_DIR` | `~/Downloads/agy-gemini-images` | `image` 模式 PNG 保存目录 |
| `GEMINI_BRIDGE_RECEIPTS_DIR` | `<repo>/receipts` | `task` 模式回执根目录（每任务子目录 `<taskId>/r<n>.done.md`） |
| `GEMINI_BRIDGE_STATE_DIR` | `<repo>/state` | 任务状态 JSON、prompt、互斥锁 `.bridge.lock` 与日志 `bridge.log` |
| `GEMINI_BRIDGE_AX_BIN` | `<repo>/.build/gemini-ax` | Swift AX helper 路径 |

排查问题优先看：`<stateDir>/bridge.log`（每条日志统一 `[gemini-bridge][t=<taskId>][r=<round>]`，时间东八区 `+08:00`）。

## 边界与注意事项

- **多 Agent 并发与隔离校验**：Gemini 只有一个窗口，可同时挂给多家 Agent。`dispatch` / `revise` 仅在操作窗口瞬间持锁（若当前激活窗口正在生成，后发请求仍会被 `gemini_busy` 拦下以防打断）；`wait` 阶段释放锁，允许先发后等，并在读取回复/保存图片前持短锁校验/切回各自 `conversationId` 或 `notebook`，防止抓错结果或误判 `no_receipt`。
- **TCC 权限按宿主算**：哪个客户端拉起 `gemini-ax`，系统会检查对应宿主（终端/IDE）的「辅助功能」授权。
- **超时适配与续租**：单次 `waitSec` 受 `GEMINI_BRIDGE_MAX_WAIT_SEC` 约束（默认 `150s`，短超时宿主如 Pi 可在 MCP 配置 `env` 中设为 `30`）；总预算 `budgetSec` 建议由主 Agent 按任务规模显式传入（默认中性兜底 `chat`/`image` 180s、`notebook` 240s、`task` 600s），仍活跃时自动续租（最多 `6` 次），达上限则返回 `suggestedAction: "inspect_window_or_abort"`。
- **轮询非推送**：MCP 为请求-响应模式，Gemini 不会主动唤醒主 Agent。
- **手动授权边界**：新项目目录首次须手动通过 Gemini 任务模式「文件夹 → 添加新文件夹…」授权一次；任何运行期确认/授权弹窗脚本绝不自动点击。
- **忙/闲判定（卡住兑底）**：以停止按钮 + 内容区最后一条 AI 回复是否为完成态判定；Gemini 偶发回复已完成（已出现点赞/复制操作栏、回执卡片或「已停止」标记）但停止按钮/侧边栏转圈不消失，此时按空闲处理（`status` 返回 `busy:false` 且 `busyButtonStuck:true`，日志记 `busy_override`），不再把卡住当仍在生成。
- **项目文件夹校验**：`task` 模式支持多目录挂载（`workspace` + `workspaces` 或重复 `--folder`），先打开 `AXMenu` 做全量授权校验（缺任意目录直接按 `Esc` 退出不动现有芯片），再只移除多余已选项、逐个补挂并核验（支持单芯片与 `<目录名> +N` 折叠芯片；若菜单不支持取消勾选则自动回退清空重挂）。
- **侧边栏可见范围**：`gemini_status` 返回前 30 条对话、前 40 个笔记本；`gemini_revise` 检索前 80 条对话（不支持 `notebook` 模式），`notebook` 检索前 40 个笔记本；被删除或沉底太深会返回 `*_not_found`。
- **并发与等待边界**：`task` 模式优先轮询独立回执文件，即使窗口被切走也能正常收件；UI 模式（`chat`/`image`/`notebook`）若目标对话窗口被其他任务占用且对方正在生成，会安全跳过等待对方空闲后再切回核对。

## 常见错误码

| 错误码 | 含义 | 处理 |
|---|---|---|
| `ax_not_trusted` | 未授辅助功能权限 | 系统设置 → 隐私与安全性 → 辅助功能 授权对应宿主 |
| `ax_bin_missing` | 未找到 `.build/gemini-ax` | 执行 `./bin/build.sh` 或检查 `GEMINI_BRIDGE_AX_BIN` |
| `gemini_not_running` / `no_window` | Gemini 未启动或无窗口 | 启动 Gemini.app 并打开主窗口 |
| `gemini_busy` / `bridge_busy` | Gemini 正在生成或锁被活进程占用 | 等待完成后重试 |
| `folder_not_authorized` | 项目文件夹不在 Gemini 预授权列表 | 在任务模式「文件夹 → 添加新文件夹…」手动授权一次 |
| `remove_chip_failed` / `folder_chip_missing` | 移除旧芯片或确认目标芯片失败 | 检查 Gemini 输入区状态后重试 |
| `new_chat_failed` / `task_mode_failed` / `chat_mode_failed` | 新对话或模式切换失败（AX 与快捷键均未校验通过） | 检查 Gemini 前台窗口状态或更新版本适配 |
| `conversation_not_found` / `conversation_select_failed` | 侧边栏找不到原对话或切换后未校验通过 | 检查对话是否被删除、沉底、空标题或停留在非对话页 |
| `invalid_args` / `invalid_workspace` / `invalid_task_id` / `invalid_conversation_id` | 参数缺失或格式/路径非法 | 按 schema 校验绝对路径与 `[a-zA-Z0-9_-]` 格式 |
| `task_exists` / `task_not_found` / `missing_conversation_id` | taskId 冲突、不存在或缺少对话 ID | 更换 taskId、确认历史任务或改用接管参数 |
| `unsupported_mode` | `notebook` 模式调用了 `gemini_revise` | 改用 `gemini_dispatch(mode='notebook', notebook=...)` |
| `notebook_not_found` / `notebook_open_failed` | 侧边栏找不到指定笔记本或打开校验失败 | 查 `gemini_status.gemini.notebooks` 确认 ID/标题 |
| `input_not_found` / `input_write_failed` / `send_failed` | 未找到聊天输入框、写入校验失败或无发送按钮 | 检查当前页面与 Gemini 版本适配 |
| `max_rounds_reached` | 已达最大修订轮次（默认 5，上限 50） | 人工介入或新建任务 |
| `no_receipt` / `image_save_failed` / `receipt_read_error` | 无回执兜底、复制保存 PNG 失败或回执文件非法 | 查看 `lastReply` / `errors` 诊断字段 |
| `cancelled` / `ax_timeout` / `ax_output_overflow` | 请求取消、helper 超时或输出超 16MB | 检查 Gemini 是否卡死或弹窗阻塞 |

## 目录结构

- `src/gemini-ax.swift`：Swift 原生 `AXUIElement` helper（单 JSON 输出，诊断日志走 stderr）
- `src/server.mjs`：Node.js 零依赖 stdio MCP 服务与 CLI 入口
- `bin/build.sh`：编译 `.build/gemini-ax`
- `bin/agy-gemini-mcp`：绝对路径启动器（补齐精简 PATH 与增量重编）
- `test/server.test.mjs`：`node:test` 单测与 MCP JSON-RPC 协议测试
- `docs/spike-结论.md`：前期可行性验证（spike）与后台快捷键实测记录
- `skills/gemini-bridge/SKILL.md`：配套使用 Skill（固化 worktree → 派单 → `git log`/`git diff` 审查 → 修订闭环）
- `spike/`：前期验证脚本（保留作对照）

## 实测记录（Gemini.app 1.159.4.1815，macOS）

- 单测与协议测试：`node --test test/server.test.mjs` → **21/21 pass**
- MCP 注册验收：stdio 连接返回 4 个工具（`gemini_status` / `gemini_dispatch` / `gemini_wait` / `gemini_revise`）
- 后台快捷键：`CGEvent.postToPid` 实测 `Esc`、`⌘⇧O`、`⌘.`（任务 ↔ 对话双向切换）全部有效且零抢焦点
- `task` 模式：`AXMenu` 精确选中目标预授权目录，捕获 `conversationId`，r1（24s）+ 切离后经 `AXRow.AXSelected` 切回 r2（19s）均收到回执，`stolen=false`
- `revise` 接管模式：从非对话页（连接器设置页）识别无输入框并强制切回目标对话，20s 收到回执，`stolen=false`
- `chat` 模式：6s 返回回复正文，`stolen=false`
- `image` 模式：无弹窗调用 `复制图片` 保存 2048×2048 PNG，`stolen=false`
- `notebook` 模式：切入多来源笔记本，18s 返回摘要正文，`stolen=false`

## 后续规划

- **Windows 支持**：保持上层 `src/server.mjs` 与 4 个 MCP 工具协议不变，新增 Windows UIA helper 后端（按 `process.platform` 分发）；与 macOS 对齐 `status` / `dispatch` / `wait` / `revise` 契约，并视 Windows 版 Gemini 桌面端能力自动适配 `task` 或回退 `chat` 模式。

## License

[MIT](LICENSE)
