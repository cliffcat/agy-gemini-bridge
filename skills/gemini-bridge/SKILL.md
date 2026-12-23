---
name: gemini-bridge
description: >-
  通过 gemini-bridge（agy-gemini-bridge）MCP 把开发任务、问答、生图或笔记本提问无抢焦点地派发给 macOS Gemini 桌面端，形成「建 worktree → 派单 → 回执 → git log/diff 审查 → 同一对话修订（maxRounds 默认 5、上限 50）」闭环。用户说「派给 Gemini」「让 Gemini 写或改代码」「让 Gemini 生图」「查 Gemini 笔记本」「接管 Gemini 对话」时使用。
---

# Gemini 桌面端协作闭环

用 `gemini_status`、`gemini_dispatch`、`gemini_wait`、`gemini_revise` 四个 MCP 工具调度本机 macOS Gemini 桌面端。Gemini 只有一个窗口，且工具调用不抢占前台焦点，按下面流程推进可以避免踩乱对话或漏掉审查。

## 一、先选模式

| 用户意图 | `mode` | 必填参数 | 产出位置 |
|---|---|---|---|
| 写代码、改文件、补测试、重构 | `task`（默认） | `task`, `workspace`（或 `workspaces`） | 目标目录/worktree 改动 + `receipts/<taskId>/r<n>.done.md` |
| 查资料、写方案、纯问答 | `chat` | `task` | `reply`（直接返回界面正文） |
| 生成图片 | `image` | `task` | `images`（PNG 保存至 `~/Downloads/agy-gemini-images/`） |
| 基于 Gemini Notebook 来源提问 | `notebook` | `task`, `notebook` | `reply`（先从 `gemini_status.gemini.notebooks` 查 ID/标题） |

## 二、标准开发闭环（`task` 模式）

> **长任务进度落盘**：把当前 taskId、方案/任务书路径、当前阶段、已验收项与下一步写进工作区外的进度文件（位置自定）——主 Agent 自身的上下文会自动压缩，压缩或中断后从文件恢复，不靠对话记忆。
>
> **默认无人值守**：用户一次交下目标后，主 Agent 自己跑完整个闭环——审/定方案 → 批准开工 → 派单 → 续等 → 验收 → 打回修订 → 合入 main 与清理 worktree → 下一阶段，直到全部完成，**不逐步请示用户**。只在以下情况停下通知用户：① 缺目录授权 / 辅助功能授权 / 需要 `git push` 或公开发布；② 运行期确认弹窗需人工点；③ 达 `maxRounds` 或 `inspect_window_or_abort`（续租/预算耗尽且无活跃信号）；④ 需求歧义或方案方向要变。

