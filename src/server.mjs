#!/usr/bin/env node
/**
 * agy-gemini-bridge MCP stdio server (v0.1.48)
 * 零外部依赖，通过 Swift AX helper (gemini-ax) 在 macOS 上与 Gemini 桌面端协作：
 *   - gemini_status
 *   - gemini_dispatch (mode: task | chat | image | notebook)
 *   - gemini_wait
 *   - gemini_revise (续接 taskId 或接管 conversationId + workspace)
 *
 * CLI 用法：
 *   node src/server.mjs --status
 *   node src/server.mjs --dispatch [--mode task|chat|image|notebook] --task <text> [--workspace <dir>]... [--notebook <id|name>] [--conversation-id <c_xxx>] [--task-id <id>] [--wait <sec>] [--budget <sec>] [--max-rounds <n>]
 *   node src/server.mjs --wait --task-id <id> [--round <n>] [--wait <sec>]
 *   node src/server.mjs --revise [--task-id <id>] [--conversation-id <c_xxx> [--workspace <dir>]...] --feedback <text> [--wait <sec>] [--budget <sec>] [--max-rounds <n>]
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import readline from "node:readline";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
export const ROOT_DIR = path.resolve(__dirname, "..");

const DEFAULT_MAX_ROUNDS = 5;
const MAX_MAX_ROUNDS = 50;
const DEFAULT_MAX_RECEIPT_CHARS = 6000;
const DEFAULT_MAX_WAIT_SEC = 150; // 默认严格低于 Antigravity 宿主 180s 超时；Pi 等短超时宿主可设 GEMINI_BRIDGE_MAX_WAIT_SEC=30
const MIN_ALLOWED_WAIT_CAP_SEC = 5;
const MAX_ALLOWED_WAIT_CAP_SEC = 600;
const DEFAULT_LEASE_MAX_RENEWALS = 6;
const MIN_LEASE_BUDGET_SEC = 60;
const MAX_LEASE_BUDGET_SEC = 3600;
const MAX_AX_OUTPUT_BYTES = 16 * 1024 * 1024;
const MAX_RECEIPT_FILE_BYTES = 10 * 1024 * 1024;
const TASK_NO_RECEIPT_GRACE_MS = 10000;
const TASK_ID_RE = /^[a-zA-Z0-9_-]{1,48}$/;
const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2024-11-05", "2025-03-26", "2025-06-18"]);
const ALLOWED_MODES = new Set(["task", "chat", "image", "notebook"]);
const ALLOWED_MODEL_TIERS = new Set(["auto", "fast", "deep", "complex", "keep"]);

const DEEP_KEYWORDS = [
  "架构", "重构", "排查", "根因", "审计", "安全", "并发", "竞态", "死锁", "设计方案", "性能", "迁移", "多文件", "全仓", "分析", "审查", "评审", "调研", "方案", "设计", "review", "audit", "architect", "plan", "proposal", "design", "debug", "refactor", "race", "deadlock", "security", "migration", "performance",
];
// task 模式默认走第 1 档（氦/fast）提开发速度；文本像在要方案/审查时走第 2 档（Neon/deep）
const PLAN_REVIEW_KEYWORDS = [
  "方案", "审查", "评审", "调研", "分析", "审计", "设计", "review", "plan", "proposal", "design", "audit", "architect",
];
const COMPLEX_KEYWORDS = [
  "架构", "重构", "多文件", "全仓", "并发", "竞态", "死锁", "迁移", "安全审计", "底层", "内核", "architect", "refactor", "migration", "race condition", "deadlock", "security audit",
];
const TRIVIAL_TASK_KEYWORDS = [
  "只改注释", "改注释", "改文案", "错别字", "typo", "单行", "创建文件", "写入一行", "只改一行", "receipts/",
];

export function getMaxWaitSec() {
  const raw = process.env.GEMINI_BRIDGE_MAX_WAIT_SEC;
  if (raw === undefined || raw === null || String(raw).trim() === "") {
    return DEFAULT_MAX_WAIT_SEC;
  }
  return safeBoundedInt(raw, DEFAULT_MAX_WAIT_SEC, MIN_ALLOWED_WAIT_CAP_SEC, MAX_ALLOWED_WAIT_CAP_SEC);
}

export function estimateTaskBudgetSec({ mode = "task", requestedBudgetSec = null } = {}) {
  if (requestedBudgetSec !== undefined && requestedBudgetSec !== null && String(requestedBudgetSec).trim() !== "") {
    return safeBoundedInt(requestedBudgetSec, 600, MIN_LEASE_BUDGET_SEC, MAX_LEASE_BUDGET_SEC);
  }
  // 不按字数/关键词硬猜预算，仅按模式给中性默认值；由主 Agent 预估后显式传 budgetSec 覆盖
  if (mode === "chat" || mode === "image") return 180;
  if (mode === "notebook") return 240;
  return 600;
}

export function createLease(budgetSec, nowDate = new Date()) {
  const bounded = safeBoundedInt(budgetSec, 600, MIN_LEASE_BUDGET_SEC, MAX_LEASE_BUDGET_SEC);
  const startedMs = nowDate.getTime();
  return {
    budgetSec: bounded,
    startedAt: formatIsoPlus8(nowDate),
    startedAtMs: startedMs,
    expiresAt: formatIsoPlus8(new Date(startedMs + bounded * 1000)),
    expiresAtMs: startedMs + bounded * 1000,
    renewedCount: 0,
    maxRenewals: DEFAULT_LEASE_MAX_RENEWALS,
    lastHeartbeatAt: formatIsoPlus8(nowDate),
    lastActivity: "dispatched",
  };
}

function summarizeLease(lease, { nowMs = Date.now(), renewedThisCall = false, exhausted = false, active = true } = {}) {
  const remainingSec = Math.max(0, Math.round((lease.expiresAtMs - nowMs) / 1000));
  return {
    budgetSec: lease.budgetSec,
    remainingSec,
    expiresAt: lease.expiresAt,
    renewedCount: lease.renewedCount,
    maxRenewals: lease.maxRenewals,
    renewedThisCall,
    exhausted,
    active,
  };
}

const HEARTBEAT_WRITE_THROTTLE_MS = 10000;

function normalizeLeaseFields(rawLease, cur, entry, nowMs) {
  const fallbackBudget = estimateTaskBudgetSec({
    mode: cur?.mode || "task",
    modelTier: entry?.modelTier || cur?.model?.tier || "deep",
    workspaceCount: Array.isArray(cur?.workspaces) ? cur.workspaces.length : 1,
  });
  const baseMs = Number.isFinite(rawLease?.startedAtMs)
    ? rawLease.startedAtMs
    : (Number.isFinite(Date.parse(entry?.startedAt || cur?.createdAt || ""))
      ? Date.parse(entry?.startedAt || cur?.createdAt)
      : nowMs);
  const budgetSec = Number.isFinite(rawLease?.budgetSec) && rawLease.budgetSec >= MIN_LEASE_BUDGET_SEC
    ? Math.min(MAX_LEASE_BUDGET_SEC, Math.floor(rawLease.budgetSec))
    : fallbackBudget;
  const expiresAtMs = Number.isFinite(rawLease?.expiresAtMs) ? rawLease.expiresAtMs : baseMs + budgetSec * 1000;
  const renewedCount = Number.isFinite(rawLease?.renewedCount) && rawLease.renewedCount >= 0
    ? Math.floor(rawLease.renewedCount)
    : 0;
  const maxRenewals = Number.isFinite(rawLease?.maxRenewals) && rawLease.maxRenewals >= 0
    ? Math.floor(rawLease.maxRenewals)
    : DEFAULT_LEASE_MAX_RENEWALS;
  return {
    budgetSec,
    startedAt: rawLease?.startedAt || formatIsoPlus8(new Date(baseMs)),
    startedAtMs: baseMs,
    expiresAt: rawLease?.expiresAt || formatIsoPlus8(new Date(expiresAtMs)),
    expiresAtMs,
    renewedCount,
    maxRenewals,
    lastHeartbeatAt: rawLease?.lastHeartbeatAt || formatIsoPlus8(new Date(nowMs)),
    lastActivity: rawLease?.lastActivity || "dispatched",
  };
}

function evaluateLeaseOnPending({ taskId, round, active, lastActivity, canEvaluateExpiry = true, nowMs = Date.now() }) {
  let result = null;
  updateTaskRound(taskId, round, (t, h) => {
    const lease = normalizeLeaseFields(h?.lease || t.lease, t, h, nowMs);
    const prevHeartbeatMs = Date.parse(lease.lastHeartbeatAt || "");
    const shouldWriteHeartbeat = !Number.isFinite(prevHeartbeatMs) || nowMs - prevHeartbeatMs >= HEARTBEAT_WRITE_THROTTLE_MS;
    let renewedThisCall = false;
    let exhausted = false;
    let mutated = shouldWriteHeartbeat;

    if (canEvaluateExpiry && nowMs >= lease.expiresAtMs) {
      if (active && lease.renewedCount < lease.maxRenewals) {
        const stepSec = Math.min(300, Math.max(120, Math.round(lease.budgetSec / 2)));
        lease.expiresAtMs = nowMs + stepSec * 1000;
        lease.expiresAt = formatIsoPlus8(new Date(lease.expiresAtMs));
        lease.renewedCount += 1;
        renewedThisCall = true;
        mutated = true;
        logBridge(`任务仍活跃(${lastActivity})，自动续租 +${stepSec}s (${lease.renewedCount}/${lease.maxRenewals})`, taskId, round);
      } else if (lease.renewedCount >= lease.maxRenewals) {
        exhausted = true;
        mutated = true;
        logBridge(`任务已达续租上限 (${lease.renewedCount}/${lease.maxRenewals})，建议人工检查 Gemini 窗口`, taskId, round);
      } else if (!active && lastActivity !== "unprobed" && lastActivity !== "missing_target_id") {
        exhausted = true;
        mutated = true;
        logBridge(`任务已超总预算且无活跃信号(${lastActivity})，建议人工检查 Gemini 窗口`, taskId, round);
      }
    }

    if (mutated) {
      lease.lastHeartbeatAt = formatIsoPlus8(new Date(nowMs));
      lease.lastActivity = lastActivity;
      if (t.round === round) {
        t.lease = lease;
      }
      if (h) h.lease = lease;
    }

    const maxWaitSec = getMaxWaitSec();
    const elapsedTotalSec = Math.max(0, Math.round((nowMs - (lease.startedAtMs || nowMs)) / 1000));
    result = {
      mutated,
      payload: {
        maxWaitSec,
        elapsedTotalSec,
        nextWaitSec: maxWaitSec,
        suggestedAction: exhausted ? "inspect_window_or_abort" : "continue_wait",
        lease: summarizeLease(lease, { nowMs, renewedThisCall, exhausted, active }),
      },
    };
  }, { skipSaveWhenFalse: (meta) => !meta.mutated, metaGetter: () => result });

  return result?.payload || null;
}

export function isComplexModelAllowed() {
  const flag = String(process.env.GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL || "").trim().toLowerCase();
  const plan = String(process.env.GEMINI_BRIDGE_PLAN || "").trim().toLowerCase();
  return flag === "1" || flag === "true" || flag === "yes" || plan === "ultra";
}

export function selectModelTier({ mode = "task", text = "", requestedModel = "auto", allowComplex = isComplexModelAllowed() } = {}) {
  const req = String(requestedModel || "auto").trim().toLowerCase();
  if (!ALLOWED_MODEL_TIERS.has(req)) {
    return { ok: false, message: `无效 model: ${requestedModel}（仅支持 auto | fast | deep | complex | keep）` };
  }
  const content = String(text || "").trim();
  const lower = content.toLowerCase();
  const hasAny = (list) => list.some((kw) => lower.includes(kw.toLowerCase()));

  let tier = req;
  let reason = "explicit";
  let downgraded = false;

  if (req === "auto") {
    if (mode === "image") {
      tier = "fast";
      reason = "auto:image_uses_fast";
    } else if (mode === "notebook") {
      tier = "deep";
      reason = "auto:notebook_multi_source";
    } else if (mode === "chat") {
      if (hasAny(DEEP_KEYWORDS) || content.length > 220) {
        tier = "deep";
        reason = "auto:chat_deep_analysis";
      } else {
        tier = "fast";
        reason = "auto:chat_simple";
      }
    } else {
      // task 模式：做任务默认 fast（氦）提开发速度；要方案/审查时走 deep（Neon）；复杂且开了 Ultra 才升 complex
      if (hasAny(PLAN_REVIEW_KEYWORDS)) {
        if (hasAny(COMPLEX_KEYWORDS) && allowComplex) {
          tier = "complex";
          reason = "auto:task_plan_review_complex";
        } else if (hasAny(COMPLEX_KEYWORDS)) {
          tier = "deep";
          downgraded = true;
          reason = "auto:task_plan_review_complex_capped_to_deep";
        } else {
          tier = "deep";
          reason = "auto:task_plan_review_deep";
        }
      } else {
        tier = "fast";
        reason = "auto:task_default_fast";
      }
    }
  } else if (req === "complex" && !allowComplex) {
    tier = "deep";
    downgraded = true;
    reason = "explicit:complex_downgraded_pro_or_below";
  }

  return { ok: true, requested: req, tier, allowComplex, downgraded, reason };
}

const activeRequests = new Map(); // rpcId -> { aborted: boolean, children: Set<ChildProcess> }
const activeChildren = new Set();
const heldLocks = new Map(); // lockPath -> token

function getPaths() {
  const stateDir = path.resolve(process.env.GEMINI_BRIDGE_STATE_DIR || path.join(ROOT_DIR, "state"));
  const receiptsDir = path.resolve(process.env.GEMINI_BRIDGE_RECEIPTS_DIR || path.join(ROOT_DIR, "receipts"));
  const imagesDir = path.resolve(process.env.GEMINI_BRIDGE_IMAGES_DIR || path.join(os.homedir(), "Downloads", "agy-gemini-images"));
  const axBin = path.resolve(process.env.GEMINI_BRIDGE_AX_BIN || path.join(ROOT_DIR, ".build", "gemini-ax"));
  return {
    stateDir,
    receiptsDir,
    imagesDir,
    axBin,
    tasksDir: path.join(stateDir, "tasks"),
    promptsDir: path.join(stateDir, "prompts"),
    lockPath: path.join(stateDir, ".bridge.lock"),
    lockReclaimDir: path.join(stateDir, ".bridge.reclaim.lock"),
    logPath: path.join(stateDir, "bridge.log"),
  };
}

function isInsideDir(baseDir, targetPath) {
  const rel = path.relative(path.resolve(baseDir), path.resolve(targetPath));
  return rel !== "" && !rel.startsWith("..") && !path.isAbsolute(rel);
}

function cleanLogText(s, limit = 500) {
  const clean = String(s ?? "")
    // 去掉 ANSI 控制序列与换行/不可见控制符，防止日志伪造
    .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "")
    .replace(/[\r\n\t\x00-\x1f\x7f]+/g, " ")
    .trim();
  return clean.length > limit ? `${clean.slice(0, limit)}…` : clean;
}

export function formatIsoPlus8(date = new Date()) {
  const shifted = new Date(date.getTime() + 8 * 60 * 60 * 1000);
  const pad = (n, len = 2) => String(n).padStart(len, "0");
  return (
    `${shifted.getUTCFullYear()}-${pad(shifted.getUTCMonth() + 1)}-${pad(shifted.getUTCDate())}` +
    `T${pad(shifted.getUTCHours())}:${pad(shifted.getUTCMinutes())}:${pad(shifted.getUTCSeconds())}+08:00`
  );
}

export function compactTsPlus8(date = new Date()) {
  const shifted = new Date(date.getTime() + 8 * 60 * 60 * 1000);
  const pad = (n) => String(n).padStart(2, "0");
  return (
    `${shifted.getUTCFullYear()}${pad(shifted.getUTCMonth() + 1)}${pad(shifted.getUTCDate())}_` +
    `${pad(shifted.getUTCHours())}${pad(shifted.getUTCMinutes())}${pad(shifted.getUTCSeconds())}`
  );
}

export function safeBoundedInt(val, fallback, min, max) {
  const n = Number(val);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.floor(n)));
}

export function sanitizeTaskId(raw) {
  if (raw !== undefined && raw !== null && String(raw).trim() !== "") {
    const cleaned = String(raw)
      .trim()
      .replace(/[^a-zA-Z0-9_-]/g, "_")
      .replace(/^_+|_+$/g, "")
      .slice(0, 48);
    if (cleaned && !/^_+$/.test(cleaned)) {
      return cleaned;
    }
  }
  return `gm_${compactTsPlus8()}_${crypto.randomBytes(2).toString("hex")}`;
}

export function isValidStrictTaskId(raw) {
  return typeof raw === "string" && TASK_ID_RE.test(raw);
}

export function normalizeConversationId(raw) {
  if (raw === undefined || raw === null) return "";
  let id = String(raw).trim();
  if (id.startsWith("sidebar.conversation.")) {
    id = id.slice("sidebar.conversation.".length);
  }
  if (!id || !/^[a-zA-Z0-9_-]{3,80}$/.test(id)) {
    return "";
  }
  return id;
}

export function safeWaitSec(val, fallback, max) {
  if (val === undefined || val === null || String(val).trim() === "") {
    return fallback;
  }
  return safeBoundedInt(val, fallback, 0, max);
}

export function stripPinnedSuffix(desc) {
  let s = String(desc || "").trim();
  const suffixes = [
    "，进行中", "，進行中", ", in progress", ", In progress",
    "，已固定", "，已釘選", ", pinned", ", Pinned",
  ];
  let changed = true;
  while (changed && s.length > 0) {
    changed = false;
    for (const suf of suffixes) {
      if (s.endsWith(suf)) {
        s = s.slice(0, -suf.length).trim();
        changed = true;
        break;
      }
    }
    if ((s.startsWith("“") && s.endsWith("”") && s.length >= 2)
      || (s.startsWith('"') && s.endsWith('"') && s.length >= 2)) {
      s = s.slice(1, -1).trim();
      changed = true;
    }
  }
  return s;
}

export function stripWindowTitlePrefix(title) {
  const s = String(title || "");
  return s.startsWith("Gemini - ") ? s.slice("Gemini - ".length).trim() : s.trim();
}

export function assessWindowMatch(statusJson, task) {
  if (!statusJson?.ok || !statusJson?.hasWindow || !task) return "unknown";
  const winTitle = stripWindowTitlePrefix(statusJson.windowTitle);
  if (!winTitle) return "unknown";
  if ((task.mode || "task") === "notebook") {
    const nbDesc = String(task.notebook?.desc || "").trim();
    if (!nbDesc) return "unknown";
    return winTitle === nbDesc ? "match" : "mismatch";
  }
  const convId = normalizeConversationId(task.conversationId);
  let convTitle = stripPinnedSuffix(task.conversationTitle);
  if (convId && Array.isArray(statusJson.topConversations)) {
    const fresh = statusJson.topConversations.find((c) => c && normalizeConversationId(c.id) === convId);
    if (fresh && String(fresh.desc || "").trim()) {
      convTitle = stripPinnedSuffix(fresh.desc);
    }
  }
  if (!convTitle) return "unknown";
  return winTitle === convTitle ? "match" : "mismatch";
}

function syncFreshConversationTitle(taskId, round, statusJson, task) {
  if (!task || (task.mode || "task") === "notebook") return task;
  const convId = normalizeConversationId(task.conversationId);
  if (!convId || !Array.isArray(statusJson?.topConversations)) return task;
  const fresh = statusJson.topConversations.find((c) => c && normalizeConversationId(c.id) === convId);
  const freshClean = stripPinnedSuffix(fresh?.desc || "");
  const curClean = stripPinnedSuffix(task.conversationTitle || "");
  if (freshClean && freshClean !== curClean) {
    const updated = updateTaskRound(taskId, round, (t) => {
      t.conversationTitle = freshClean;
    });
    logBridge(`同步对话新标题 conv=${convId} title="${cleanLogText(freshClean, 60)}"`, taskId, round);
    return updated || task;
  }
  return task;
}

function taskTargetFlags(task) {
  if (!task) return [];
  if ((task.mode || "task") === "notebook") {
    const ref = String(task.notebook?.id || task.notebook?.desc || "").trim();
    return ref ? ["--notebook", ref] : [];
  }
  const convId = normalizeConversationId(task.conversationId);
  return convId ? ["--conversation-id", convId] : [];
}

export function resolveWorkspaces({ workspace, workspaces } = {}) {
  const rawList = [];
  if (workspace !== undefined && workspace !== null && String(workspace).trim() !== "") {
    rawList.push(String(workspace).trim());
  }
  if (workspaces !== undefined && workspaces !== null) {
    if (!Array.isArray(workspaces)) {
      return { ok: false, message: "workspaces 必须是目录绝对路径数组。" };
    }
    for (const item of workspaces) {
      if (typeof item !== "string" || !item.trim()) {
        return { ok: false, message: "workspaces 中的每一项必须是非空目录绝对路径字符串。" };
      }
      rawList.push(item.trim());
    }
  }
  if (rawList.length === 0) {
    return { ok: false, message: "workspace 不能为空，必须传入至少一个项目/worktree 目录绝对路径。" };
  }
  const resolvedList = [];
  const seen = new Set();
  for (const raw of rawList) {
    const check = validateWorkspace(raw);
    if (!check.ok) return check;
    let realKey = check.path;
    try {
      realKey = fs.realpathSync(check.path);
    } catch {
      // 保留 standardize 路径兜底
    }
    if (seen.has(realKey)) continue;
    seen.add(realKey);
    resolvedList.push(check.path);
  }
  return { ok: true, primary: resolvedList[0], list: resolvedList };
}

export function validateWorkspace(workspacePath) {
  if (!workspacePath || typeof workspacePath !== "string" || !workspacePath.trim()) {
    return { ok: false, message: "workspace 不能为空，必须传入项目/worktree 目录绝对路径。" };
  }
  const trimmed = workspacePath.trim();
  if (!path.isAbsolute(trimmed)) {
    return { ok: false, message: `workspace 必须为绝对路径: ${trimmed}` };
  }
  const resolved = path.resolve(trimmed);
  let stat;
  try {
    stat = fs.statSync(resolved);
  } catch {
    return { ok: false, message: `workspace 目录不存在: ${resolved}` };
  }
  if (!stat.isDirectory()) {
    return { ok: false, message: `workspace 不是目录: ${resolved}` };
  }
  return { ok: true, path: resolved };
}

function ensureDirs({ includeImages = false } = {}) {
  const p = getPaths();
  fs.mkdirSync(p.tasksDir, { recursive: true });
  fs.mkdirSync(p.promptsDir, { recursive: true });
  fs.mkdirSync(p.receiptsDir, { recursive: true });
  if (includeImages) {
    fs.mkdirSync(p.imagesDir, { recursive: true });
  }
  return p;
}

function logBridge(message, taskId = "-", round = "-") {
  const line = `[gemini-bridge][t=${cleanLogText(taskId, 48)}][r=${cleanLogText(round, 8)}] ${formatIsoPlus8()} ${cleanLogText(message, 800)}`;
  process.stderr.write(`${line}\n`);
  try {
    const { stateDir, logPath } = getPaths();
    fs.mkdirSync(stateDir, { recursive: true });
    fs.appendFileSync(logPath, `${line}\n`, "utf8");
  } catch {
    // 日志落盘失败不阻断主流程
  }
}

export function isPidAlive(pid) {
  const n = Number(pid);
  if (!Number.isInteger(n) || n <= 0) return false;
  try {
    process.kill(n, 0);
    return true;
  } catch (err) {
    return err?.code === "EPERM";
  }
}

function tryReadLock(lockPath) {
  try {
    const raw = fs.readFileSync(lockPath, "utf8");
    return { exists: true, info: JSON.parse(raw) };
  } catch (err) {
    if (err?.code === "ENOENT") return { exists: false, info: null };
    return { exists: true, info: null, error: err };
  }
}

// 原子文件锁：先写完整 JSON 到临时文件，再用 linkSync 发布（无空文件窗口）
// 回收陈旧锁使用二级目录锁串行化，防止并发误删刚创建的新活锁
export function acquireLock(taskId) {
  const { stateDir, lockPath, lockReclaimDir } = getPaths();
  fs.mkdirSync(stateDir, { recursive: true });
  const token = `${process.pid}-${Date.now()}-${crypto.randomBytes(6).toString("hex")}`;
  const tmpLock = `${lockPath}.${token}.tmp`;
  const payload = JSON.stringify({ pid: process.pid, token, taskId, acquiredAt: formatIsoPlus8() });

  try {
    fs.writeFileSync(tmpLock, payload, { encoding: "utf8", flag: "wx", mode: 0o600 });
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        fs.linkSync(tmpLock, lockPath);
        heldLocks.set(lockPath, token);
        return { ok: true, lockPath, token };
      } catch (err) {
        if (err?.code !== "EEXIST") {
          return { ok: false, message: `获取锁失败: ${err?.message || String(err)}` };
        }
        const cur = tryReadLock(lockPath);
        if (!cur.exists) continue;
        if (cur.info && isPidAlive(cur.info.pid)) {
          return {
            ok: false,
            code: "bridge_busy",
            message: `协作桥正被进程 pid=${cur.info.pid}（任务 ${cur.info.taskId || "unknown"}，始于 ${cur.info.acquiredAt || "unknown"}）占用。同一时间只允许执行一个 Gemini 窗口操作。`,
          };
        }
        // 进入二级回收锁，复核后才删除陈旧/损坏锁
        let gotReclaim = false;
        try {
          fs.mkdirSync(lockReclaimDir);
          gotReclaim = true;
        } catch (rErr) {
          if (rErr?.code === "EEXIST") {
            // 检查二级锁是否陈旧（>10s）
            try {
              const st = fs.statSync(lockReclaimDir);
              if (Date.now() - st.mtimeMs > 10000) {
                fs.rmdirSync(lockReclaimDir);
              }
            } catch {
              // 忽略
            }
          }
          continue;
        }
        if (gotReclaim) {
          try {
            const recheck = tryReadLock(lockPath);
            if (recheck.exists && (!recheck.info || !isPidAlive(recheck.info.pid))) {
              logBridge(`回收陈旧锁 file=${lockPath} stale_pid=${recheck.info?.pid ?? "corrupt"}`, taskId);
              fs.unlinkSync(lockPath);
            }
          } catch (uErr) {
            if (uErr?.code !== "ENOENT") {
              logBridge(`回收陈旧锁失败 err=${uErr?.message || uErr}`, taskId);
            }
          } finally {
            try {
              fs.rmdirSync(lockReclaimDir);
            } catch {
              // 忽略
            }
          }
        }
      }
    }
    return { ok: false, code: "bridge_busy", message: "获取协作桥锁重试失败，请稍后再试。" };
  } finally {
    try {
      fs.unlinkSync(tmpLock);
    } catch {
      // 忽略
    }
  }
}

export function releaseLock(lockPath = getPaths().lockPath, expectedToken = heldLocks.get(lockPath)) {
  const cur = tryReadLock(lockPath);
  if (!cur.exists) {
    heldLocks.delete(lockPath);
    return;
  }
  if (!cur.info) {
    // 读取或解析异常时绝不盲删他人可能正在操作的锁
    logBridge(`releaseLock 跳过：无法解析锁文件 path=${lockPath}`);
    return;
  }
  if (expectedToken && cur.info.token && cur.info.token !== expectedToken) {
    logBridge(`releaseLock 跳过：token 不匹配 path=${lockPath}`);
    return;
  }
  if (cur.info.pid !== process.pid && isPidAlive(cur.info.pid)) {
    return;
  }
  try {
    fs.unlinkSync(lockPath);
    if (!expectedToken || heldLocks.get(lockPath) === expectedToken) {
      heldLocks.delete(lockPath);
    }
  } catch (err) {
    if (err?.code !== "ENOENT") {
      logBridge(`releaseLock 失败 err=${err?.message || err}`);
    }
  }
}

function taskFilePath(taskId) {
  if (!isValidStrictTaskId(taskId)) {
    throw new Error(`非法 taskId: ${taskId}`);
  }
  const { tasksDir } = getPaths();
  const full = path.join(tasksDir, `${taskId}.json`);
  if (!isInsideDir(tasksDir, full)) {
    throw new Error(`taskId 越界: ${taskId}`);
  }
  return full;
}

export function receiptFilePath(taskId, round) {
  if (!isValidStrictTaskId(taskId)) {
    throw new Error(`非法 taskId: ${taskId}`);
  }
  const r = safeBoundedInt(round, 1, 1, 99);
  const { receiptsDir } = getPaths();
  const full = path.join(receiptsDir, taskId, `r${r}.done.md`);
  if (!isInsideDir(receiptsDir, full)) {
    throw new Error(`receiptPath 越界: ${taskId}`);
  }
  return full;
}

function ensureReceiptParent(receiptPath) {
  if (receiptPath) fs.mkdirSync(path.dirname(receiptPath), { recursive: true });
}

export function saveTask(task) {
  const { tasksDir } = ensureDirs();
  const target = taskFilePath(task.taskId);
  const tmp = path.join(tasksDir, `.${task.taskId}.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString("hex")}.tmp`);
  try {
    fs.writeFileSync(tmp, JSON.stringify(task, null, 2), "utf8");
    fs.renameSync(tmp, target);
  } catch (err) {
    try {
      fs.unlinkSync(tmp);
    } catch {
      // 忽略
    }
    throw err;
  }
}

export function loadTask(taskId) {
  if (!isValidStrictTaskId(taskId)) return null;
  const target = taskFilePath(taskId);
  if (!fs.existsSync(target)) return null;
  try {
    return JSON.parse(fs.readFileSync(target, "utf8"));
  } catch (err) {
    logBridge(`读取任务文件失败 path=${target} err=${err?.message || err}`, taskId);
    return null;
  }
}

function withTaskFileLock(taskId, fn) {
  const { tasksDir } = ensureDirs();
  const lockPath = path.join(tasksDir, `.${taskId}.lock`);
  const token = `${process.pid}:${Date.now()}:${crypto.randomBytes(4).toString("hex")}`;
  const deadline = Date.now() + 2000;
  let acquired = false;
  while (Date.now() < deadline) {
    try {
      const fd = fs.openSync(lockPath, "wx");
      fs.writeFileSync(fd, JSON.stringify({ pid: process.pid, token, ts: Date.now() }), "utf8");
      fs.closeSync(fd);
      acquired = true;
      break;
    } catch (err) {
      if (err?.code !== "EEXIST") throw err;
      try {
        const info = JSON.parse(fs.readFileSync(lockPath, "utf8"));
        if (!isPidAlive(info?.pid) || Date.now() - Number(info?.ts || 0) > 10000) {
          fs.unlinkSync(lockPath);
          continue;
        }
      } catch {
        try {
          const st = fs.statSync(lockPath);
          if (Date.now() - st.mtimeMs > 10000) fs.unlinkSync(lockPath);
        } catch {
          // 已被他方清理
        }
      }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 15);
    }
  }
  if (!acquired) {
    logBridge(`任务文件锁获取超时，跳过写入以免并发覆盖 lock=${lockPath}`, taskId);
    return null;
  }
  try {
    return fn();
  } finally {
    try {
      const cur = JSON.parse(fs.readFileSync(lockPath, "utf8"));
      if (cur?.token === token) fs.unlinkSync(lockPath);
    } catch {
      // 忽略清理异常
    }
  }
}

function updateTaskRound(taskId, round, updater, { skipSaveWhenFalse = null, metaGetter = null } = {}) {
  return withTaskFileLock(taskId, () => {
    const fresh = loadTask(taskId);
    if (!fresh) return null;
    updater(fresh, fresh.history?.find((h) => h.round === round));
    if (skipSaveWhenFalse && metaGetter && skipSaveWhenFalse(metaGetter())) {
      return fresh;
    }
    fresh.updatedAt = formatIsoPlus8();
    saveTask(fresh);
    return fresh;
  });
}

export function listRecentTasks(limit = 10) {
  const { tasksDir } = getPaths();
  if (!fs.existsSync(tasksDir)) return [];
  const files = fs.readdirSync(tasksDir).filter((f) => f.endsWith(".json"));
  const tasks = [];
  for (const f of files) {
    try {
      tasks.push(JSON.parse(fs.readFileSync(path.join(tasksDir, f), "utf8")));
    } catch {
      // 跳过损坏文件
    }
  }
  tasks.sort((a, b) => String(b.updatedAt || "").localeCompare(String(a.updatedAt || "")));
  return tasks.slice(0, limit).map((t) => ({
    taskId: t.taskId,
    mode: t.mode || "task",
    workspace: t.workspace,
    workspaces: Array.isArray(t.workspaces) ? t.workspaces : (t.workspace ? [t.workspace] : []),
    notebook: t.notebook || null,
    conversationId: t.conversationId || null,
    round: t.round,
    maxRounds: t.maxRounds,
    status: t.status,
    updatedAt: t.updatedAt,
  }));
}

function getConnectorHint() {
  const name = (process.env.GEMINI_BRIDGE_CONNECTOR || "").trim();
  return name
    ? `优先用 ${name} 连接器的 write_file 写该路径，不行再用自带写入`
    : `优先用已挂载 MCP 连接器的 write_file 写该路径，不行再用自带写入`;
}

export function buildChatPrompt({ task }) {
  return task.trim();
}

function realKeyOf(p) {
  try {
    return fs.realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

// task 模式固定把回执根目录并入挂载集合：调用方不用每次手动带，folder 同步也不会把它卸掉
function appendReceiptsWorkspace(list) {
  const out = [...list];
  const receiptsKey = realKeyOf(getPaths().receiptsDir);
  if (!out.some((p) => realKeyOf(p) === receiptsKey)) out.push(getPaths().receiptsDir);
  return out;
}

function formatWorkspaceScopeLines(workspace, workspaces) {
  const list = Array.isArray(workspaces) && workspaces.length > 0
    ? workspaces
    : (workspace ? [workspace] : []);
  const receiptsKey = realKeyOf(getPaths().receiptsDir);
  const label = (dir, idx) => {
    if (realKeyOf(dir) === receiptsKey) return "（回执目录，写入本轮回执，勿改其中其他文件）";
    return idx === 0 ? "（主目录）" : "（附加目录）";
  };
  if (list.length <= 1) {
    return [`已挂载目录：${list[0] || workspace}`];
  }
  return [
    `已挂载目录（共 ${list.length} 个，各目录具体用途以任务要求为准）：`,
    ...list.map((dir, idx) => `${idx + 1}. ${dir}${label(dir, idx)}`),
  ];
}

// 两个 prompt 共用同一份精简边界规则（Gemini 自己的记忆/项目 AGENTS.md 已有开发细则，这里只留机械约束）
function buildScopeRules({ phase }) {
  const where = phase === "revise"
    ? "继续在上一轮同一 git worktree（挂载目录本身是 worktree 或非 Git 目录时直接改）中修改文件"
    : "允许在已挂载仓库创建的 git worktree（含 /tmp/... 或同级目录）中修改文件；挂载目录本身已是 worktree 或非 Git 目录时直接改";
  return [
    `工作区：${where}；禁止直接修改原工作区。不要执行 git push；可在 worktree 内自行 git add / git commit。`,
    `执行：按任务书/方案逐项完成，不得遗漏；做不了或需偏离时在回执写明理由。`,
  ];
}

export function buildDispatchPrompt({ taskId, round, workspace, workspaces, task, receiptPath }) {
  return [
    `[协作任务 ${taskId} · 第 ${round} 轮]`,
    ...formatWorkspaceScopeLines(workspace, workspaces),
    ...buildScopeRules({ phase: "dispatch" }),
    ``,
    `任务要求：`,
    task.trim(),
    ``,
    `回执：写入 ${receiptPath}（${getConnectorHint()}）。含：结论、worktree 路径、修改/新增文件清单、基线 commit 与最新 commit hash、验证命令与结果、相对基线的 git log / diff --stat、遗留风险。写完只回复：DONE ${taskId} r${round}`,
  ].join("\n");
}

export function buildRevisePrompt({ taskId, round, maxRounds, workspace, workspaces, feedback, receiptPath }) {
  return [
    `[审查修改 ${taskId} · 第 ${round}/${maxRounds} 轮]`,
    ...formatWorkspaceScopeLines(workspace, workspaces),
    ...buildScopeRules({ phase: "revise" }),
    ``,
    `审查反馈（问题描述；请自行判断修法并复验，不采纳须在回执写明理由与证据）：`,
    feedback.trim(),
    ``,
    `回执：写入 ${receiptPath}（${getConnectorHint()}）。含：逐条回应、worktree 路径、基线 commit 与最新 commit hash、相对基线的 git log / diff --stat、验证结果、遗留问题。写完只回复：DONE ${taskId} r${round}`,
  ].join("\n");
}

function isRpcCancelled(rpcId) {
  return rpcId !== null && rpcId !== undefined && Boolean(activeRequests.get(rpcId)?.aborted);
}

function runAxHelper(args, { timeoutMs = 45000, rpcId = null } = {}) {
  const { axBin } = getPaths();
  if (!fs.existsSync(axBin)) {
    return Promise.resolve({
      exitCode: 127,
      json: {
        ok: false,
        code: "ax_bin_missing",
        message: `未找到编译后的 helper: ${axBin}。请先运行 bin/build.sh。`,
      },
      stderr: "",
    });
  }
  if (isRpcCancelled(rpcId)) {
    return Promise.resolve({
      exitCode: 130,
      json: { ok: false, code: "cancelled", message: "请求已取消。" },
      stderr: "",
    });
  }

  return new Promise((resolve) => {
    const child = spawn(axBin, args, { stdio: ["ignore", "pipe", "pipe"] });
    activeChildren.add(child);
    const reqCtx = rpcId !== null && rpcId !== undefined ? activeRequests.get(rpcId) : null;
    if (reqCtx) reqCtx.children.add(child);

    const outChunks = [];
    const errChunks = [];
    let outBytes = 0;
    let errBytes = 0;
    let overflowed = false;
    let timedOut = false;
    let resolved = false;

    const finish = (code, overrideJson = null) => {
      if (resolved) return;
      resolved = true;
      clearTimeout(timer);
      clearTimeout(killFallbackTimer);
      activeChildren.delete(child);
      if (reqCtx) reqCtx.children.delete(child);
      const stderr = Buffer.concat(errChunks).toString("utf8");
      if (overrideJson) {
        resolve({ exitCode: code, json: overrideJson, stderr });
        return;
      }
      const stdout = Buffer.concat(outChunks).toString("utf8").trim();
      let json = null;
      if (stdout) {
        try {
          json = JSON.parse(stdout);
        } catch {
          json = { ok: false, code: "ax_bad_json", message: `无法解析 gemini-ax 输出: ${cleanLogText(stdout, 300)}` };
        }
      } else {
        json = { ok: false, code: "ax_empty_output", message: `gemini-ax 无输出 (exit=${code}): ${cleanLogText(stderr, 300)}` };
      }
      resolve({ exitCode: code ?? 1, json, stderr });
    };

    let killFallbackTimer = null;
    const forceKillAndFinish = (code, payload) => {
      try {
        child.kill("SIGKILL");
      } catch {
        // 已退出
      }
      // 等待进程 close 后再 resolve（兜底 500ms），避免超时立即放锁与旧进程并发踩窗口
      killFallbackTimer = setTimeout(() => finish(code, payload), 500);
      child.once("close", () => finish(code, payload));
    };

    const timer = setTimeout(() => {
      timedOut = true;
      forceKillAndFinish(124, { ok: false, code: "ax_timeout", message: `gemini-ax 执行超时 (${timeoutMs}ms): ${args[0]}` });
    }, timeoutMs);

    child.stdout.on("data", (d) => {
      outBytes += d.length;
      if (outBytes > MAX_AX_OUTPUT_BYTES) {
        overflowed = true;
        forceKillAndFinish(125, { ok: false, code: "ax_output_overflow", message: `gemini-ax 输出超过 ${MAX_AX_OUTPUT_BYTES} 字节上限` });
        return;
      }
      outChunks.push(d);
    });
    child.stderr.on("data", (d) => {
      if (errBytes < 1024 * 1024) {
        errChunks.push(d);
        errBytes += d.length;
      }
    });
    child.on("error", (err) => {
      finish(127, { ok: false, code: "ax_spawn_error", message: err?.message || String(err) });
    });
    child.on("close", (code, signal) => {
      if (timedOut || overflowed) return;
      if (isRpcCancelled(rpcId) || signal === "SIGTERM") {
        finish(130, { ok: false, code: "cancelled", message: "请求已取消。" });
        return;
      }
      finish(code ?? 1);
    });
  });
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function truncateText(text, maxChars) {
  if (text.length <= maxChars) return { text, truncated: false };
  return {
    text: `${text.slice(0, maxChars)}\n\n... [已截断，总长度 ${text.length} 字符，上限 ${maxChars}]`,
    truncated: true,
  };
}

function readLockSummary() {
  const { lockPath } = getPaths();
  const cur = tryReadLock(lockPath);
  if (!cur.exists) return { locked: false };
  if (!cur.info) return { locked: false, corrupt: true };
  const alive = isPidAlive(cur.info.pid);
  return { locked: alive, pid: cur.info.pid, taskId: cur.info.taskId, acquiredAt: cur.info.acquiredAt, alive };
}

function toolResult(payload, isError = false) {
  return {
    isError,
    content: [{ type: "text", text: JSON.stringify(payload, null, 2) }],
  };
}

export async function handleStatus(_args, rpcId = null) {
  const axRes = await runAxHelper(["status"], { timeoutMs: 20000, rpcId });
  const paths = ensureDirs();
  const payload = {
    ok: Boolean(axRes.json?.ok),
    now: formatIsoPlus8(),
    maxWaitSec: getMaxWaitSec(),
    gemini: axRes.json,
    lock: readLockSummary(),
    paths: {
      rootDir: ROOT_DIR,
      receiptsDir: paths.receiptsDir,
      imagesDir: paths.imagesDir,
      stateDir: paths.stateDir,
      axBin: paths.axBin,
    },
    recentTasks: listRecentTasks(8),
  };
  return toolResult(payload, !axRes.json?.ok);
}

async function tryBackfillConversationId(taskId, rpcId = null, { locked = false } = {}) {
  const task = loadTask(taskId);
  if (!task || task.conversationId || (task.mode || "task") === "notebook") {
    return task?.conversationId || null;
  }
  const beforeList = Array.isArray(task.beforeConversationIds) ? task.beforeConversationIds : [];
  if (beforeList.length === 0 && !task.allowEmptyBeforeIds) {
    return null;
  }
  let lock = null;
  if (!locked) {
    lock = acquireLock(taskId);
    if (!lock.ok) {
      logBridge(`补抓 conversationId 跳过：锁被占用 (${lock.code || "bridge_busy"})`, taskId, task.round);
      return null;
    }
  }
  try {
    const replyRes = await runAxHelper(["last-reply"], { timeoutMs: 15000, rpcId });
    const top = replyRes.json?.topConversations;
    if (!Array.isArray(top)) return null;
    const beforeSet = new Set(beforeList);
    const fresh = top.find((c) => c && !c.pinned && c.id && !beforeSet.has(c.id));
    if (fresh) {
      updateTaskRound(taskId, task.round, (t) => {
        if (!t.conversationId) {
          t.conversationId = fresh.id;
          t.conversationTitle = fresh.desc || "";
        }
      });
      logBridge(`补抓 conversationId=${fresh.id} title="${cleanLogText(fresh.desc || "", 60)}"`, taskId, task.round);
      return fresh.id;
    }
    return null;
  } finally {
    if (lock) releaseLock(lock.lockPath, lock.token);
  }
}

function readReceiptSafely(receiptPath) {
  let st;
  try {
    st = fs.lstatSync(receiptPath);
  } catch (err) {
    if (err?.code === "ENOENT") return { exists: false };
    return { exists: true, error: `检查回执文件失败: ${err?.message || err}` };
  }
  if (!st.isFile()) {
    return { exists: true, error: "回执路径不是普通文件（拒绝读取软链或特殊文件）" };
  }
  if (st.size > MAX_RECEIPT_FILE_BYTES) {
    return { exists: true, error: `回执文件超过 ${MAX_RECEIPT_FILE_BYTES} 字节上限 (size=${st.size})` };
  }
  return { exists: true, raw: fs.readFileSync(receiptPath, "utf8"), bytes: st.size };
}

export async function waitForReceipt({ taskId, round, waitSec = 30, receiptMaxChars = DEFAULT_MAX_RECEIPT_CHARS, rpcId = null }) {
  const maxWaitSec = getMaxWaitSec();
  const boundedWait = safeWaitSec(waitSec, Math.min(30, maxWaitSec), maxWaitSec);
  const maxChars = safeBoundedInt(receiptMaxChars, DEFAULT_MAX_RECEIPT_CHARS, 500, 100000);
  const initialTask = loadTask(taskId);
  const targetRound = round !== undefined && round !== null ? safeBoundedInt(round, 1, 1, 99) : (initialTask?.round ?? 1);
  const mode = initialTask?.mode || "task";
  const isUiResultMode = mode === "chat" || mode === "image" || mode === "notebook";
  const receiptPath = receiptFilePath(taskId, targetRound);

  const startMs = Date.now();
  const deadlineMs = startMs + boundedWait * 1000;
  const remainingHelperTimeout = (baseMs) => {
    const remMs = deadlineMs - Date.now();
    if (boundedWait <= 0) return Math.min(baseMs, 5000);
    return Math.max(1000, Math.min(baseMs, remMs + 500));
  };
  let lastProbeMs = -Infinity;
  let lastBusy = null;
  let sawBusy = false;
  let idleSeenAtMs = null;
  const beforeLastReply = String(initialTask?.history?.find((h) => h.round === targetRound)?.beforeLastReply || "");

  // chat / image / notebook 模式：等待 Gemini 生成结束后，持短锁校验/切回各自对话或笔记本再抓取正文与图片
  if (isUiResultMode) {
    let lastReplySeen = "";
    let lastImgCountSeen = 0;
    let lastSawImgCount = 0;
    let windowSwitchedAway = false;
    let mismatchIdleSinceMs = null;
    let lastError = null;
    while (true) {
      if (isRpcCancelled(rpcId)) {
        return toolResult({
          ok: false,
          code: "cancelled",
          mode,
          taskId,
          round: targetRound,
          elapsedSec: Math.round((Date.now() - startMs) / 1000),
        }, true);
      }

      if (boundedWait > 0 && lastProbeMs !== -Infinity && Date.now() >= deadlineMs) break;
      lastProbeMs = Date.now();
      const st = await runAxHelper(["status"], { timeoutMs: remainingHelperTimeout(12000), rpcId });
      if (isRpcCancelled(rpcId)) continue;

      if (st.json?.ok && st.json?.hasWindow) {
        const curTask = syncFreshConversationTitle(taskId, targetRound, st.json, loadTask(taskId) || initialTask);
        const targetFlags = taskTargetFlags(curTask);
        const match = assessWindowMatch(st.json, curTask);
        const winBusy = Boolean(st.json.busy);
        const nowMs = Date.now();
        let shouldCheckReply = false;

        if (match === "mismatch") {
          if (!windowSwitchedAway) {
            windowSwitchedAway = true;
            logBridge(`检测到窗口已切离 cur="${cleanLogText(st.json.windowTitle || "", 60)}" expected="${cleanLogText(curTask?.conversationTitle || curTask?.notebook?.desc || "", 60)}" busy=${winBusy}`, taskId, targetRound);
          }
          if (winBusy) {
            // 其他任务正在生成中：不抢切、也不污染本任务的忙闲状态
            mismatchIdleSinceMs = null;
          } else if (targetFlags.length === 0) {
            // 未捕获目标 conversationId / notebook，严禁盲读他人窗口
            lastError = { code: "missing_target_id", message: "窗口已切离且任务缺少 conversationId / notebook，跳过读取。" };
          } else {
            if (mismatchIdleSinceMs === null) mismatchIdleSinceMs = nowMs;
            if (nowMs - mismatchIdleSinceMs >= 1000 && nowMs - startMs >= 2000) {
              shouldCheckReply = true;
            }
          }
        } else {
          windowSwitchedAway = false;
          mismatchIdleSinceMs = null;
          lastBusy = winBusy;
          if (winBusy) {
            sawBusy = true;
            idleSeenAtMs = null;
          } else {
            if (idleSeenAtMs === null) idleSeenAtMs = nowMs;
            shouldCheckReply = (sawBusy && nowMs - idleSeenAtMs >= 1500) || (nowMs - startMs >= 5000);
          }
        }

        if (shouldCheckReply) {
          const lock = acquireLock(taskId);
          if (!lock.ok) {
            lastError = { code: lock.code || "bridge_busy", message: lock.message || "短锁被占用" };
            logBridge(`UI 结果隔离检查跳过：锁被占用 (${lastError.code})`, taskId, targetRound);
          } else {
            let replyRes = null;
            let saveFailedResult = null;
            let doneResult = null;
            try {
              const latestBefore = loadTask(taskId) || curTask;
              const flagsNow = taskTargetFlags(latestBefore);
              if (match === "mismatch" && flagsNow.length === 0) {
                lastError = { code: "missing_target_id", message: "窗口已切离且缺少目标 ID，拒绝读取。" };
              } else {
                const replyArgs = ["last-reply", ...flagsNow];
                replyRes = await runAxHelper(replyArgs, { timeoutMs: remainingHelperTimeout(25000), rpcId });
                if (!isRpcCancelled(rpcId)) {
                  if (!replyRes.json?.ok) {
                    lastError = {
                      code: replyRes.json?.code || "ax_error",
                      message: replyRes.json?.message || "last-reply 隔离校验失败",
                    };
                    logBridge(`UI 结果隔离检查失败 code=${lastError.code} msg=${lastError.message}`, taskId, targetRound);
                  } else {
                    lastError = null;
                    const cleanReplyTitle = stripPinnedSuffix(replyRes.json.conversationTitle || "");
                    if (cleanReplyTitle && cleanReplyTitle !== stripPinnedSuffix(latestBefore?.conversationTitle || "")) {
                      updateTaskRound(taskId, targetRound, (t) => {
                        t.conversationTitle = cleanReplyTitle;
                      });
                      logBridge(`同步对话新标题 conv=${latestBefore?.conversationId || "-"} title="${cleanLogText(cleanReplyTitle, 60)}"`, taskId, targetRound);
                    }
                    if (replyRes.json.busy === true) {
                      sawBusy = true;
                      idleSeenAtMs = null;
                      lastBusy = true;
                    } else {
                      lastBusy = false;
                      const replyText = String(replyRes.json?.lastReply || "").trim();
                      const imgCount = Number(replyRes.json?.imageCardCount || 0);
                      lastSawImgCount = Math.max(lastSawImgCount, imgCount);
                      const isFreshText = replyText.length > 0 && (sawBusy || !beforeLastReply || replyText !== beforeLastReply);
                      // image 模式必须等到出现图片卡片，或明确进入过忙态且已结束仅回复文本（拒绘/追问）
                      const hasContent = mode === "image"
                        ? (imgCount > 0 || (sawBusy && isFreshText))
                        : isFreshText;
                      const stabilized = (replyText === lastReplySeen && imgCount === lastImgCountSeen) || (sawBusy && mode !== "image");

                      if (hasContent && stabilized) {
                        let savedImages = [];
                        let needRetryImage = false;
                        if (mode === "image" && imgCount > 0) {
                          const { imagesDir } = ensureDirs({ includeImages: true });
                          const saveRes = await runAxHelper(
                            ["save-images", "--out-dir", imagesDir, "--prefix", `${taskId}_r${targetRound}`, ...flagsNow],
                            { timeoutMs: remainingHelperTimeout(45000), rpcId }
                          );
                          if (saveRes.stderr?.trim()) {
                            logBridge(`save-images stderr: ${saveRes.stderr}`, taskId, targetRound);
                          }
                          if (!saveRes.json?.ok && saveRes.json?.code && saveRes.json.code !== "image_save_failed") {
                            lastError = { code: saveRes.json.code, message: saveRes.json.message || "" };
                            logBridge(`save-images 隔离校验失败 code=${lastError.code} msg=${lastError.message}`, taskId, targetRound);
                            needRetryImage = true;
                          } else {
                            if (Array.isArray(saveRes.json?.images)) {
                              savedImages = saveRes.json.images;
                            }
                            logBridge(`保存生成图片 imgCount=${imgCount} saved=${savedImages.length}`, taskId, targetRound);
                            if (savedImages.length === 0) {
                              if (Date.now() + 1500 < deadlineMs) {
                                lastImgCountSeen = imgCount;
                                needRetryImage = true;
                              } else {
                                updateTaskRound(taskId, targetRound, (t, entry) => {
                                  t.status = "image_save_failed";
                                  if (entry) {
                                    entry.status = "image_save_failed";
                                    entry.completedAt = t.updatedAt;
                                  }
                                });
                                saveFailedResult = toolResult({
                                  ok: false,
                                  code: "image_save_failed",
                                  status: "image_save_failed",
                                  mode,
                                  taskId,
                                  round: targetRound,
                                  imageCardCount: imgCount,
                                  errors: saveRes.json?.errors || [],
                                  message: "检测到生成图片卡片，但复制保存 PNG 失败。",
                                }, true);
                              }
                            }
                          }
                        }

                        if (!needRetryImage && !saveFailedResult) {
                          let convId = loadTask(taskId)?.conversationId || null;
                          if (mode !== "notebook" && !convId) {
                            convId = await tryBackfillConversationId(taskId, rpcId, { locked: true });
                          }
                          const updated = updateTaskRound(taskId, targetRound, (t, entry) => {
                            t.status = "done";
                            if (entry) {
                              entry.status = "done";
                              entry.completedAt = t.updatedAt;
                              entry.replyChars = replyText.length;
                              if (savedImages.length > 0) entry.images = savedImages;
                            }
                          });
                          const { text, truncated } = truncateText(replyText, maxChars);
                          logBridge(`UI 模式完成 mode=${mode} switched=${Boolean(replyRes.json.switched)} replyChars=${replyText.length} images=${savedImages.length} elapsed=${Math.round((Date.now() - startMs) / 1000)}s`, taskId, targetRound);
                          doneResult = toolResult({
                            ok: true,
                            status: "done",
                            mode,
                            taskId,
                            round: targetRound,
                            maxRounds: updated?.maxRounds ?? DEFAULT_MAX_ROUNDS,
                            conversationId: convId,
                            notebook: updated?.notebook || null,
                            truncated,
                            elapsedSec: Math.round((Date.now() - startMs) / 1000),
                            reply: text,
                            ...(mode === "image" ? { images: savedImages } : {}),
                          });
                        }
                      } else {
                        lastReplySeen = replyText;
                        lastImgCountSeen = imgCount;
                      }
                    }
                  }
                }
              }
            } finally {
              releaseLock(lock.lockPath, lock.token);
            }
            if (saveFailedResult) return saveFailedResult;
            if (doneResult) return doneResult;
          }
        }
      }

      if (Date.now() >= deadlineMs) break;
      await sleep(1500);
    }

    const latest = loadTask(taskId);
    const hasTargetId = taskTargetFlags(latest).length > 0;
    const isForeignBusy = windowSwitchedAway === true && hasTargetId && lastError?.code !== "missing_target_id";
    const active = lastBusy === true || isForeignBusy || lastError?.code === "bridge_busy" || lastError?.code === "gemini_busy";
    const lastActivity = lastBusy === true
      ? "busy"
      : (lastError?.code === "missing_target_id"
        ? "missing_target_id"
        : (isForeignBusy
          ? "foreign_window"
          : (lastError?.code || (lastBusy === null ? "unprobed" : "idle"))));
    const canEvaluateExpiry = boundedWait > 0 && lastActivity !== "unprobed" && lastActivity !== "missing_target_id";
    const leaseInfo = latest ? evaluateLeaseOnPending({ taskId, round: targetRound, active, lastActivity, canEvaluateExpiry }) : null;
    return toolResult({
      ok: true,
      status: "pending",
      mode,
      taskId,
      round: targetRound,
      conversationId: latest?.conversationId || null,
      notebook: latest?.notebook || null,
      busy: lastBusy,
      imageCardCount: lastSawImgCount,
      elapsedSec: Math.round((Date.now() - startMs) / 1000),
      maxWaitSec,
      ...(leaseInfo || {}),
      ...(windowSwitchedAway ? { windowSwitchedAway: true } : {}),
      ...(lastError ? { lastError } : {}),
      message: leaseInfo?.lease?.exhausted
        ? `任务已超预算或达续租上限，请人工检查 Gemini 窗口是否被弹窗阻塞。`
        : leaseInfo?.lease?.renewedThisCall
          ? `Gemini 仍在生成 ${mode} 结果，已自动续租，请继续调用 gemini_wait(waitSec=${leaseInfo.nextWaitSec})。`
          : `Gemini 仍在生成 ${mode} 结果，可继续调用 gemini_wait 续等。`,
    });
  }

  // task 模式：轮询回执文件（不依赖当前窗口；仅兜底检查 no_receipt 时持短锁隔离校验）
  let taskWindowSwitchedAway = false;
  while (true) {
    if (isRpcCancelled(rpcId)) {
      logBridge(`收到取消请求，停止轮询 waitSec=${boundedWait}`, taskId, targetRound);
      return toolResult({
        ok: false,
        code: "cancelled",
        taskId,
        round: targetRound,
        receiptPath,
        elapsedSec: Math.round((Date.now() - startMs) / 1000),
      }, true);
    }

    const rcpt = readReceiptSafely(receiptPath);
    if (rcpt.exists) {
      if (rcpt.error) {
        return toolResult({
          ok: false,
          code: "receipt_read_error",
          taskId,
          round: targetRound,
          receiptPath,
          message: rcpt.error,
        }, true);
      }
      const { text, truncated } = truncateText(rcpt.raw, maxChars);
      let convId = loadTask(taskId)?.conversationId || null;
      if (!convId) convId = await tryBackfillConversationId(taskId, rpcId);
      const updated = updateTaskRound(taskId, targetRound, (t, entry) => {
        t.status = "done";
        if (entry) {
          entry.status = "done";
          entry.completedAt = t.updatedAt;
          entry.receiptBytes = rcpt.bytes;
        }
      });
      logBridge(`收到回执 bytes=${rcpt.bytes} elapsed=${Math.round((Date.now() - startMs) / 1000)}s`, taskId, targetRound);
      return toolResult({
        ok: true,
        status: "done",
        mode: "task",
        taskId,
        round: targetRound,
        maxRounds: updated?.maxRounds ?? DEFAULT_MAX_ROUNDS,
        conversationId: convId,
        receiptPath,
        truncated,
        elapsedSec: Math.round((Date.now() - startMs) / 1000),
        receipt: text,
      });
    }

    const nowMs = Date.now();
    if (boundedWait > 0 && nowMs - lastProbeMs >= 5000 && (lastProbeMs === -Infinity || nowMs < deadlineMs - 1000)) {
      lastProbeMs = nowMs;
      const st = await runAxHelper(["status"], { timeoutMs: remainingHelperTimeout(12000), rpcId });
      if (isRpcCancelled(rpcId)) continue;
      if (st.json?.ok && st.json?.hasWindow) {
        const curTask = syncFreshConversationTitle(taskId, targetRound, st.json, loadTask(taskId) || initialTask);
        const targetFlags = taskTargetFlags(curTask);
        const match = assessWindowMatch(st.json, curTask);
        const winBusy = Boolean(st.json.busy);
        let shouldProbeTarget = false;

        if (match === "mismatch") {
          if (!taskWindowSwitchedAway) {
            taskWindowSwitchedAway = true;
            logBridge(`task 轮询检测到窗口已切离 cur="${cleanLogText(st.json.windowTitle || "", 60)}" expected="${cleanLogText(curTask?.conversationTitle || "", 60)}" busy=${winBusy}（继续轮询回执文件）`, taskId, targetRound);
          }
          if (winBusy) {
            // 其他任务正在生成，绝不误判为本任务空闲
            idleSeenAtMs = null;
          } else if (targetFlags.length > 0 && nowMs - startMs >= TASK_NO_RECEIPT_GRACE_MS) {
            shouldProbeTarget = true;
          }
        } else {
          taskWindowSwitchedAway = false;
          lastBusy = winBusy;
          if (winBusy) {
            sawBusy = true;
            idleSeenAtMs = null;
          } else if (sawBusy || nowMs - startMs >= TASK_NO_RECEIPT_GRACE_MS) {
            shouldProbeTarget = true;
          }
        }

        if (shouldProbeTarget) {
          if (match !== "mismatch" && idleSeenAtMs === null) {
            idleSeenAtMs = nowMs;
            logBridge("检测到 Gemini 已空闲但暂无回执，宽限 3s 防落盘竞态", taskId, targetRound);
          } else if (match === "mismatch" || nowMs - idleSeenAtMs >= 3000) {
            const lock = acquireLock(taskId);
            if (!lock.ok) {
              logBridge(`task 兜底检查跳过：锁被占用 (${lock.code || "bridge_busy"})`, taskId, targetRound);
            } else {
              let noReceiptResult = null;
              try {
                const replyRes = await runAxHelper(["last-reply", ...targetFlags], { timeoutMs: remainingHelperTimeout(25000), rpcId });
                if (!isRpcCancelled(rpcId)) {
                  if (!replyRes.json?.ok) {
                    logBridge(`task 兜底隔离检查失败 code=${replyRes.json?.code} msg=${replyRes.json?.message}`, taskId, targetRound);
                  } else if (replyRes.json.busy === true) {
                    sawBusy = true;
                    idleSeenAtMs = null;
                    lastBusy = true;
                  } else {
                    lastBusy = false;
                    if (idleSeenAtMs === null) {
                      idleSeenAtMs = Date.now();
                      logBridge("切回核对目标对话已空闲且暂无回执，宽限 3s 防落盘竞态", taskId, targetRound);
                    } else if (Date.now() - idleSeenAtMs >= 3000) {
                      // 退出前再次确认回执文件未在检查期间落盘
                      const lateRcpt = readReceiptSafely(receiptPath);
                      if (!lateRcpt.exists) {
                        let convId = loadTask(taskId)?.conversationId || null;
                        if (!convId) convId = await tryBackfillConversationId(taskId, rpcId, { locked: true });
                        const replyText = replyRes.json?.lastReply || "";
                        updateTaskRound(taskId, targetRound, (t, entry) => {
                          t.status = "no_receipt";
                          if (entry) {
                            entry.status = "no_receipt";
                            entry.completedAt = t.updatedAt;
                          }
                        });
                        logBridge(`Gemini 目标对话已空闲且无回执文件，返回兜底 lastReply len=${replyText.length}`, taskId, targetRound);
                        noReceiptResult = toolResult({
                          ok: false,
                          code: "no_receipt",
                          status: "no_receipt",
                          mode: "task",
                          taskId,
                          round: targetRound,
                          conversationId: convId,
                          receiptPath,
                          busy: false,
                          elapsedSec: Math.round((Date.now() - startMs) / 1000),
                          lastReply: truncateText(replyText, maxChars).text,
                          message: "Gemini 已结束生成但未写入回执文件，已附上目标对话最后一条回复供审查。",
                        }, true);
                      }
                    }
                  }
                }
              } finally {
                releaseLock(lock.lockPath, lock.token);
              }
              if (noReceiptResult) return noReceiptResult;
            }
          }
        }
      }
    }

    if (nowMs >= deadlineMs) break;
    await sleep(1000);
  }

  const latest = loadTask(taskId);
  const hasTargetId = taskTargetFlags(latest).length > 0;
  const isForeignWindow = taskWindowSwitchedAway === true && hasTargetId;
  const active = lastBusy === true || isForeignWindow;
  const lastActivity = lastBusy === true ? "busy" : (isForeignWindow ? "foreign_window" : (lastBusy === null ? "unprobed" : "idle"));
  const canEvaluateExpiry = boundedWait > 0 && lastActivity !== "unprobed";
  const leaseInfo = latest ? evaluateLeaseOnPending({ taskId, round: targetRound, active, lastActivity, canEvaluateExpiry }) : null;
  return toolResult({
    ok: true,
    status: "pending",
    mode: "task",
    taskId,
    round: targetRound,
    maxRounds: latest?.maxRounds ?? DEFAULT_MAX_ROUNDS,
    conversationId: latest?.conversationId || null,
    receiptPath,
    busy: lastBusy,
    elapsedSec: Math.round((Date.now() - startMs) / 1000),
    maxWaitSec,
    ...(leaseInfo || {}),
    ...(taskWindowSwitchedAway ? { windowSwitchedAway: true } : {}),
    message: leaseInfo?.lease?.exhausted
      ? "回执尚未生成且已达续租上限或无活跃信号，请人工检查 Gemini 窗口是否有弹窗或报错。"
      : leaseInfo?.lease?.renewedThisCall
        ? `回执尚未生成但任务仍活跃，已自动续租，请继续调用 gemini_wait(waitSec=${leaseInfo.nextWaitSec})。`
        : "回执尚未生成，可继续调用 gemini_wait 续等。",
  });
}

export async function handleDispatch(args, rpcId = null) {
  const paths = ensureDirs();
  const mode = args?.mode ? String(args.mode).trim().toLowerCase() : "task";
  if (!ALLOWED_MODES.has(mode)) {
    return toolResult({ ok: false, code: "invalid_args", message: `无效 mode: ${mode}（仅支持 task | chat | image | notebook）` }, true);
  }
  const taskText = String(args?.task || "").trim();
  if (!taskText) {
    return toolResult({ ok: false, code: "invalid_args", message: "task 不能为空。" }, true);
  }
  const notebookArg = String(args?.notebook || "").trim();
  if (mode === "notebook" && !notebookArg) {
    return toolResult({
      ok: false,
      code: "invalid_args",
      message: "mode='notebook' 时必须提供 notebook（ID 如 notebooks/<uuid> 或侧边栏笔记本名称，可从 gemini_status.gemini.notebooks 获取）。",
    }, true);
  }

  const rawReuseConvId = String(args?.conversationId || "").trim();
  let reuseConvId = "";
  if (rawReuseConvId) {
    if (mode === "notebook") {
      return toolResult({ ok: false, code: "invalid_args", message: "mode='notebook' 不支持 conversationId（笔记本提问每次切到指定笔记本）。" }, true);
    }
    reuseConvId = normalizeConversationId(rawReuseConvId);
    if (!reuseConvId) {
      return toolResult({ ok: false, code: "invalid_conversation_id", message: `非法 conversationId: ${rawReuseConvId}（期望如 c_0123456789abcdef 或 sidebar.conversation.c_xxx）` }, true);
    }
  }

  let workspacePath = null;
  let workspaceList = [];
  const hasAnyWs = (args?.workspace !== undefined && args?.workspace !== null && String(args.workspace).trim() !== "")
    || (Array.isArray(args?.workspaces) ? args.workspaces.length > 0 : (args?.workspaces !== undefined && args?.workspaces !== null));
  if (mode === "task" || hasAnyWs) {
    const wsCheck = resolveWorkspaces({ workspace: args?.workspace, workspaces: args?.workspaces });
    if (!wsCheck.ok) {
      return toolResult({ ok: false, code: "invalid_workspace", message: wsCheck.message }, true);
    }
    workspacePath = wsCheck.primary;
    workspaceList = mode === "task" ? appendReceiptsWorkspace(wsCheck.list) : wsCheck.list;
  }

  let taskId;
  if (args?.taskId !== undefined && args?.taskId !== null && String(args.taskId).trim() !== "") {
    const rawId = String(args.taskId).trim();
    if (!isValidStrictTaskId(rawId)) {
      return toolResult({ ok: false, code: "invalid_task_id", message: `非法 taskId: ${rawId}（仅允许 [a-zA-Z0-9_-]，长度 1–48）` }, true);
    }
    taskId = rawId;
    if (loadTask(taskId)) {
      return toolResult({ ok: false, code: "task_exists", message: `taskId 已存在: ${taskId}。请更换 taskId，或使用 gemini_revise 继续修订。` }, true);
    }
  } else {
    taskId = sanitizeTaskId();
  }

  const modelPlan = selectModelTier({ mode, text: taskText, requestedModel: args?.model ?? "auto" });
  if (!modelPlan.ok) {
    return toolResult({ ok: false, code: "invalid_args", message: modelPlan.message }, true);
  }

  if (isRpcCancelled(rpcId)) {
    return toolResult({ ok: false, code: "cancelled", taskId }, true);
  }

  const round = 1;
  const maxRounds = safeBoundedInt(args?.maxRounds, DEFAULT_MAX_ROUNDS, 1, MAX_MAX_ROUNDS);
  const maxWaitSec = getMaxWaitSec();
  const waitSec = safeWaitSec(args?.waitSec, 0, maxWaitSec);
  const budgetSec = estimateTaskBudgetSec({
    mode,
    modelTier: modelPlan.tier,
    text: taskText,
    workspaceCount: workspaceList.length || 1,
    requestedBudgetSec: args?.budgetSec,
  });
  const receiptPath = receiptFilePath(taskId, round);
  ensureReceiptParent(receiptPath);
  const promptFile = path.join(paths.promptsDir, `${taskId}-r${round}.txt`);

  const lock = acquireLock(taskId);
  if (!lock.ok) {
    logBridge(`派单被锁拦下: ${lock.message}`, taskId, round);
    return toolResult({ ok: false, code: lock.code || "bridge_busy", message: lock.message }, true);
  }

  let dispatchJson = null;
  let initialLease = null;
  try {
    const promptText = mode === "task"
      ? buildDispatchPrompt({
          taskId,
          round,
          workspace: workspacePath,
          workspaces: workspaceList,
          task: taskText,
          receiptPath,
        })
      : buildChatPrompt({ task: taskText });
    fs.writeFileSync(promptFile, promptText, "utf8");

    const axArgs = ["dispatch", "--mode", mode, "--task-id", taskId, "--prompt-file", promptFile, "--model", modelPlan.tier];
    if (modelPlan.allowComplex) {
      axArgs.push("--allow-complex");
    }
    if (reuseConvId) {
      axArgs.push("--conversation-id", reuseConvId);
    }
    if (mode === "task") {
      for (const dir of workspaceList) {
        axArgs.push("--folder", dir);
      }
    } else if (mode === "notebook") {
      axArgs.push("--notebook", notebookArg);
    }

    logBridge(`开始派单 mode=${mode} model=${modelPlan.tier}(req=${modelPlan.requested},downgraded=${modelPlan.downgraded}) folders=${workspaceList.length || 0} primary=${workspacePath || "-"} notebook=${notebookArg || "-"} reuseConv=${reuseConvId || "-"} budgetSec=${budgetSec} promptLen=${promptText.length}`, taskId, round);
    const res = await runAxHelper(axArgs, { timeoutMs: Math.max(60000, workspaceList.length * 15000 + 45000), rpcId });
    dispatchJson = res.json;
    if (res.stderr?.trim()) {
      logBridge(`ax stderr: ${res.stderr}`, taskId, round);
    }
    if (!dispatchJson?.ok) {
      logBridge(`派单失败 code=${dispatchJson?.code} msg=${dispatchJson?.message}`, taskId, round);
      return toolResult({
        ...dispatchJson,
        mode,
        taskId,
        round,
        workspace: workspacePath,
        workspaces: workspaceList,
      }, true);
    }

    const nowDate = new Date();
    const now = formatIsoPlus8(nowDate);
    initialLease = createLease(budgetSec, nowDate);
    const record = {
      taskId,
      mode,
      workspace: workspacePath,
      workspaces: workspaceList,
      notebook: dispatchJson.notebook || null,
      model: {
        requested: modelPlan.requested,
        tier: dispatchJson.modelTier || modelPlan.tier,
        name: dispatchJson.modelName || "",
        method: dispatchJson.modelMethod || "",
        downgraded: Boolean(modelPlan.downgraded || dispatchJson.modelDowngraded),
        reason: modelPlan.reason,
      },
      lease: initialLease,
      conversationId: dispatchJson.conversationId || reuseConvId || null,
      conversationTitle: dispatchJson.conversationTitle || "",
      beforeConversationIds: Array.isArray(dispatchJson.beforeConversationIds) ? dispatchJson.beforeConversationIds : [],
      round,
      maxRounds,
      status: "dispatched",
      createdAt: now,
      updatedAt: now,
      history: [
        {
          round,
          type: `${mode}_dispatch`,
          promptFile,
          receiptPath: mode === "task" ? receiptPath : null,
          beforeLastReply: dispatchJson.beforeLastReply || "",
          folderMethod: dispatchJson.folderMethod,
          mountedFolders: mode === "task"
            ? (Array.isArray(dispatchJson.mountedFolders) ? dispatchJson.mountedFolders : workspaceList)
            : [],
          taskModeMethod: dispatchJson.taskModeMethod,
          modelTier: dispatchJson.modelTier || modelPlan.tier,
          modelName: dispatchJson.modelName || "",
          modelMethod: dispatchJson.modelMethod || "",
          modelDowngraded: Boolean(modelPlan.downgraded || dispatchJson.modelDowngraded),
          stolen: Boolean(dispatchJson.stolen),
          lease: initialLease,
          status: "dispatched",
          startedAt: now,
        },
      ],
    };
    saveTask(record);
    logBridge(`派单成功 mode=${mode} conv=${record.conversationId || "pending"} model=${record.model.tier}/${record.model.name || "-"} folders=${workspaceList.length} folderMethod=${dispatchJson.folderMethod} budgetSec=${budgetSec} stolen=${Boolean(dispatchJson.stolen)}`, taskId, round);
  } finally {
    releaseLock(lock.lockPath, lock.token);
  }

  if (waitSec > 0) {
    return waitForReceipt({
      taskId,
      round,
      waitSec,
      receiptMaxChars: args?.receiptMaxChars,
      rpcId,
    });
  }

  return toolResult({
    ok: true,
    status: "dispatched",
    mode,
    taskId,
    round,
    maxRounds,
    workspace: workspacePath,
    workspaces: workspaceList,
    notebook: dispatchJson.notebook || null,
    model: {
      requested: modelPlan.requested,
      tier: dispatchJson.modelTier || modelPlan.tier,
      name: dispatchJson.modelName || "",
      method: dispatchJson.modelMethod || "",
      downgraded: Boolean(modelPlan.downgraded || dispatchJson.modelDowngraded),
      reason: modelPlan.reason,
    },
    maxWaitSec,
    nextWaitSec: maxWaitSec,
    suggestedAction: "continue_wait",
    lease: summarizeLease(initialLease),
    conversationId: dispatchJson.conversationId || null,
    receiptPath: mode === "task" ? receiptPath : null,
    folderMethod: dispatchJson.folderMethod,
    mountedFolders: mode === "task"
      ? (Array.isArray(dispatchJson.mountedFolders) ? dispatchJson.mountedFolders : workspaceList)
      : [],
    taskModeMethod: dispatchJson.taskModeMethod,
    stolen: Boolean(dispatchJson.stolen),
    message: mode === "task"
      ? "已派发给 Gemini 桌面端（任务模式），请调用 gemini_wait 轮询回执。"
      : `已派发（${mode} 模式）到 Gemini 桌面端，请调用 gemini_wait 获取结果。`,
  });
}

export async function handleWait(args, rpcId = null) {
  const taskId = String(args?.taskId || "").trim();
  if (!taskId) {
    return toolResult({ ok: false, code: "invalid_args", message: "taskId 不能为空。" }, true);
  }
  if (!isValidStrictTaskId(taskId)) {
    return toolResult({ ok: false, code: "invalid_task_id", message: `非法 taskId: ${taskId}` }, true);
  }
  return waitForReceipt({
    taskId,
    round: args?.round,
    waitSec: safeWaitSec(args?.waitSec, Math.min(30, getMaxWaitSec()), getMaxWaitSec()),
    receiptMaxChars: args?.receiptMaxChars,
    rpcId,
  });
}

export async function handleRevise(args, rpcId = null) {
  const paths = ensureDirs();
  const rawTaskId = String(args?.taskId || "").trim();
  const rawConvId = String(args?.conversationId || "").trim();
  const feedback = String(args?.feedback || "").trim();

  if (!feedback) {
    return toolResult({ ok: false, code: "invalid_args", message: "feedback 不能为空。" }, true);
  }
  if (!rawTaskId && !rawConvId) {
    return toolResult({
      ok: false,
      code: "invalid_args",
      message: "请提供 taskId（续接已有任务），或同时提供 conversationId 与 workspace（接管手动打开的 Gemini 对话）。",
    }, true);
  }
  if (rawTaskId && !isValidStrictTaskId(rawTaskId)) {
    return toolResult({
      ok: false,
      code: "invalid_task_id",
      message: `非法 taskId: ${rawTaskId}（仅允许 [a-zA-Z0-9_-]，长度 1–48）`,
    }, true);
  }
  if (rawConvId && !normalizeConversationId(rawConvId)) {
    return toolResult({
      ok: false,
      code: "invalid_conversation_id",
      message: `非法 conversationId: ${rawConvId}（期望如 c_0123456789abcdef 或 sidebar.conversation.c_xxx）`,
    }, true);
  }
  if (isRpcCancelled(rpcId)) {
    return toolResult({ ok: false, code: "cancelled" }, true);
  }

  let task = rawTaskId ? loadTask(rawTaskId) : null;
  let adopted = false;
  let taskId = rawTaskId;
  let convId = "";
  let mode = "task";

  if (task) {
    mode = task.mode || "task";
    if (mode === "notebook") {
      return toolResult({
        ok: false,
        code: "unsupported_mode",
        taskId: task.taskId,
        mode,
        message: "notebook 模式暂不支持 gemini_revise；如需再次提问，请使用 gemini_dispatch(mode='notebook', notebook=...)。",
      }, true);
    }
    if (task.round >= (task.maxRounds ?? DEFAULT_MAX_ROUNDS)) {
      logBridge(`已达最大修订轮次 maxRounds=${task.maxRounds ?? DEFAULT_MAX_ROUNDS}`, task.taskId, task.round);
      return toolResult({
        ok: false,
        code: "max_rounds_reached",
        taskId: task.taskId,
        round: task.round,
        maxRounds: task.maxRounds ?? DEFAULT_MAX_ROUNDS,
        message: `任务 ${task.taskId} 已达到最大轮次上限（${task.maxRounds ?? DEFAULT_MAX_ROUNDS} 轮），请人工介入或新建任务。`,
      }, true);
    }
    taskId = task.taskId;
    convId = rawConvId ? normalizeConversationId(rawConvId) : task.conversationId;
    if (!convId) {
      convId = await tryBackfillConversationId(taskId, rpcId);
    }
    if (!convId) {
      return toolResult({
        ok: false,
        code: "missing_conversation_id",
        taskId,
        message: `任务 ${taskId} 未记录 Gemini 侧边栏 conversationId，无法定位原对话继续修改。`,
      }, true);
    }
  } else {
    if (!rawConvId) {
      return toolResult({ ok: false, code: "task_not_found", message: `未找到任务记录: ${rawTaskId}` }, true);
    }
    convId = normalizeConversationId(rawConvId);
    const wsCheck = resolveWorkspaces({ workspace: args?.workspace, workspaces: args?.workspaces });
    if (!wsCheck.ok) {
      return toolResult({
        ok: false,
        code: "invalid_workspace",
        message: `接管已有对话时必须提供有效的 workspace 目录：${wsCheck.message}`,
      }, true);
    }
    taskId = rawTaskId || sanitizeTaskId();
    const maxRounds = safeBoundedInt(args?.maxRounds, DEFAULT_MAX_ROUNDS, 1, MAX_MAX_ROUNDS);
    const now = formatIsoPlus8();
    mode = "task";
    task = {
      taskId,
      mode: "task",
      workspace: wsCheck.primary,
      workspaces: wsCheck.list,
      conversationId: convId,
      conversationTitle: "",
      adopted: true,
      round: 0,
      maxRounds,
      status: "adopting",
      createdAt: now,
      updatedAt: now,
      history: [],
    };
    adopted = true;
  }

  const nextRound = task.round + 1;
  const maxRounds = task.maxRounds ?? DEFAULT_MAX_ROUNDS;
  const maxWaitSec = getMaxWaitSec();
  const waitSec = safeWaitSec(args?.waitSec, 0, maxWaitSec);
  const receiptPath = mode === "task" ? receiptFilePath(taskId, nextRound) : null;
  ensureReceiptParent(receiptPath);
  const promptFile = path.join(paths.promptsDir, `${taskId}-r${nextRound}.txt`);
  const requestedModel = args?.model !== undefined ? args.model : (adopted ? "auto" : "keep");
  const modelPlan = selectModelTier({ mode, text: feedback, requestedModel });
  if (!modelPlan.ok) {
    return toolResult({ ok: false, code: "invalid_args", message: modelPlan.message }, true);
  }
  const baseWorkspaces = Array.isArray(task.workspaces) && task.workspaces.length > 0
    ? task.workspaces
    : (task.workspace ? [task.workspace] : []);
  const taskWorkspaces = mode === "task" ? appendReceiptsWorkspace(baseWorkspaces) : baseWorkspaces;
  const budgetSec = estimateTaskBudgetSec({
    mode,
    modelTier: modelPlan.tier === "keep" ? (task.model?.tier || "deep") : modelPlan.tier,
    text: feedback,
    workspaceCount: taskWorkspaces.length || 1,
    requestedBudgetSec: args?.budgetSec,
  });

  const lock = acquireLock(taskId);
  if (!lock.ok) {
    return toolResult({ ok: false, code: lock.code || "bridge_busy", message: lock.message }, true);
  }

  let reviseJson = null;
  let roundLease = null;
  try {
    const promptText = mode === "task"
      ? buildRevisePrompt({
          taskId,
          round: nextRound,
          maxRounds,
          workspace: task.workspace,
          workspaces: taskWorkspaces,
          feedback,
          receiptPath,
        })
      : buildChatPrompt({ task: feedback });
    fs.writeFileSync(promptFile, promptText, "utf8");

    const axArgs = ["revise", "--task-id", taskId, "--conversation-id", convId, "--prompt-file", promptFile, "--model", modelPlan.tier];
    if (modelPlan.allowComplex) axArgs.push("--allow-complex");

    logBridge(`开始${adopted ? "接管并发送" : "第 " + nextRound + "/" + maxRounds + " 轮修订"} mode=${mode} model=${modelPlan.tier}(req=${modelPlan.requested},downgraded=${modelPlan.downgraded}) conv=${convId} budgetSec=${budgetSec}`, taskId, nextRound);
    const res = await runAxHelper(axArgs, { timeoutMs: 45000, rpcId });
    reviseJson = res.json;
    if (res.stderr?.trim()) {
      logBridge(`ax stderr: ${res.stderr}`, taskId, nextRound);
    }
    if (!reviseJson?.ok) {
      logBridge(`修订派发失败 code=${reviseJson?.code} msg=${reviseJson?.message}`, taskId, nextRound);
      return toolResult({ ...reviseJson, mode, taskId, round: nextRound, adopted }, true);
    }

    const nowDate = new Date();
    const now = formatIsoPlus8(nowDate);
    roundLease = createLease(budgetSec, nowDate);
    const recordToSave = adopted ? task : (loadTask(taskId) || task);
    recordToSave.mode = mode;
    recordToSave.workspaces = taskWorkspaces;
    recordToSave.conversationId = convId;
    if (reviseJson.conversationTitle) {
      recordToSave.conversationTitle = reviseJson.conversationTitle;
    }
    recordToSave.model = {
      requested: modelPlan.requested,
      tier: reviseJson.modelTier || modelPlan.tier,
      name: reviseJson.modelName || "",
      method: reviseJson.modelMethod || "",
      downgraded: Boolean(modelPlan.downgraded || reviseJson.modelDowngraded),
      reason: modelPlan.reason,
    };
    recordToSave.lease = roundLease;
    recordToSave.round = nextRound;
    recordToSave.status = "dispatched";
    recordToSave.updatedAt = now;
    recordToSave.history = Array.isArray(recordToSave.history) ? recordToSave.history : [];
    recordToSave.history.push({
      round: nextRound,
      type: adopted ? "adopt_revise" : "revise",
      promptFile,
      receiptPath,
      beforeLastReply: reviseJson.beforeLastReply || "",
      selectMethod: reviseJson.selectMethod,
      modelTier: reviseJson.modelTier || modelPlan.tier,
      modelName: reviseJson.modelName || "",
      modelMethod: reviseJson.modelMethod || "",
      modelDowngraded: Boolean(modelPlan.downgraded || reviseJson.modelDowngraded),
      stolen: Boolean(reviseJson.stolen),
      lease: roundLease,
      status: "dispatched",
      startedAt: now,
    });
    saveTask(recordToSave);
    logBridge(`修订派发成功 conv=${convId} mode=${mode} model=${recordToSave.model.tier}/${recordToSave.model.name || "-"} adopted=${adopted} selectMethod=${reviseJson.selectMethod || "-"} budgetSec=${budgetSec} stolen=${Boolean(reviseJson.stolen)}`, taskId, nextRound);
  } finally {
    releaseLock(lock.lockPath, lock.token);
  }

  if (waitSec > 0) {
    return waitForReceipt({
      taskId,
      round: nextRound,
      waitSec,
      receiptMaxChars: args?.receiptMaxChars,
      rpcId,
    });
  }

  return toolResult({
    ok: true,
    status: "dispatched",
    mode,
    taskId,
    adopted,
    round: nextRound,
    maxRounds,
    workspaces: taskWorkspaces,
    maxWaitSec,
    nextWaitSec: maxWaitSec,
    suggestedAction: "continue_wait",
    lease: summarizeLease(roundLease),
    model: {
      requested: modelPlan.requested,
      tier: reviseJson.modelTier || modelPlan.tier,
      name: reviseJson.modelName || "",
      method: reviseJson.modelMethod || "",
      downgraded: Boolean(modelPlan.downgraded || reviseJson.modelDowngraded),
      reason: modelPlan.reason,
    },
    conversationId: convId,
    receiptPath,
    selectMethod: reviseJson.selectMethod,
    stolen: Boolean(reviseJson.stolen),
    message: mode === "task"
      ? `已将第 ${nextRound}/${maxRounds} 轮修改意见发回对话 ${convId}，请调用 gemini_wait 轮询回执。`
      : `已将第 ${nextRound}/${maxRounds} 轮追问发回对话 ${convId}，请调用 gemini_wait 获取结果。`,
  });
}

const SCHEMA_MAX_WAIT_SEC = getMaxWaitSec();

export const TOOLS = [
  {
    name: "gemini_status",
    description:
      "检查 macOS Gemini 桌面端进程、辅助功能权限、当前忙/闲状态、模式（task/chat）、已挂载项目文件夹芯片、侧边栏 topConversations（前 30）与 notebooks（前 40）、互斥锁状态及近期协作任务。",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "gemini_dispatch",
    description:
      "在 Gemini 桌面端发起无抢焦点请求。支持 4 种模式：'task'（默认，任务模式改代码并挂预授权项目文件夹，收文件回执）、'chat'（普通对话，免挂文件夹，返回正文）、'image'（生图，零弹窗复制原图并保存 PNG 到 ~/Downloads/agy-gemini-images/ 返回路径）、'notebook'（切入指定 Gemini Notebook 基于来源提问并返回正文）。",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string", description: "需求说明（task）、提问内容（chat/notebook）或生图提示词（image）。" },
        mode: {
          type: "string",
          enum: ["task", "chat", "image", "notebook"],
          description: "模式：'task'（默认）| 'chat' | 'image' | 'notebook'。",
        },
        model: {
          type: "string",
          enum: ["auto", "fast", "deep", "complex", "keep"],
          description: "模型档位：'auto'（默认；task 默认第 1 档 fast/氦，文本像方案/审查/调研/分析类默认第 2 档 deep/Neon；Pro 及以下封顶第 2 档，禁选第 3 档）、'fast'（日常/轻量）、'deep'（深入分析/常规开发）、'complex'（复杂编程，仅 GEMINI_BRIDGE_PLAN=ultra 或 GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL=1 时生效，否则自动降级 deep）、'keep'（保持当前）。",
        },
        workspace: { type: "string", description: "mode='task' 时主项目目录绝对路径（须已在 Gemini 预授权列表中授权过一次）；仅传 workspaces 时可省略。" },
        workspaces: {
          type: "array",
          items: { type: "string" },
          description: "可选：多项目同时挂载的目录绝对路径数组（与 workspace 自动合并去重；每一项都须已在 Gemini 预授权）。",
        },
        notebook: { type: "string", description: "mode='notebook' 时必填：笔记本 ID（如 notebooks/<uuid>）或标题，可从 gemini_status.gemini.notebooks 获取。" },
        conversationId: { type: "string", description: "可选：长任务复用已有对话继续派单（不新建对话；从上次 dispatch/status 的 conversationId 取；mode='notebook' 不支持）。复用会切到该对话并按其模式继续，task 模式需传全量 workspaces（否则目录同步会摘掉未列目录）；新 taskId 独立计 round/maxRounds/budget。" },
        taskId: { type: "string", description: "可选自定义任务 ID（仅字母/数字/_/-，最长 48 字符，不可与已有任务重复）。" },
        budgetSec: {
          type: "integer",
          minimum: MIN_LEASE_BUDGET_SEC,
          maximum: MAX_LEASE_BUDGET_SEC,
          description: "可选：本轮任务总预算秒数（默认按模式兜底：chat/image 180s、notebook 240s、task 600s；建议由主 Agent 按任务规模显式预估传入，参考 SKILL.md）；超时仍活跃会自动续租。",
        },
        waitSec: {
          type: "integer",
          minimum: 0,
          maximum: SCHEMA_MAX_WAIT_SEC,
          description: `可选派单后单次切片轮询秒数（默认 0 立即返回；受 GEMINI_BRIDGE_MAX_WAIT_SEC 约束，当前上限 ${SCHEMA_MAX_WAIT_SEC}s）。超时未完成会返回 status='pending' 与 lease 续租状态，请继续调 gemini_wait，切勿重发。`,
        },
        maxRounds: {
          type: "integer",
          minimum: 1,
          maximum: MAX_MAX_ROUNDS,
          description: "最大修订轮次上限（默认 5，上限 50）。",
        },
        receiptMaxChars: {
          type: "integer",
          minimum: 500,
          maximum: 100000,
          description: "回执/回复正文截断上限（默认 6000 字符）。",
        },
      },
      required: ["task"],
      additionalProperties: false,
    },
  },
  {
    name: "gemini_wait",
    description:
      "获取指定 taskId 的执行结果（单次切片受 GEMINI_BRIDGE_MAX_WAIT_SEC 约束）：未完成时返回 status='pending' 与 lease 续租信息（大任务活跃会自动续租，请循环继续等待而非重发）。task 模式轮询回执文件；chat/notebook 模式持短锁按 conversationId/notebook 校验切回返回正文；image 模式自动切回保存 PNG 返回 images 列表。",
    inputSchema: {
      type: "object",
      properties: {
        taskId: { type: "string", description: "gemini_dispatch 返回的任务 ID。" },
        round: { type: "integer", minimum: 1, description: "可选轮次号（默认当前轮次）。" },
        waitSec: {
          type: "integer",
          minimum: 0,
          maximum: SCHEMA_MAX_WAIT_SEC,
          description: `单次轮询秒数（默认 ${Math.min(30, SCHEMA_MAX_WAIT_SEC)}，当前上限 ${SCHEMA_MAX_WAIT_SEC}s；短超时宿主建议设 GEMINI_BRIDGE_MAX_WAIT_SEC=30）。`,
        },
        receiptMaxChars: {
          type: "integer",
          minimum: 500,
          maximum: 100000,
          description: "回执/回复正文截断上限（默认 6000 字符）。",
        },
      },
      required: ["taskId"],
      additionalProperties: false,
    },
  },
  {
    name: "gemini_revise",
    description:
      "将审查意见或追问发回同一 Gemini 对话（通过侧边栏 sidebar.conversation.c_* ID 切回）；支持传 taskId 续接，或传 conversationId + workspace 直接接管手动打开的已有对话（默认以 task 模式建档）；不支持 notebook 模式；达到 maxRounds（默认 5，上限 50）则拒绝。",
    inputSchema: {
      type: "object",
      properties: {
        taskId: { type: "string", description: "原任务 ID（续接已有任务时必填；接管已有对话时可选作自定义任务 ID）。" },
        conversationId: { type: "string", description: "可选：接管手动打开的 Gemini 对话时传侧边栏 ID（如 c_0123456789abcdef 或 sidebar.conversation.c_xxx，可从 gemini_status 的 topConversations 获取）。" },
        workspace: { type: "string", description: "接管已有对话时必填：主项目/worktree 目录绝对路径。" },
        workspaces: {
          type: "array",
          items: { type: "string" },
          description: "可选：接管已有对话时的多目录绝对路径数组（与 workspace 合并去重）。",
        },
        feedback: { type: "string", description: "审查发现的问题与具体修改要求（或 chat/image 模式追问内容）。" },
        model: {
          type: "string",
          enum: ["auto", "fast", "deep", "complex", "keep"],
          description: "可选模型档位（续接默认 'keep'，接管默认 'auto'）；Pro 及以下默认封顶第 2 档。",
        },
        budgetSec: {
          type: "integer",
          minimum: MIN_LEASE_BUDGET_SEC,
          maximum: MAX_LEASE_BUDGET_SEC,
          description: "可选：本轮修订任务总预算秒数（超时仍活跃会自动续租）。",
        },
        maxRounds: {
          type: "integer",
          minimum: 1,
          maximum: MAX_MAX_ROUNDS,
          description: "仅接管新建任务记录时生效：最大修订轮次上限（默认 5，上限 50）。",
        },
        waitSec: {
          type: "integer",
          minimum: 0,
          maximum: SCHEMA_MAX_WAIT_SEC,
          description: `可选发送后单次切片轮询秒数（默认 0 立即返回；当前上限 ${SCHEMA_MAX_WAIT_SEC}s）。超时未完成返回 pending 与 lease 续租信息。`,
        },
        receiptMaxChars: {
          type: "integer",
          minimum: 500,
          maximum: 100000,
          description: "回执/回复正文截断上限（默认 6000 字符）。",
        },
      },
      required: ["feedback"],
      additionalProperties: false,
    },
  },
];

function sendRpc(obj) {
  process.stdout.write(`${JSON.stringify(obj)}\n`);
}

function isPlainObject(val) {
  return Boolean(val) && typeof val === "object" && !Array.isArray(val);
}

export async function handleRpc(msg, writer = sendRpc) {
  let id = null;
  try {
    if (!isPlainObject(msg) || msg.jsonrpc !== "2.0" || typeof msg.method !== "string") {
      return writer({ jsonrpc: "2.0", id: msg?.id ?? null, error: { code: -32600, message: "Invalid Request: expected JSON-RPC 2.0 object with string method" } });
    }
    id = msg.id ?? null;
    const { method, params } = msg;

    if (method === "notifications/cancelled") {
      const targetId = params?.requestId;
      if (targetId !== undefined && targetId !== null) {
        const ctx = activeRequests.get(targetId);
        if (ctx) {
          ctx.aborted = true;
          for (const child of ctx.children) {
            try {
              child.kill("SIGTERM");
            } catch {
              // 忽略
            }
          }
        }
      }
      return;
    }
    if (method === "notifications/initialized" || msg.id === undefined) return;

    if (method === "initialize") {
      const clientVer = params?.protocolVersion;
      const negotiated = SUPPORTED_PROTOCOL_VERSIONS.has(clientVer) ? clientVer : "2024-11-05";
      return writer({
        jsonrpc: "2.0",
        id,
        result: {
          protocolVersion: negotiated,
          capabilities: { tools: {} },
          serverInfo: { name: "agy-gemini-bridge", version: "0.1.48" },
        },
      });
    }
    if (method === "ping") {
      return writer({ jsonrpc: "2.0", id, result: {} });
    }
    if (method === "tools/list") {
      return writer({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
    }
    if (method === "tools/call") {
      const name = params?.name;
      const rawArgs = params?.arguments;
      if (rawArgs !== undefined && !isPlainObject(rawArgs)) {
        return writer({ jsonrpc: "2.0", id, error: { code: -32602, message: "Invalid params: arguments must be an object" } });
      }
      const args = rawArgs || {};
      const reqCtx = { aborted: false, children: new Set() };
      activeRequests.set(id, reqCtx);
      try {
        let result;
        if (name === "gemini_status") result = await handleStatus(args, id);
        else if (name === "gemini_dispatch") result = await handleDispatch(args, id);
        else if (name === "gemini_wait") result = await handleWait(args, id);
        else if (name === "gemini_revise") result = await handleRevise(args, id);
        else {
          return writer({ jsonrpc: "2.0", id, error: { code: -32601, message: `Unknown tool: ${name}` } });
        }
        return writer({ jsonrpc: "2.0", id, result });
      } finally {
        activeRequests.delete(id);
      }
    }
    return writer({ jsonrpc: "2.0", id, error: { code: -32601, message: `Method not found: ${method}` } });
  } catch (err) {
    return writer({
      jsonrpc: "2.0",
      id,
      error: { code: -32000, message: err?.message || String(err) },
    });
  }
}

function cleanupAndExit(code = 0) {
  for (const child of activeChildren) {
    try {
      child.kill("SIGTERM");
    } catch {
      // 忽略
    }
  }
  for (const [lockPath, token] of heldLocks.entries()) {
    releaseLock(lockPath, token);
  }
  process.exit(code);
}

function parseCliFlags(argv) {
  const flags = {};
  const multiFlags = {};
  const pushFlag = (name, val) => {
    flags[name] = val;
    if (!Array.isArray(multiFlags[name])) multiFlags[name] = [];
    multiFlags[name].push(val);
  };
  for (let i = 1; i < argv.length; i++) {
    const k = argv[i];
    if (k.startsWith("--")) {
      const body = k.slice(2);
      const eq = body.indexOf("=");
      if (eq !== -1) {
        pushFlag(body.slice(0, eq), body.slice(eq + 1));
      } else if (i + 1 < argv.length) {
        pushFlag(body, argv[++i]);
      } else {
        pushFlag(body, "true");
      }
    }
  }
  return { flags, multiFlags };
}

async function runCli(argv) {
  const cmd = argv[0];
  const { flags, multiFlags } = parseCliFlags(argv);
  const wsList = multiFlags.workspace || [];
  let res;
  if (cmd === "--status") {
    res = await handleStatus();
  } else if (cmd === "--dispatch") {
    res = await handleDispatch({
      mode: flags.mode,
      model: flags.model,
      task: flags.task,
      workspace: wsList[0],
      workspaces: wsList.length > 1 ? wsList.slice(1) : undefined,
      notebook: flags.notebook,
      conversationId: flags["conversation-id"],
      taskId: flags["task-id"],
      budgetSec: flags.budget,
      waitSec: flags.wait,
      maxRounds: flags["max-rounds"],
    });
  } else if (cmd === "--wait") {
    res = await handleWait({
      taskId: flags["task-id"],
      round: flags.round,
      waitSec: flags.wait,
    });
  } else if (cmd === "--revise") {
    res = await handleRevise({
      taskId: flags["task-id"],
      conversationId: flags["conversation-id"],
      workspace: wsList[0],
      workspaces: wsList.length > 1 ? wsList.slice(1) : undefined,
      model: flags.model,
      feedback: flags.feedback,
      budgetSec: flags.budget,
      maxRounds: flags["max-rounds"],
      waitSec: flags.wait,
    });
  } else {
    console.error("用法: node src/server.mjs [--status | --dispatch [--mode task|chat|image|notebook] --task <text> [--workspace <dir>]... [--notebook <id|name>] [--conversation-id <c_xxx>] [--task-id <id>] [--budget <sec>] [--wait <sec>] [--max-rounds <n>] | --wait --task-id <id> [--round <n>] [--wait <sec>] | --revise [--task-id <id>] [--conversation-id <c_xxx> --workspace <dir>...] --feedback <text> [--budget <sec>] [--wait <sec>] [--max-rounds <n>]]");
    process.exit(2);
  }
  process.stdout.write(`${res.content[0].text}\n`, () => process.exit(res.isError ? 1 : 0));
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === path.resolve(__filename);
if (isMain) {
  const cliArgs = process.argv.slice(2);
  if (cliArgs.length > 0) {
    process.on("SIGINT", () => cleanupAndExit(130));
    process.on("SIGTERM", () => cleanupAndExit(143));
    runCli(cliArgs);
  } else {
    // 严格保持 stdout 只输出 JSON-RPC 帧
    console.log = (...a) => console.error(...a);
    let shuttingDown = false;
    let stdinClosed = false;
    const inFlight = new Set();
    const maybeExit = () => {
      if (shuttingDown) return;
      if (stdinClosed && inFlight.size === 0) {
        shuttingDown = true;
        // 排空 stdout 缓冲（防止 >64KB 大载荷在 stdin 关闭后被截断）
        process.stdout.write("", () => cleanupAndExit(0));
      }
    };
    const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
    rl.on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      try {
        const p = Promise.resolve(handleRpc(JSON.parse(trimmed))).finally(() => {
          inFlight.delete(p);
          maybeExit();
        });
        inFlight.add(p);
      } catch (err) {
        sendRpc({ jsonrpc: "2.0", id: null, error: { code: -32700, message: `Parse error: ${err.message}` } });
      }
    });
    rl.on("close", () => {
      stdinClosed = true;
      maybeExit();
    });
    process.stdin.on("end", () => {
      stdinClosed = true;
      maybeExit();
    });
    process.on("SIGINT", () => cleanupAndExit(130));
    process.on("SIGTERM", () => cleanupAndExit(143));
  }
}
