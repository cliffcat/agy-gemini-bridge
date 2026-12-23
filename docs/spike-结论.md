# Gemini 桌面端本地协作桥 — 可行性验证（Spike）结论

验证日期：2026-12-21（`Asia/Shanghai`, `+0800`）  
目标版本：`Gemini.app 1.159.4.1815`（`com.google.GeminiMacOS`，签名权限 `app-sandbox=false`）  
测试仓库：`<repo>/agy-gemini-bridge`

## 一、总体结论

**完全可行。** 在 macOS 上可以通过辅助功能（`AXUIElement`）**全程不抢占焦点**地完成：空闲检测 → 发起新对话 → 切换任务模式 → 确认/选择预授权文件夹 → 写入提示词并提交 → 轮询忙/闲状态 → 读取回执文件。端到端实测耗时 **13 秒**，所有步骤 `stolen=false`。

最关键的机制发现是：**只有「任务模式」（`chat-input-mode-assign`）才会挂载已配置的本地 MCP 连接器**；普通对话模式（「问问 Gemini」）不挂载本地 MCP 连接器，也没有自带文件写入工具。

## 二、分项验证结果与证据

| 验证项 | 结果 | 实测证据 |
|---|---|---|
| 定位输入框 | **成功** | 普通模式：`[w0.0.0.2.0.0]` `AXTextArea` `desc="问问 Gemini"`；任务模式（新对话）：`[w0.0.0.2.0.1.0]` `AXTextArea` `desc="分配任务"`；任务模式（已有对话）：`desc="接下来做什么？"`。三者均为 `setVal=true setSel=true`。 |
| 发起新对话 | **成功** | `AXPress` `[w0.0.0.0.4]` `AXButton` `desc="发起新对话"` 返回 `err=success(0)`，窗口标题变为 `"Gemini - 新对话"`，无需发送 `⌘⇧O`。 |
| 切换任务模式 | **成功** | 分段控件 `AXGroup` `id="chat-input-mode-toggle"` 下的 `AXButton` `desc="任务"` `id="chat-input-mode-assign"` 直接 `AXPress` 返回 `err=success(0)`，输入框变为 `desc="分配任务"`，出现「文件夹」按钮，无需发送 `⌘.`。 |
| 后台按键（`postToPid`） | **成功（全部实测）** | `CGEvent.postToPid(pid)` 全程不抢焦点（前台保持原应用）：`Esc`（53）成功关闭文件夹菜单；`⌘⇧O`（31）从历史对话成功开出 `"Gemini - 新对话"`（`"问问 Gemini"`）；`⌘.`（47）第 1 次切入任务模式（`"分配任务"`、`hasFolder=true`），第 2 次切回普通对话（`"问问 Gemini"`、`hasFolder=false`）；`⌘⇧]`（30）循环切模型且 Pro 账号自动跳过带锁第 3 档（第 1 档 ↔ 第 2 档）。正式代码保持「AX 优先 + 快捷键兜底」。 |
| 文件夹菜单结构与选择守卫 | **成功（菜单打开 + 缺项拦截 + 精确选中）** | `AXPress`「文件夹」按钮（`w0.0.0.2.0.3`）返回 `cannotComplete(-25204)`，但原生 `AXMenu`（`w0.0.0.2.0.8`）实际已弹出。含搜索框 `ph="搜索文件夹"`、已授权 `AXMenuItem` 列表（`actions=[AXPress]`，`title`=目录名，`val`=`~/` 或绝对路径）及底部 `title="添加新文件夹…"` `id="performAction"`（绝不点击）。目标不在列表时按 `Esc` 关闭菜单并退出码 8；手动授权一次后，后续派单可识别已挂载芯片或从下拉菜单 `AXPress` 精确选中。 |
| 不抢占前台焦点 | **成功** | 所有步骤均记录 `focus_before == focus_after` 且 `stolen=false`。 |
| 忙/闲状态检测 | **成功** | 发送后出现 `[w0.0.0.2.6]` `AXButton` `desc="停止回答"` `id="stop_button"`；空闲时为 `id="mic_button"` `desc="使用麦克风 (⌘D)"`。需排除 `tab_stop_model_selector`（其 id 含 `stop` 子串，曾误判一次，已修复）。 |
| 写入与发送 | **成功** | `kAXValueAttribute` 写入后读回校验通过；写入后出现 `id="send_button"` `desc="提交"`，`AXPress` 返回 `err=success(0)`，输入框随即清空（`readback_after_len=0`）。 |
| 回执文件 | **成功** | 耗时 **13s** 收到 `receipts/ask_gemini_<taskId>.done.md`，内容：`OK <taskId>`（正式版 `src/server.mjs` 已改为带轮次的 `.r<round>.done.md`）。 |

## 三、首轮普通对话失败经过

首轮仅点击「发起新对话」后直接发送提示词，未切换任务模式。Gemini 约 25s 后回复结束，未生成回执。回复明确指出当前对话环境中没有挂载本地 MCP 连接器，也没有可用的文件写入工具。

## 四、任务模式与本地 MCP 连接器（关键发现）

第二轮在任务模式下（关联目标项目文件夹），Gemini 确认：
- 可以使用自带的文件写入工具 `client:write_to_file` 写入关联目录；
- 当前对话环境中已挂载本地 MCP 连接器（以延迟加载工具 `custom_local_mcp__<connector>-<hash>:*` 的形式存在，包含 `write_file` 等工具，需按需展开后调用）。

**这意味着**：
- 在 Gemini 桌面端配置好的本地 MCP 连接器在**任务模式下自动挂载**，**不需要额外挂载 MCP 所在文件夹**。
- **项目文件夹仍需按任务挂载**：使用 Gemini 自带文件能力（`client:write_to_file` 等，带 24h 文件备份）时，仍要在任务模式下关联对应项目文件夹。首次通过「添加新文件夹…」手动授权一次后，会长期留在下拉列表中，后续派单可由脚本从 `AXMenu` 精确匹配选中（或沿用新对话保留的上一轮芯片）。

## 五、后续 MCP 工具设计（已落地至 `src/`）

| 工具名 | 参数 | 职责 |
|---|---|---|
| `gemini_status` | 无 | 检查 Gemini 进程、AX 权限、当前忙/闲状态（`stop_button` / `mic_button`）、模式、已挂文件夹芯片及侧边栏 `notebooks` 列表。 |
| `gemini_dispatch` | `task`, `mode`, `workspace?`, `notebook?`, `taskId?`, `waitSec?` | 支持 `task` / `chat` / `image` / `notebook` 四模式无抢焦点派单并记录 `sidebar.conversation.c_*` ID。 |
| `gemini_wait` | `taskId`, `round?`, `waitSec≤150` | `task` 轮询回执文件（空闲兜底抓回复）；`chat`/`notebook` 抓取回复正文；`image` 无弹窗保存 PNG。 |
| `gemini_revise` | `feedback`, `taskId?`, `conversationId?`, `workspace?` | 通过 `sidebar.conversation.c_*` ID 切回同一对话（支持接管已有对话），默认最多 **5 轮**。 |

安全与稳定性约束：
- **不点任何授权/确认弹窗**（含「添加新文件夹…」和任务执行批准框）。
- 启用项目文件夹挂载时，只允许从预授权 `AXMenu` 中精确匹配完整路径；不存在直接返回错误并发 `Esc` 关闭菜单。
- 所有状态变更与失败分支带定位上下文（元素路径、`AXError`、焦点前后 bundle id）。
- 另注：窗口右上角工具栏曾观测到 `id="codeModeSwitcherButton"` `desc="Antigravity"`，本次未点击或调研。
