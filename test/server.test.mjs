import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "agy-gemini-bridge-test-"));
const stateDir = path.join(tmpRoot, "state");
const receiptsDir = path.join(tmpRoot, "receipts");
const imagesDir = path.join(tmpRoot, "images");
const missingAx = path.join(tmpRoot, "missing-ax");
process.env.GEMINI_BRIDGE_STATE_DIR = stateDir;
process.env.GEMINI_BRIDGE_RECEIPTS_DIR = receiptsDir;
process.env.GEMINI_BRIDGE_IMAGES_DIR = imagesDir;
process.env.GEMINI_BRIDGE_AX_BIN = missingAx;

const mod = await import("../src/server.mjs");

function makeMockAx(name, scriptBody) {
  const p = path.join(tmpRoot, name);
  fs.writeFileSync(p, `#!/usr/bin/env node\n${scriptBody}\n`, { mode: 0o755 });
  return p;
}

test.after(() => {
  fs.rmSync(tmpRoot, { recursive: true, force: true });
});

test("sanitizeTaskId, isValidStrictTaskId & formatIsoPlus8", () => {
  assert.equal(mod.sanitizeTaskId("  my task/01!! "), "my_task_01");
  assert.match(mod.sanitizeTaskId(""), /^gm_\d{8}_\d{6}_[0-9a-f]{4}$/);
  assert.equal(mod.isValidStrictTaskId("ok_task-123"), true);
  assert.equal(mod.isValidStrictTaskId("../escape"), false);
  assert.equal(mod.isValidStrictTaskId("a/b"), false);
  assert.match(mod.formatIsoPlus8(new Date("2026-12-21T04:00:00Z")), /^2026-12-21T12:00:00\+08:00$/);
});

test("validateWorkspace rejects missing path and file", () => {
  assert.equal(mod.validateWorkspace("").ok, false);
  assert.equal(mod.validateWorkspace(path.join(tmpRoot, "nope")).ok, false);
  const f = path.join(tmpRoot, "file.txt");
  fs.writeFileSync(f, "hi");
  assert.equal(mod.validateWorkspace(f).ok, false);
  assert.equal(mod.validateWorkspace(tmpRoot).ok, true);
  assert.equal(mod.validateWorkspace("relative/path").ok, false);
});

test("acquireLock blocks live pid, reclaims dead pid, and protects foreign token", () => {
  const first = mod.acquireLock("t1");
  assert.equal(first.ok, true);
  const blocked = mod.acquireLock("t2");
  assert.equal(blocked.ok, false);
  assert.equal(blocked.code, "bridge_busy");
  // 错误 token 不能释放当前活锁
  mod.releaseLock(first.lockPath, "wrong-token");
  assert.equal(fs.existsSync(first.lockPath), true);
  mod.releaseLock(first.lockPath, first.token);
  assert.equal(fs.existsSync(first.lockPath), false);

  // 写入不存在的死 pid，模拟崩溃遗留锁
  fs.mkdirSync(stateDir, { recursive: true });
  fs.writeFileSync(first.lockPath, JSON.stringify({ pid: 999999, token: "dead", taskId: "stale" }));
  const reclaimed = mod.acquireLock("t3");
  assert.equal(reclaimed.ok, true);
  mod.releaseLock(reclaimed.lockPath, reclaimed.token);

  // 损坏锁文件不应被 releaseLock 误删
  fs.writeFileSync(first.lockPath, "{not json");
  mod.releaseLock(first.lockPath, "any");
  assert.equal(fs.existsSync(first.lockPath), true);
  // 但 acquireLock 可通过二级锁安全回收损坏锁
  const recCorrupt = mod.acquireLock("t4");
  assert.equal(recCorrupt.ok, true);
  mod.releaseLock(recCorrupt.lockPath, recCorrupt.token);
});

test("task persistence and revise maxRounds / notebook / path-traversal guards", async () => {
  const taskId = "test_max_rounds";
  mod.saveTask({
    taskId,
    mode: "task",
    workspace: tmpRoot,
    conversationId: "c_fake123",
    round: 5,
    maxRounds: 5,
    status: "done",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [],
  });
  assert.equal(mod.loadTask(taskId).conversationId, "c_fake123");

  const res = await mod.handleRevise({ taskId, feedback: "再来一轮" });
  assert.equal(res.isError, true);
  assert.equal(JSON.parse(res.content[0].text).code, "max_rounds_reached");
  // 不覆写原终态 done
  assert.equal(mod.loadTask(taskId).status, "done");

  const missing = await mod.handleRevise({ taskId: "no_such_task", feedback: "x" });
  assert.equal(missing.isError, true);
  assert.equal(JSON.parse(missing.content[0].text).code, "task_not_found");

  // 路径穿越直接拒绝
  const trav = await mod.handleRevise({ taskId: "../../../etc/passwd", feedback: "x" });
  assert.equal(trav.isError, true);
  assert.equal(JSON.parse(trav.content[0].text).code, "invalid_task_id");

  // 已有任务传非法 conversationId 不清空原有 ID
  mod.saveTask({
    taskId: "test_keep_conv",
    mode: "task",
    workspace: tmpRoot,
    conversationId: "c_keep999",
    round: 1,
    maxRounds: 5,
    status: "done",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [],
  });
  const badOverride = await mod.handleRevise({ taskId: "test_keep_conv", conversationId: "../bad", feedback: "x" });
  assert.equal(badOverride.isError, true);
  assert.equal(JSON.parse(badOverride.content[0].text).code, "invalid_conversation_id");
  assert.equal(mod.loadTask("test_keep_conv").conversationId, "c_keep999");

  // notebook 禁止 revise
  mod.saveTask({
    taskId: "test_nb_no_revise",
    mode: "notebook",
    notebook: { id: "notebooks/1", desc: "demo" },
    round: 1,
    maxRounds: 5,
    status: "done",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [],
  });
  const nbRev = await mod.handleRevise({ taskId: "test_nb_no_revise", feedback: "再问一次" });
  assert.equal(nbRev.isError, true);
  assert.equal(JSON.parse(nbRev.content[0].text).code, "unsupported_mode");
});