1. **先查状态**：调用 `gemini_status`。确认 `axTrusted=true`、`geminiRunning=true`、`busy=false` 且 `lock.locked=false`。若忙或被锁，自动稍后重试/续等（无人值守不要停），不要强行重发。
2. **隔离工作区**：`workspace` 传**项目根目录**（须已在 Gemini 里授权过；它要建同级 worktree 时需要父目录也已授权）。**回执目录**：`task` 模式把回执写到 `gemini_status.paths.receiptsDir/<taskId>/r<n>.done.md`（根目录默认 `<仓库>/receipts`，可被 `GEMINI_BRIDGE_RECEIPTS_DIR` 覆盖；服务端自动建 `<taskId>/` 子目录）。**服务端自动把 `receiptsDir` 根目录并入 task 模式挂载集合，调用方不用每次手动传**；只需该根目录在 Gemini 预授权列表里（首次缺它按 `folder_not_authorized` 的 `missingFolders` 授权一次即可）；不要单独挂 `<taskId>/` 子目录（未预授权）。本地 MCP 连接器本身在任务模式自动挂载，无需挂载连接器所在文件夹。在任务书里要求 Gemini **自己建 git worktree** 并在其中干活 —— **不要替它指定 worktree 路径或名字**，它自己会选（可能在 `/tmp/<项目>-<taskId>`）。固定 prompt 已允许在已挂载仓库的 git worktree 内修改并禁止直接动原工作区。**任务涉及多个项目/目录时**，先列全涉及的目录并确认每一个都已在 Gemini 授权（缺哪个就把绝对路径报给用户，在任务模式「文件夹 → 添加新文件夹…」依次授权）；派单时用 `workspace` 传主项目、`workspaces` 传其余目录数组（CLI 可重复传 `--workspace`），代码会保留已在期望集合里的挂载、只移除多余项并逐个挂载校验，同时在任务书里写清各目录用途。
3. **派单**：调用 `gemini_dispatch`（固定 prompt 只带精简的 worktree 边界/回执协议；Gemini 记忆与项目 AGENTS.md 已有的通用开发规则不必抄进任务书，但本流程要求的自审/验收标准仍须写进任务书）；要求包含：
   - **长任务复用同一对话**：长任务只在第一次 `gemini_dispatch` 新开对话；同一 `taskId` 内的续轮（方案交接/批准开工/打回）一直走 `gemini_revise`（原对话、`round` 连续、计入 `maxRounds`）；确实要换新 `taskId` 派下一阶段时，把上次返回的 `conversationId` 传给 `gemini_dispatch(conversationId=...)` 复用同一对话（不新开）；**复用 task 模式时 `workspaces` 必须传全量**（否则目录同步会摘掉未列的已挂载目录）；新 `taskId` 的 `round`/`maxRounds`/`budget` 独立计（跨 `taskId` 不共享轮次上限）；只有互不相关的独立任务才新开对话；
   - **大任务一次派全量，先方案后施工**：首次 `gemini_dispatch` 的任务书写清完整目标、全部阶段/里程碑、每阶段验收标准与顺序，并注明「本轮只交方案，不要开工」；复杂任务只需给目标，让 Gemini 自己派子 agent 调研并产出分刀方案。同一 `taskId` 内方案与施工用 `gemini_revise` 交接（方案打回、批准开工、施工打回各占 1 轮，计入 `maxRounds` 与预算）；
   - **主 Agent 的消息要短**：只给建议/纠偏/粒度决定/批准（如「综合一下吧 修正」「可以一起做，不要切这么碎」「已通过，合入」），不自己写方案、不改代码；
   - **粒度由主 Agent 定**：能并行的刀合并成波次（如两刀并行成 2 波），不让 Gemini 自行切碎；
   - **杂活一并交给 Gemini**：改代码、补测试、更新 `README`/`docs`/注释、写提交信息并在 worktree 内 `git add` / `git commit` 都归 Gemini，主 Agent 不亲自做；只禁 `git push`；合入本地 main 与清理 worktree 由主 Agent 自己执行（不交 Gemini，保住原工作区隔离）；
   - 清晰的目标、范围边界（只改哪些目录/文件）与验收命令；**验收只要求轻量检查（如 `swiftc -parse`），不要要求 Gemini 跑完整构建** —— 它的沙箱常读不到 `/Applications/Xcode.app/Contents/Developer`，构建会回退到 CLT SDK 并因 `SwiftUIMacros` 等插件缺失而失败；完整构建、测试与最终审查留给主 Agent 收口时跑；
   - **要求 Gemini 交付前自审至少 3 轮**：任务书写明「做完后自己派多角色（≥2 个不同职责的只读审查）对抗审查从基线到 HEAD 的全部改动（`git log` / `git diff <基线>..HEAD`），把 A/B/R/S 级问题修完，至少 3 轮后才交回执；回执列每轮发现与修复」。第一版往往还有 bug，不许做完就直接回执；大任务必须多轮；
   - 默认 `model="auto"`：**task 做任务默认第 1 档 `fast`（氦）提开发速度**；**方案/审查/调研/分析类（文本含这些词或 chat 长分析）默认第 2 档 `deep`（Neon）**；Pro 及以下默认封顶第 2 档，不要强行要求第 3 档（除非用户确认是 Ultra 且已设 `GEMINI_BRIDGE_PLAN=ultra`）；
   - 如 Gemini 侧挂了子 Agent 工具，注明「本地完成，不要再反向派回 Gemini」，防止递归死锁；
   - **走 MCP 工具时 `waitSec` 受宿主超时约束**：短超时宿主（如 Pi 约 50s）建议在 MCP 配置的 `env` 中设 `GEMINI_BRIDGE_MAX_WAIT_SEC=30`（服务端会自动钳制单次切片，避免报 `Request timed out`）；未设时默认上限 150s（适配 Antigravity 180s）。
   - **由主 Agent 预估并显式传 `budgetSec`**：服务端不按字数/关键词硬猜总耗时（不传仅按模式给中性兜底：`chat`/`image` `180s`、`notebook` `240s`、`task` `600s`），主 Agent 应按任务实际规模预估传入；无人值守的超大任务直接给大值（可达 `3600`）并传 `maxRounds=30~50`（上限 50，须在 `gemini_dispatch` 时传——已建任务再传会被忽略）：

     | 任务类型 | 建议 `budgetSec` | 说明 |
     |---|---|---|
     | 纯问答（`chat`） | `90 ~ 180` | 短问答 90s，长分析 180s |
     | 生图（`image`） | `180` | 含生成与剪贴板落盘 |
     | 笔记本问答（`notebook`） | `240` | 多来源检索总结 |
     | 轻量单文件改动（`task`） | `180 ~ 300` | 改注释、文案、单行修复 |
     | 常规开发 / Bug 修复（`task`） | `600` | 单项目改动 + 轻量自检 |
     | 大任务 / 跨目录 / 多轮自审（`task`） | `900 ~ 1500` | 如要求 Gemini 自审 ≥ 3 轮、改多仓库或重构 |

     单次切片未完成返回 `status: "pending"` 与 `lease` 续租状态，**不要当失败重发**。
4. **续等与自动续租**：若返回 `status: "pending"`，看 `lease` 与 `suggestedAction`：
   - `continue_wait`：任务仍在运行（超总预算且仍活跃时服务端会自动续租并设 `lease.renewedThisCall=true`），按 `nextWaitSec` 继续调用 `gemini_wait`（或 CLI 循环 `./bin/agy-gemini-mcp --wait --task-id <taskId> --wait 40`，Bash 超时留 ≥50s；若 env 设了 `GEMINI_BRIDGE_MAX_WAIT_SEC=30` 会自动钳到 30）直到 `done` 或 `no_receipt`。
   - `inspect_window_or_abort`：已达续租上限或长时间无活跃信号，停下请用户检查 Gemini 窗口是否有弹窗/报错。
   - 无人值守时，需要用户的事一次列清（缺哪个目录、哪个弹窗），不要一问一停。
   - 若 MCP 派单本身意外超时，先看 `state/tasks/<taskId>.json` 是否已 `dispatched`、按 `taskId` 续等，**不要当失败重发**。若为 `no_receipt`，直接审查返回的 `lastReply` 与 worktree 的 `git log` / `git diff <基线>..HEAD`。
5. **验收与方案监督**：主 Agent 只负责安排与验收，不亲自改代码/文档/杂活。验收时先对照任务书/方案逐条核对：
   - **有遗漏**→ `gemini_revise` 指明漏项、对应验收标准，要求补齐；常见问法：「核对方案是否还有遗漏？」「每刀的变更都更新到文档里了吗？」；
   - **与方案不一致**→ 要求 Gemini 在回执/回复里给出充分理由与证据；理由成立则记录并继续，否则打回改回方案；
   - **文档同步**：确认方案进度已按项目自身约定登记（待办/进度/索引/机制文档等）；未完成项写明触发条件，不假装收官；
   - 同时自己读 worktree 的 `git log` / `git diff <基线>..HEAD`（基线取自回执）并跑完整构建与测试验证，不能只信回执里的自述；
6. **修订闭环（`maxRounds` 默认 5、上限 50）**：
   - 有问题：调用 `gemini_revise(taskId, feedback, waitSec=...)`，把问题**描述**（具体文件、行号、现象、证据、漏项与验收条件）发回**同一对话**；**只给问题描述，不给修法建议**（修法由 Gemini 自己判断）。
   - 通过：停止修订（大任务则进入下一阶段验收或收尾），由主 Agent 自己合入本地 main 并清理 worktree，不向用户请示；**收尾顺手清掉 `receipts/<taskId>/`**（归档或移除，回执正文已在任务 JSON / 对话里）；全部完成后一次性汇报改动摘要、commit、验证命令与结果、未决风险，`git push` 才需用户确认。
   - 达 `max_rounds_reached`：停下并把当前 diff 与卡点交给用户拍板。

## 三、接管手动打开的 Gemini 对话

当用户希望继续推进他在 Gemini 界面里手开的某个对话时：

1. 调用 `gemini_status`，从 `gemini.topConversations` 找到目标 `id`（`c_...`）。
2. 调用 `gemini_revise(conversationId="<id>", workspace="<绝对路径>", feedback="...", waitSec=...)`。
3. 成功后会自动建档并返回新 `taskId`，后续修订直接传该 `taskId` 即可。

## 四、异常处理与硬边界

- **`folder_not_authorized`**：脚本绝不自动点击「添加新文件夹…」。直接把缺失目录的绝对路径报给用户（任务跨多个项目就逐个列出），请他在 Gemini 任务模式「文件夹 → 添加新文件夹…」依次授权完成后再重派。
- **运行期授权/确认弹窗**：绝不自动点击确认弹窗；如任务卡住超时，告知用户去 Gemini 窗口人工处理。
- **`ax_not_trusted`**：提示用户在「系统设置 → 隐私与安全性 → 辅助功能」给拉起该 MCP 的宿主应用（终端/IDE）授权。
- **`bridge_busy` / `gemini_busy`**：瞬时锁被占用或当前激活窗口正在生成；`wait` 会自动短锁重试并按 `conversationId`/`notebook` 隔离校验，新派单遇忙时等待前一任务结束再试。
- **`conversation_not_found` / `notebook_not_found`**：说明对话/笔记本已删除或沉底（`gemini_status` 返回前 30 条对话与前 40 个笔记本；`revise` 检索前 80 条对话），向用户核实。
- **`chat` / `image`**：通常一轮即可，如需追问可调用 `gemini_revise(taskId, feedback)`。**`notebook`** 暂不支持 `gemini_revise`，再次提问直接用 `gemini_dispatch(mode="notebook", notebook=...)`。

## 五、CLI 兜底

若当前宿主未加载 MCP 工具，或 MCP 调用被 ~50s 超时掐断（任务可能已派出），可直接调用启动器（在克隆目录下执行；启动器不在 PATH）。续等用短 `--wait` 循环，别一次给长超时：

```bash
./bin/agy-gemini-mcp --status
./bin/agy-gemini-mcp --dispatch --workspace /abs/path/to/project --task "..." --wait 120
./bin/agy-gemini-mcp --dispatch --workspace /abs/path/repo-a --workspace /abs/path/repo-b --task "..." --budget 900 --max-rounds 40 --wait 40
./bin/agy-gemini-mcp --wait --task-id <taskId> --wait 40
./bin/agy-gemini-mcp --revise --task-id <taskId> --feedback "..." --wait 40
```