test("normalizeConversationId & adopt-mode revise validation + mock E2E", async () => {
  assert.equal(mod.normalizeConversationId("sidebar.conversation.c_abc123"), "c_abc123");
  assert.equal(mod.normalizeConversationId("c_abc_123-xyz"), "c_abc_123-xyz");
  assert.equal(mod.normalizeConversationId("../bad"), "");
  assert.equal(mod.normalizeConversationId("a"), "");

  const noIds = await mod.handleRevise({ feedback: "请改" });
  assert.equal(noIds.isError, true);
  assert.equal(JSON.parse(noIds.content[0].text).code, "invalid_args");

  const badConv = await mod.handleRevise({ conversationId: "../escape", workspace: tmpRoot, feedback: "请改" });
  assert.equal(badConv.isError, true);
  assert.equal(JSON.parse(badConv.content[0].text).code, "invalid_conversation_id");

  const noWs = await mod.handleRevise({ conversationId: "c_manual123", feedback: "请改" });
  assert.equal(noWs.isError, true);
  assert.equal(JSON.parse(noWs.content[0].text).code, "invalid_workspace");

  // 失败时不落盘脏记录
  const adoptFail = await mod.handleRevise({
    taskId: "adopt_should_not_persist",
    conversationId: "sidebar.conversation.c_manual123",
    workspace: tmpRoot,
    feedback: "请改",
  });
  assert.equal(adoptFail.isError, true);
  assert.equal(JSON.parse(adoptFail.content[0].text).code, "ax_bin_missing");
  assert.equal(mod.loadTask("adopt_should_not_persist"), null);

  // Mock 成功接管并校验 mode === "task"、prompt 含回执协议与禁止提交限制
  const promptDump = path.join(tmpRoot, "captured-adopt-prompt.txt");
  const mockAx = makeMockAx("mock-ax-adopt.mjs", `
    import fs from "node:fs";
    const args = process.argv.slice(2);
    if (args[0] === "revise") {
      const pi = args.indexOf("--prompt-file");
      fs.copyFileSync(args[pi + 1], ${JSON.stringify(promptDump)});
      console.log(JSON.stringify({ ok: true, selectMethod: "AXRow.AXSelected", conversationTitle: "Demo", stolen: false, beforeLastReply: "" }));
    } else {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false }));
    }
  `);
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const adoptOk = await mod.handleRevise({
      taskId: "adopt_ok_case",
      conversationId: "sidebar.conversation.c_manual123",
      workspace: tmpRoot,
      feedback: "修复边界问题",
    });
    assert.equal(adoptOk.isError, false);
    const body = JSON.parse(adoptOk.content[0].text);
    assert.equal(body.mode, "task");
    assert.equal(body.adopted, true);
    assert.ok(body.receiptPath);
    assert.equal(mod.loadTask("adopt_ok_case").mode, "task");
    const sentPrompt = fs.readFileSync(promptDump, "utf8");
    assert.match(sentPrompt, /回执：写入/);
    assert.match(sentPrompt, /修复边界问题/);
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("handleDispatch validates mode, notebook, workspace, and duplicate taskId", async () => {
  const badMode = await mod.handleDispatch({ mode: "bogus", task: "hi" });
  assert.equal(badMode.isError, true);
  assert.equal(JSON.parse(badMode.content[0].text).code, "invalid_args");

  const missingNb = await mod.handleDispatch({ mode: "notebook", task: "总结" });
  assert.equal(missingNb.isError, true);
  assert.equal(JSON.parse(missingNb.content[0].text).code, "invalid_args");

  const missingWsTask = await mod.handleDispatch({ mode: "task", task: "写代码" });
  assert.equal(missingWsTask.isError, true);
  assert.equal(JSON.parse(missingWsTask.content[0].text).code, "invalid_workspace");

  const badId = await mod.handleDispatch({ mode: "chat", task: "hi", taskId: "../bad" });
  assert.equal(badId.isError, true);
  assert.equal(JSON.parse(badId.content[0].text).code, "invalid_task_id");

  const dup = await mod.handleDispatch({ mode: "task", task: "覆盖测试", workspace: tmpRoot, taskId: "test_max_rounds" });
  assert.equal(dup.isError, true);
  assert.equal(JSON.parse(dup.content[0].text).code, "task_exists");

  // chat 与 image 不强制要求 workspace，且缺 axBin 时 isError 必为 true
  const chatRes = await mod.handleDispatch({ mode: "chat", task: "你好" });
  assert.equal(chatRes.isError, true);
  assert.equal(JSON.parse(chatRes.content[0].text).code, "ax_bin_missing");
  const imgRes = await mod.handleDispatch({ mode: "image", task: "蓝色圆点" });
  assert.equal(imgRes.isError, true);
  assert.equal(JSON.parse(imgRes.content[0].text).code, "ax_bin_missing");
});

test("gemini_wait reads receipt, handles pending/invalid, and surfaces image_save_failed", async () => {
  const taskId = "test_wait_ok";
  mod.saveTask({
    taskId,
    mode: "task",
    workspace: tmpRoot,
    conversationId: "c_wait1",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched" }],
  });
  const rp = mod.receiptFilePath(taskId, 1);
  fs.mkdirSync(path.dirname(rp), { recursive: true });
  fs.writeFileSync(rp, "已完成 test_wait_ok\n改动：foo.swift");

  const okRes = await mod.handleWait({ taskId, waitSec: 0 });
  assert.equal(okRes.isError, false);
  const okBody = JSON.parse(okRes.content[0].text);
  assert.equal(okBody.status, "done");
  assert.match(okBody.receipt, /已完成 test_wait_ok/);
  assert.equal(mod.loadTask(taskId).status, "done");

  const pendingRes = await mod.handleWait({ taskId: "test_wait_pending", waitSec: 0 });
  assert.equal(pendingRes.isError, false);
  assert.equal(JSON.parse(pendingRes.content[0].text).status, "pending");

  const badRes = await mod.handleWait({ taskId: "../escape", waitSec: 0 });
  assert.equal(badRes.isError, true);
  assert.equal(JSON.parse(badRes.content[0].text).code, "invalid_task_id");

  // Mock image 模式：检测到图片卡片但 save-images 返回空 -> 必报 image_save_failed
  const imgFailTask = "test_img_fail";
  mod.saveTask({
    taskId: imgFailTask,
    mode: "image",
    conversationId: "c_img1",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched", beforeLastReply: "" }],
  });
  const mockImgAx = makeMockAx("mock-ax-img.mjs", `
    const cmd = process.argv[2];
    if (cmd === "status") {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false }));
    } else if (cmd === "last-reply") {
      console.log(JSON.stringify({ ok: true, lastReply: "", imageCardCount: 1 }));
    } else if (cmd === "save-images") {
      console.log(JSON.stringify({ ok: false, code: "image_save_failed", count: 0, images: [], errors: ["copy failed"] }));
    }
  `);
  process.env.GEMINI_BRIDGE_AX_BIN = mockImgAx;
  try {
    const failRes = await mod.handleWait({ taskId: imgFailTask, waitSec: 9 });
    assert.equal(failRes.isError, true);
    assert.equal(JSON.parse(failRes.content[0].text).code, "image_save_failed");
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("chat revise returns null receiptPath and prevents stale reply reuse", async () => {
  const mockAx = makeMockAx("mock-ax-chat.mjs", `
    const cmd = process.argv[2];
    if (cmd === "revise") {
      console.log(JSON.stringify({ ok: true, selectMethod: "already_selected", conversationTitle: "Chat", stolen: false, beforeLastReply: "旧回复" }));
    } else if (cmd === "status") {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false }));
    } else if (cmd === "last-reply") {
      console.log(JSON.stringify({ ok: true, lastReply: "旧回复", imageCardCount: 0 }));
    }
  `);
  mod.saveTask({
    taskId: "test_chat_rev",
    mode: "chat",
    conversationId: "c_chat1",
    round: 1,
    maxRounds: 5,
    status: "done",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "done" }],
  });
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const revRes = await mod.handleRevise({ taskId: "test_chat_rev", feedback: "追问一下" });
    assert.equal(revRes.isError, false);
    const body = JSON.parse(revRes.content[0].text);
    assert.equal(body.receiptPath, null);
    assert.match(body.message, /获取结果/);

    // lastReply 仍是「旧回复」且未见过 busy -> 必须保持 pending，不能误判 done
    const wRes = await mod.handleWait({ taskId: "test_chat_rev", waitSec: 6 });
    assert.equal(wRes.isError, false);
    assert.equal(JSON.parse(wRes.content[0].text).status, "pending");
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("selectModelTier routes by difficulty and caps complex for Pro or below", () => {
  assert.equal(mod.selectModelTier({ mode: "image", text: "画一个图标", allowComplex: false }).tier, "fast");
  assert.equal(mod.selectModelTier({ mode: "notebook", text: "总结", allowComplex: false }).tier, "deep");
  assert.equal(mod.selectModelTier({ mode: "chat", text: "今天星期几", allowComplex: false }).tier, "fast");
  assert.equal(mod.selectModelTier({ mode: "chat", text: "做一次全仓架构安全审计", allowComplex: false }).tier, "deep");
  assert.equal(mod.selectModelTier({ mode: "task", text: "只改注释", allowComplex: false }).tier, "fast");
  assert.equal(mod.selectModelTier({ mode: "task", text: "实现登录按钮", allowComplex: false }).tier, "fast");
  assert.equal(mod.selectModelTier({ mode: "task", text: "梳理依赖做分层解耦方案", allowComplex: false }).tier, "deep");
  assert.equal(mod.selectModelTier({ mode: "task", text: "审查这份 diff", allowComplex: false }).tier, "deep");
  assert.equal(mod.selectModelTier({ mode: "chat", text: "给个方案", allowComplex: false }).tier, "deep");
  assert.equal(mod.selectModelTier({ mode: "task", text: "重构多文件并发架构", allowComplex: false }).tier, "fast");

  // Pro 及以下：自动与显式请求 complex 均封顶 deep 且标记 downgraded
  const autoCap = mod.selectModelTier({ mode: "task", text: "审查并重构多文件并发架构方案", allowComplex: false });
  assert.equal(autoCap.tier, "deep");
  assert.equal(autoCap.downgraded, true);
  const expCap = mod.selectModelTier({ mode: "task", text: "hi", requestedModel: "complex", allowComplex: false });
  assert.equal(expCap.tier, "deep");
  assert.equal(expCap.downgraded, true);

  // Ultra 开启后：放行 complex
  const ultraAuto = mod.selectModelTier({ mode: "task", text: "审查并重构多文件并发架构方案", allowComplex: true });
  assert.equal(ultraAuto.tier, "complex");
  assert.equal(ultraAuto.downgraded, false);

  assert.equal(mod.selectModelTier({ requestedModel: "unknown" }).ok, false);
});

test("assessWindowMatch distinguishes match, mismatch, and unknown", () => {
  const taskA = { mode: "chat", conversationId: "c_a", conversationTitle: "A的任务，已固定" };
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "Gemini - A的任务" }, taskA), "match");
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "Gemini - B的任务" }, taskA), "mismatch");
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "" }, taskA), "unknown");
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "Gemini - A的任务" }, { mode: "chat", conversationId: "c_a" }), "unknown");

  // Gemini 自动改名后，优先采用 status.topConversations 中同 conversationId 的最新标题，避免假阳性 windowSwitchedAway
  const renamedStatus = {
    ok: true,
    hasWindow: true,
    windowTitle: "Gemini - 乘法运算确认",
    topConversations: [{ id: "c_a", desc: "乘法运算确认", pinned: false }],
  };
  assert.equal(mod.assessWindowMatch(renamedStatus, { mode: "chat", conversationId: "c_a", conversationTitle: "请计算9乘9" }), "match");
  assert.equal(mod.assessWindowMatch({ ...renamedStatus, windowTitle: "Gemini - 其他对话" }, { mode: "chat", conversationId: "c_a", conversationTitle: "请计算9乘9" }), "mismatch");

  const nbTask = { mode: "notebook", notebook: { id: "notebooks/1", desc: "参考库" } };
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "Gemini - 参考库" }, nbTask), "match");
  assert.equal(mod.assessWindowMatch({ ok: true, hasWindow: true, windowTitle: "Gemini - 其他笔记本" }, nbTask), "mismatch");

  // 实测回归：生成中侧边栏带中文引号与“，进行中”/英文状态尾缀时不能误判 mismatch
  assert.equal(mod.stripPinnedSuffix("“挂载目录验证任务”，进行中"), "挂载目录验证任务");
  assert.equal(mod.stripPinnedSuffix("“挂载目录验证任务”，进行中，已固定"), "挂载目录验证任务");
  assert.equal(mod.stripPinnedSuffix("\"Task Title\", in progress, pinned"), "Task Title");
  const inProgressStatus = {
    ok: true,
    hasWindow: true,
    windowTitle: "Gemini - 挂载目录验证任务",
    topConversations: [{ id: "c_prog", desc: "“挂载目录验证任务”，进行中", pinned: false }],
  };
  assert.equal(mod.assessWindowMatch(inProgressStatus, { mode: "task", conversationId: "c_prog", conversationTitle: "挂载目录验证任务" }), "match");
  assert.equal(mod.assessWindowMatch(inProgressStatus, { mode: "task", conversationId: "c_prog", conversationTitle: "“挂载目录验证任务”，进行中" }), "match");
});

test("concurrency isolation: chat wait switches back to its conversationId and never reads B", async () => {
  const logFile = path.join(tmpRoot, "ax-calls-chat-iso.jsonl");
  const mockAx = makeMockAx("mock-ax-chat-iso.mjs", `
    import fs from "node:fs";
    const args = process.argv.slice(2);
    fs.appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
    if (args[0] === "status") {
      // 模拟 B 已将窗口切走且当前空闲
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false, windowTitle: "Gemini - B的任务" }));
    } else if (args[0] === "last-reply") {
      const ci = args.indexOf("--conversation-id");
      const cid = ci >= 0 ? args[ci + 1] : "";
      if (cid === "c_taskA") {
        console.log(JSON.stringify({ ok: true, switched: true, conversationId: "c_taskA", conversationTitle: "A的任务", busy: false, lastReply: "A的回复", imageCardCount: 0 }));
      } else {
        console.log(JSON.stringify({ ok: true, busy: false, lastReply: "B的回复", imageCardCount: 0 }));
      }
    }
  `);
  mod.saveTask({
    taskId: "iso_chat_a",
    mode: "chat",
    conversationId: "c_taskA",
    conversationTitle: "A的任务",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched", beforeLastReply: "" }],
  });
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleWait({ taskId: "iso_chat_a", waitSec: 9 });
    assert.equal(res.isError, false);
    const body = JSON.parse(res.content[0].text);
    assert.equal(body.status, "done");
    assert.equal(body.reply, "A的回复");
    const calls = fs.readFileSync(logFile, "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const replyCalls = calls.filter((c) => c[0] === "last-reply");
    assert.ok(replyCalls.length >= 2);
    for (const c of replyCalls) {
      assert.deepEqual(c, ["last-reply", "--conversation-id", "c_taskA"]);
    }
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("concurrency isolation: image wait passes --conversation-id to both last-reply and save-images", async () => {
  const logFile = path.join(tmpRoot, "ax-calls-img-iso.jsonl");
  const fakePng = path.join(imagesDir, "iso_img_a_r1_img_0.png");
  const mockAx = makeMockAx("mock-ax-img-iso.mjs", `
    import fs from "node:fs";
    const args = process.argv.slice(2);
    fs.appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
    if (args[0] === "status") {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false, windowTitle: "Gemini - B的任务" }));
    } else if (args[0] === "last-reply") {
      console.log(JSON.stringify({ ok: true, switched: true, conversationId: "c_imgA", busy: false, lastReply: "", imageCardCount: 1 }));
    } else if (args[0] === "save-images") {
      console.log(JSON.stringify({ ok: true, switched: false, conversationId: "c_imgA", count: 1, images: [{ path: ${JSON.stringify(fakePng)}, width: 100, height: 100, bytes: 123 }] }));
    }
  `);
  mod.saveTask({
    taskId: "iso_img_a",
    mode: "image",
    conversationId: "c_imgA",
    conversationTitle: "A的生图",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched", beforeLastReply: "" }],
  });
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleWait({ taskId: "iso_img_a", waitSec: 9 });
    assert.equal(res.isError, false);
    const body = JSON.parse(res.content[0].text);
    assert.equal(body.status, "done");
    assert.equal(body.images.length, 1);
    const calls = fs.readFileSync(logFile, "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const replyCalls = calls.filter((c) => c[0] === "last-reply");
    const saveCalls = calls.filter((c) => c[0] === "save-images");
    assert.ok(replyCalls.length >= 2);
    assert.ok(saveCalls.length === 1);
    for (const c of replyCalls) {
      assert.deepEqual(c, ["last-reply", "--conversation-id", "c_imgA"]);
    }
    assert.equal(saveCalls[0].includes("--conversation-id"), true);
    assert.equal(saveCalls[0][saveCalls[0].indexOf("--conversation-id") + 1], "c_imgA");
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("concurrency isolation: wait skips cleanly when short lock is held by another task", async () => {
  const held = mod.acquireLock("other_task_b");
  assert.equal(held.ok, true);
  const mockAx = makeMockAx("mock-ax-lock-skip.mjs", `
    const cmd = process.argv[2];
    if (cmd === "status") {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: false, windowTitle: "Gemini - A的任务" }));
    } else {
      console.log(JSON.stringify({ ok: true, busy: false, lastReply: "不应该被读到", imageCardCount: 0 }));
    }
  `);
  mod.saveTask({
    taskId: "iso_lock_a",
    mode: "chat",
    conversationId: "c_lockA",
    conversationTitle: "A的任务",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched", beforeLastReply: "" }],
  });
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleWait({ taskId: "iso_lock_a", waitSec: 7 });
    assert.equal(res.isError, false);
    const body = JSON.parse(res.content[0].text);
    assert.equal(body.status, "pending");
    assert.equal(body.lastError?.code, "bridge_busy");
  } finally {
    mod.releaseLock(held.lockPath, held.token);
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("concurrency isolation: task wait ignores foreign busy window and does not emit false no_receipt", async () => {
  const logFile = path.join(tmpRoot, "ax-calls-task-iso.jsonl");
  const mockAx = makeMockAx("mock-ax-task-iso.mjs", `
    import fs from "node:fs";
    const args = process.argv.slice(2);
    fs.appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
    if (args[0] === "status") {
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: true, windowTitle: "Gemini - B的任务" }));
    } else {
      console.log(JSON.stringify({ ok: true, busy: false, lastReply: "B的回复" }));
    }
  `);
  mod.saveTask({
    taskId: "iso_task_a",
    mode: "task",
    workspace: tmpRoot,
    conversationId: "c_taskIsoA",
    conversationTitle: "A的代码任务",
    round: 1,
    maxRounds: 5,
    status: "dispatched",
    createdAt: mod.formatIsoPlus8(),
    updatedAt: mod.formatIsoPlus8(),
    history: [{ round: 1, status: "dispatched", beforeLastReply: "" }],
  });
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleWait({ taskId: "iso_task_a", waitSec: 6 });
    assert.equal(res.isError, false);
    const body = JSON.parse(res.content[0].text);
    assert.equal(body.status, "pending");
    assert.equal(body.windowSwitchedAway, true);
    const calls = fs.readFileSync(logFile, "utf8").trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(calls.some((c) => c[0] === "last-reply"), false);
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("MCP JSON-RPC stdio protocol & >64KB UTF-8 payload drain", () => {
  const bigChinese = "中".repeat(30000); // ~90KB UTF-8 > 64KB 管道缓冲
  const mockBigAx = makeMockAx("mock-ax-big.mjs", `
    console.log(JSON.stringify({ ok: true, big: ${JSON.stringify(bigChinese)} }));
  `);
  const lines = [
    JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18" } }),
    JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
    JSON.stringify({ jsonrpc: "2.0", id: 2, method: "ping" }),
    JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/list" }),
    JSON.stringify({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "unknown_tool", arguments: {} } }),
    JSON.stringify({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "gemini_status", arguments: "not-an-object" } }),
    JSON.stringify({ jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "gemini_status", arguments: {} } }),
    "{bad json",
  ].join("\n") + "\n";

  const proc = spawnSync(process.execPath, [path.join(mod.ROOT_DIR, "src", "server.mjs")], {
    input: lines,
    encoding: "utf8",
    env: {
      ...process.env,
      GEMINI_BRIDGE_STATE_DIR: stateDir,
      GEMINI_BRIDGE_RECEIPTS_DIR: receiptsDir,
      GEMINI_BRIDGE_IMAGES_DIR: imagesDir,
      GEMINI_BRIDGE_AX_BIN: mockBigAx,
    },
  });
  assert.equal(proc.status, 0);
  const msgs = proc.stdout.trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(msgs.length, 7);
  assert.equal(msgs.find((m) => m.id === 1).result.serverInfo.name, "agy-gemini-bridge");
  assert.deepEqual(msgs.find((m) => m.id === 2).result, {});
  const toolNames = msgs.find((m) => m.id === 3).result.tools.map((t) => t.name).sort();
  assert.deepEqual(toolNames, ["gemini_dispatch", "gemini_revise", "gemini_status", "gemini_wait"]);
  assert.equal(msgs.find((m) => m.id === 4).error.code, -32601);
  assert.equal(msgs.find((m) => m.id === 5).error.code, -32602);
  const stBody = JSON.parse(msgs.find((m) => m.id === 6).result.content[0].text);
  assert.equal(stBody.gemini.big.length, 30000);
  assert.equal(stBody.gemini.big.includes("\uFFFD"), false);
  assert.equal(msgs.find((m) => m.id === null).error.code, -32700);
});

test("resolveWorkspaces deduplicates symlinks, validates arrays, and supports workspaces-only", () => {
  const dirA = path.join(tmpRoot, "ws-a");
  const dirB = path.join(tmpRoot, "ws-b");
  const linkA = path.join(tmpRoot, "ws-a-link");
  fs.mkdirSync(dirA, { recursive: true });
  fs.mkdirSync(dirB, { recursive: true });
  fs.symlinkSync(dirA, linkA);

  const ok = mod.resolveWorkspaces({ workspace: dirA, workspaces: [linkA, dirB, dirA] });
  assert.equal(ok.ok, true);
  assert.equal(ok.primary, dirA);
  assert.deepEqual(ok.list, [dirA, dirB]);

  const onlyArr = mod.resolveWorkspaces({ workspaces: [dirB, dirA] });
  assert.equal(onlyArr.ok, true);
  assert.equal(onlyArr.primary, dirB);
  assert.deepEqual(onlyArr.list, [dirB, dirA]);

  assert.equal(mod.resolveWorkspaces({ workspaces: "not-array" }).ok, false);
  assert.equal(mod.resolveWorkspaces({ workspaces: [""] }).ok, false);
  assert.equal(mod.resolveWorkspaces({ workspace: dirA, workspaces: [path.join(tmpRoot, "missing-ws")] }).ok, false);
});

test("buildDispatchPrompt & buildRevisePrompt list all workspaces and allow git worktree", () => {
  const dirA = path.join(tmpRoot, "proj-a");
  const dirB = path.join(tmpRoot, "proj-b");
  const p1 = mod.buildDispatchPrompt({
    taskId: "t_multi",
    round: 1,
    workspace: dirA,
    workspaces: [dirA, dirB],
    task: "同步改动两个仓库",
    receiptPath: path.join(receiptsDir, "r1.md"),
  });
  assert.match(p1, /已挂载目录（共 2 个/);
  assert.match(p1, /proj-a（主目录）/);
  assert.match(p1, /proj-b（附加目录）/);
  assert.match(p1, /允许在已挂载仓库创建的 git worktree/);
  assert.match(p1, /禁止直接修改原工作区/);
  assert.doesNotMatch(p1, /只允许修改上述目标目录内的文件/);

  const p2 = mod.buildRevisePrompt({
    taskId: "t_multi",
    round: 2,
    maxRounds: 5,
    workspace: dirA,
    workspaces: [dirA, dirB],
    feedback: "修复边界问题",
    receiptPath: path.join(receiptsDir, "r2.md"),
  });
  assert.match(p2, /已挂载目录（共 2 个/);
  assert.match(p2, /继续在上一轮同一 git worktree/);
  assert.match(p2, /禁止直接修改原工作区/);
});

test("maxRounds 上限 50、schema 与 prompt 规则共用单一真源", async () => {
  assert.equal(mod.safeBoundedInt(50, 5, 1, 50), 50);
  assert.equal(mod.safeBoundedInt(51, 5, 1, 50), 50);
  assert.equal(mod.receiptFilePath("t_rule", 2), path.join(receiptsDir, "t_rule", "r2.done.md"));

  const out = [];
  await mod.handleRpc({ jsonrpc: "2.0", id: 9001, method: "tools/list" }, (o) => out.push(o));
  const tools = out[0].result.tools;
  for (const name of ["gemini_dispatch", "gemini_revise"]) {
    const t = tools.find((x) => x.name === name);
    assert.equal(t.inputSchema.properties.maxRounds.maximum, 50, name + " schema maximum");
  }

  const dirA = path.join(tmpRoot, "rule-proj");
  fs.mkdirSync(dirA, { recursive: true });
  const receiptDir = path.join(tmpRoot, "rule-receipts");
  const p1 = mod.buildDispatchPrompt({ taskId: "t_rule", round: 1, workspace: dirA, workspaces: [dirA, receiptDir], task: "改代码", receiptPath: "/tmp/r1.md" });
  const p2 = mod.buildRevisePrompt({ taskId: "t_rule", round: 2, maxRounds: 50, workspace: dirA, workspaces: [dirA, receiptDir], feedback: "补齐", receiptPath: "/tmp/r2.md" });
  for (const p of [p1, p2]) {
    assert.match(p, /禁止直接修改原工作区/);
    assert.doesNotMatch(p, /git merge/);
    assert.doesNotMatch(p, /worktree remove/);
    assert.match(p, /git add \/ git commit/);
    assert.match(p, /不要执行 git push/);
    assert.match(p, /不得遗漏/);
    assert.match(p, /回执：写入/);
  }
  assert.match(p1, /基线 commit 与最新 commit hash/);
  assert.match(p1, /修改\/新增文件清单/);
  assert.match(p2, /基线 commit 与最新 commit hash/);
  assert.match(p2, /git log \/ diff --stat/);
  assert.match(p2, /审查反馈（问题描述/);
  const prevConn = process.env.GEMINI_BRIDGE_CONNECTOR;
  process.env.GEMINI_BRIDGE_CONNECTOR = "myconn";
  try {
    const p3 = mod.buildDispatchPrompt({ taskId: "t_conn", round: 1, workspace: dirA, workspaces: [dirA], task: "x", receiptPath: "/tmp/r3.md" });
    assert.match(p3, /myconn 连接器的 write_file/);
    assert.match(p3, /不行再用自带写入/);
  } finally {
    if (prevConn === undefined) delete process.env.GEMINI_BRIDGE_CONNECTOR;
    else process.env.GEMINI_BRIDGE_CONNECTOR = prevConn;
  }

  const mockAx = makeMockAx("mock-ax-max-rounds.mjs", `
    console.log(JSON.stringify({ ok: true, mode: "task", conversationId: "c_mr1", conversationTitle: "maxRounds", stolen: false, mountedFolders: [${JSON.stringify(dirA)}], folderCount: 1 }));
  `);
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleDispatch({ taskId: "test_max_rounds_clamp", mode: "task", workspace: dirA, task: "改代码", maxRounds: 99 });
    assert.equal(res.isError, false);
    assert.equal(mod.loadTask("test_max_rounds_clamp").maxRounds, 50);
    assert.equal(fs.statSync(path.join(receiptsDir, "test_max_rounds_clamp")).isDirectory(), true);
    // 回执目录自动附加且不重复（调用方显式带过也不再追加）
    assert.deepEqual(mod.loadTask("test_max_rounds_clamp").workspaces, [dirA, receiptsDir]);
    const res2 = await mod.handleDispatch({ taskId: "test_max_rounds_dedupe", mode: "task", workspace: dirA, workspaces: [receiptsDir], task: "改代码" });
    assert.equal(res2.isError, false);
    assert.deepEqual(mod.loadTask("test_max_rounds_dedupe").workspaces, [dirA, receiptsDir]);
    // prompt 标明回执目录归属
    assert.match(mod.buildDispatchPrompt({ taskId: "t_lbl", round: 1, workspace: dirA, workspaces: [dirA, receiptsDir], task: "改代码", receiptPath: "/tmp/r1.md" }), /receipts（回执目录/);
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("dispatch conversationId 复用已有对话（不新开）、非法值拒绝、notebook 拒绝", async () => {
  const dirA = path.join(tmpRoot, "reuse-proj");
  fs.mkdirSync(dirA, { recursive: true });
  const argDump = path.join(tmpRoot, "reuse-conv-args.json");
  const mockAx = makeMockAx("mock-ax-reuse-conv.mjs", `
    import fs from "node:fs";
    fs.writeFileSync(${JSON.stringify(argDump)}, JSON.stringify(process.argv.slice(2)));
    console.log(JSON.stringify({ ok: true, mode: "task", newChatMethod: "reused:already_selected", conversationId: "c_reuse123", conversationTitle: "长任务", stolen: false, mountedFolders: [${JSON.stringify(dirA)}], folderCount: 1 }));
  `);
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleDispatch({ taskId: "test_reuse_conv", mode: "task", workspace: dirA, task: "继续阶段 2", conversationId: "sidebar.conversation.c_reuse123" });
    assert.equal(res.isError, false);
    const args = JSON.parse(fs.readFileSync(argDump, "utf8"));
    const i = args.indexOf("--conversation-id");
    assert.ok(i >= 0);
    assert.equal(args[i + 1], "c_reuse123");
    const saved = mod.loadTask("test_reuse_conv");
    assert.equal(saved.conversationId, "c_reuse123");
    assert.equal(saved.conversationTitle, "长任务");

    const bad = await mod.handleDispatch({ taskId: "test_reuse_bad", mode: "task", workspace: dirA, task: "x", conversationId: "bad id!" });
    assert.equal(bad.isError, true);
    assert.equal(JSON.parse(bad.content[0].text).code, "invalid_conversation_id");

    const nb = await mod.handleDispatch({ taskId: "test_reuse_nb", mode: "notebook", notebook: "nb-1", task: "问", conversationId: "c_reuse123" });
    assert.equal(nb.isError, true);
    assert.equal(JSON.parse(nb.content[0].text).code, "invalid_args");
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("handleDispatch passes repeated --folder flags for multi-workspace tasks", async () => {
  const dirA = path.join(tmpRoot, "mf-a");
  const dirB = path.join(tmpRoot, "mf-b");
  fs.mkdirSync(dirA, { recursive: true });
  fs.mkdirSync(dirB, { recursive: true });
  const argDump = path.join(tmpRoot, "dispatch-multi-args.json");
  const mockAx = makeMockAx("mock-ax-multi-folder.mjs", `
    import fs from "node:fs";
    const args = process.argv.slice(2);
    fs.writeFileSync(${JSON.stringify(argDump)}, JSON.stringify(args));
    console.log(JSON.stringify({
      ok: true,
      mode: "task",
      folderMethod: "menu_sync:kept=0,added=2,removed=0",
      mountedFolders: [${JSON.stringify(dirA)}, ${JSON.stringify(dirB)}],
      folderCount: 2,
      conversationId: "c_multi1",
      conversationTitle: "多目录测试",
      stolen: false
    }));
  `);
  process.env.GEMINI_BRIDGE_AX_BIN = mockAx;
  try {
    const res = await mod.handleDispatch({
      taskId: "test_multi_ws",
      mode: "task",
      workspace: dirA,
      workspaces: [dirB],
      task: "检查两个项目接口契约",
    });
    assert.equal(res.isError, false);
    const body = JSON.parse(res.content[0].text);
    assert.deepEqual(body.workspaces, [dirA, dirB, receiptsDir]);
    assert.equal(body.workspace, dirA);
    assert.equal(body.lease.budgetSec, 600);
    const captured = JSON.parse(fs.readFileSync(argDump, "utf8"));
    const folders = [];
    for (let i = 0; i < captured.length; i++) {
      if (captured[i] === "--folder") folders.push(captured[i + 1]);
    }
    assert.deepEqual(folders, [dirA, dirB, receiptsDir]);
    assert.deepEqual(mod.loadTask("test_multi_ws").workspaces, [dirA, dirB, receiptsDir]);
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
  }
});

test("GEMINI_BRIDGE_MAX_WAIT_SEC, budget estimation, and automatic lease renewal on pending", async () => {
  const prevCap = process.env.GEMINI_BRIDGE_MAX_WAIT_SEC;
  process.env.GEMINI_BRIDGE_MAX_WAIT_SEC = "30";
  try {
    assert.equal(mod.getMaxWaitSec(), 30);
    assert.equal(mod.estimateTaskBudgetSec({ mode: "chat" }), 180);
    assert.equal(mod.estimateTaskBudgetSec({ mode: "image" }), 180);
    assert.equal(mod.estimateTaskBudgetSec({ mode: "notebook" }), 240);
    assert.equal(mod.estimateTaskBudgetSec({ mode: "task" }), 600);
    assert.equal(mod.estimateTaskBudgetSec({ mode: "task", modelTier: "complex", workspaceCount: 3 }), 600);
    assert.equal(mod.estimateTaskBudgetSec({ requestedBudgetSec: 1200 }), 1200);

    // 模拟一个已过预算但 Gemini 仍 busy 的 task，触发自动续租
    const nowMs = Date.now();
    const expiredLease = {
      budgetSec: 600,
      startedAt: mod.formatIsoPlus8(new Date(nowMs - 610_000)),
      startedAtMs: nowMs - 610_000,
      expiresAt: mod.formatIsoPlus8(new Date(nowMs - 10_000)),
      expiresAtMs: nowMs - 10_000,
      renewedCount: 0,
      maxRenewals: 6,
      lastHeartbeatAt: mod.formatIsoPlus8(new Date(nowMs - 30_000)),
      lastActivity: "busy",
    };
    mod.saveTask({
      taskId: "test_lease_renew",
      mode: "task",
      workspace: tmpRoot,
      workspaces: [tmpRoot],
      conversationId: "c_lease1",
      conversationTitle: "大任务",
      round: 1,
      maxRounds: 5,
      status: "dispatched",
      lease: expiredLease,
      createdAt: expiredLease.startedAt,
      updatedAt: expiredLease.startedAt,
      history: [{ round: 1, status: "dispatched", lease: expiredLease, startedAt: expiredLease.startedAt }],
    });
    const mockBusyAx = makeMockAx("mock-ax-busy-lease.mjs", `
      console.log(JSON.stringify({ ok: true, hasWindow: true, busy: true, windowTitle: "Gemini - 大任务" }));
    `);
    process.env.GEMINI_BRIDGE_AX_BIN = mockBusyAx;
    const waitRes = await mod.handleWait({ taskId: "test_lease_renew", waitSec: 1 });
    assert.equal(waitRes.isError, false);
    const body = JSON.parse(waitRes.content[0].text);
    assert.equal(body.status, "pending");
    assert.equal(body.maxWaitSec, 30);
    assert.equal(body.nextWaitSec, 30);
    assert.equal(body.lease.renewedThisCall, true);
    assert.equal(body.lease.renewedCount, 1);
    assert.equal(body.lease.exhausted, false);
    assert.equal(body.suggestedAction, "continue_wait");

    // 模拟已达续租上限 -> exhausted=true & suggestedAction=inspect_window_or_abort
    const exhaustedLease = { ...expiredLease, renewedCount: 6, maxRenewals: 6 };
    mod.saveTask({
      taskId: "test_lease_exhausted",
      mode: "task",
      workspace: tmpRoot,
      workspaces: [tmpRoot],
      conversationId: "c_lease2",
      conversationTitle: "卡住任务",
      round: 1,
      maxRounds: 5,
      status: "dispatched",
      lease: exhaustedLease,
      createdAt: exhaustedLease.startedAt,
      updatedAt: exhaustedLease.startedAt,
      history: [{ round: 1, status: "dispatched", lease: exhaustedLease, startedAt: exhaustedLease.startedAt }],
    });
    const exRes = await mod.handleWait({ taskId: "test_lease_exhausted", waitSec: 1 });
    assert.equal(exRes.isError, false);
    const exBody = JSON.parse(exRes.content[0].text);
    assert.equal(exBody.lease.exhausted, true);
    assert.equal(exBody.suggestedAction, "inspect_window_or_abort");

    // 回归：safeWaitSec 空串回退默认值；waitSec=0 (unprobed) 不烧掉续租次数
    assert.equal(mod.safeWaitSec("", 30, 30), 30);
    assert.equal(mod.safeWaitSec(120, 30, 30), 30);
    const unprobedLease = { ...expiredLease, renewedCount: 0, maxRenewals: 6 };
    mod.saveTask({
      taskId: "test_lease_unprobed",
      mode: "task",
      workspace: tmpRoot,
      workspaces: [tmpRoot],
      conversationId: "c_lease3",
      round: 1,
      maxRounds: 5,
      status: "dispatched",
      lease: unprobedLease,
      createdAt: unprobedLease.startedAt,
      updatedAt: unprobedLease.startedAt,
      history: [{ round: 1, status: "dispatched", lease: unprobedLease, startedAt: unprobedLease.startedAt }],
    });
    const upRes = await mod.handleWait({ taskId: "test_lease_unprobed", waitSec: 0 });
    const upBody = JSON.parse(upRes.content[0].text);
    assert.equal(upBody.lease.renewedCount, 0);
    assert.equal(upBody.lease.exhausted, false);

    // 回归：老任务缺少 maxRenewals/renewedCount 字段时归一化后仍可正常续租
    const partialLease = {
      budgetSec: 600,
      startedAt: expiredLease.startedAt,
      startedAtMs: expiredLease.startedAtMs,
      expiresAt: expiredLease.expiresAt,
      expiresAtMs: expiredLease.expiresAtMs,
    };
    mod.saveTask({
      taskId: "test_lease_partial",
      mode: "task",
      workspace: tmpRoot,
      workspaces: [tmpRoot],
      conversationId: "c_lease4",
      conversationTitle: "老任务",
      round: 1,
      maxRounds: 5,
      status: "dispatched",
      lease: partialLease,
      createdAt: partialLease.startedAt,
      updatedAt: partialLease.startedAt,
      history: [{ round: 1, status: "dispatched", lease: partialLease, startedAt: partialLease.startedAt }],
    });
    const partRes = await mod.handleWait({ taskId: "test_lease_partial", waitSec: 1 });
    const partBody = JSON.parse(partRes.content[0].text);
    assert.equal(partBody.lease.renewedCount, 1);
    assert.equal(partBody.lease.maxRenewals, 6);
    assert.equal(partBody.lease.exhausted, false);

    // 回归：round=1 旧 wait 不应覆写 round=2 的顶层 t.lease
    const r2Lease = { ...expiredLease, budgetSec: 900, expiresAtMs: Date.now() + 900_000, expiresAt: mod.formatIsoPlus8(new Date(Date.now() + 900_000)), renewedCount: 0 };
    mod.saveTask({
      taskId: "test_lease_round_guard",
      mode: "task",
      workspace: tmpRoot,
      workspaces: [tmpRoot],
      conversationId: "c_lease5",
      conversationTitle: "跨轮任务",
      round: 2,
      maxRounds: 5,
      status: "dispatched",
      lease: r2Lease,
      createdAt: expiredLease.startedAt,
      updatedAt: mod.formatIsoPlus8(),
      history: [
        { round: 1, status: "done", lease: expiredLease, startedAt: expiredLease.startedAt },
        { round: 2, status: "dispatched", lease: r2Lease, startedAt: mod.formatIsoPlus8() },
      ],
    });
    await mod.handleWait({ taskId: "test_lease_round_guard", round: 1, waitSec: 1 });
    assert.equal(mod.loadTask("test_lease_round_guard").lease.budgetSec, 900);

    // 回归：非 task 模式传 workspaces: [] 不报错且 mountedFolders 固定为 []
    const mockChatOk = makeMockAx("mock-ax-chat-empty-ws.mjs", `
      console.log(JSON.stringify({ ok: true, mode: "chat", conversationId: "c_chat_emptyws", stolen: false }));
    `);
    process.env.GEMINI_BRIDGE_AX_BIN = mockChatOk;
    const chatEmptyWs = await mod.handleDispatch({
      taskId: "test_chat_empty_ws",
      mode: "chat",
      task: "测试空 workspaces",
      workspaces: [],
    });
    assert.equal(chatEmptyWs.isError, false);
    assert.deepEqual(JSON.parse(chatEmptyWs.content[0].text).mountedFolders, []);
  } finally {
    process.env.GEMINI_BRIDGE_AX_BIN = missingAx;
    if (prevCap === undefined) delete process.env.GEMINI_BRIDGE_MAX_WAIT_SEC;
    else process.env.GEMINI_BRIDGE_MAX_WAIT_SEC = prevCap;
  }
});
