#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RECEIPT_DIR="$REPO_DIR/receipts"

# 东八区时间戳
TS="$(TZ=Asia/Shanghai date +%Y%m%d_%H%M%S)"
TASK_ID="spike_${TS}"
RECEIPT_FILE="$RECEIPT_DIR/ask_gemini_${TASK_ID}.done.md"
MAX_WAIT=180

mkdir -p "$RECEIPT_DIR"

echo "[run-spike] start time=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S %z')"
echo "[run-spike] task_id=$TASK_ID"
echo "[run-spike] receipt_file=$RECEIPT_FILE"

# 确认 Gemini 正在运行
if ! pgrep -f '/Applications/Gemini.app/Contents/MacOS/Gemini' >/dev/null; then
  echo "[run-spike] Gemini 未运行，执行 open -a Gemini 并等待 5s"
  open -a Gemini
  sleep 5
fi

# 预编译 ax-send 避免轮询时重复编译
BIN_DIR="$REPO_DIR/.build"
AX_SEND_BIN="$BIN_DIR/ax-send"
mkdir -p "$BIN_DIR"
swiftc -O "$SCRIPT_DIR/ax-send.swift" -o "$AX_SEND_BIN"

# 派单（任务模式 + 预授权文件夹精确匹配）
START_EPOCH="$(date +%s)"
set +e
SEND_OUTPUT="$("$AX_SEND_BIN" --task "$TASK_ID" "$RECEIPT_DIR" --folder "$REPO_DIR" 2>&1)"
SEND_RC=$?
set -e
echo "$SEND_OUTPUT"

if [[ $SEND_RC -ne 0 ]]; then
  echo "[run-spike] FAILED send_rc=$SEND_RC"
  exit "$SEND_RC"
fi

STOLEN_LINE="$(echo "$SEND_OUTPUT" | grep 'focus_before=' | tail -n 1 || true)"

# 每秒轮询回执，每 5 秒探测一次忙/闲状态，最多 180 秒
ELAPSED=0
GOT_RECEIPT=0
while [[ $ELAPSED -lt $MAX_WAIT ]]; do
  if [[ -f "$RECEIPT_FILE" ]]; then
    GOT_RECEIPT=1
    break
  fi
  if (( ELAPSED % 5 == 0 )); then
    PROBE="$("$AX_SEND_BIN" --probe-busy 2>&1 || true)"
    echo "[run-spike] t=${ELAPSED}s $PROBE"
  fi
  sleep 1
  END_EPOCH="$(date +%s)"
  ELAPSED=$(( END_EPOCH - START_EPOCH ))
done

END_EPOCH="$(date +%s)"
TOTAL_ELAPSED=$(( END_EPOCH - START_EPOCH ))

# 无论收到回执还是超时，都抓一次最终 AX 树并打印最后一条回复文本作为证据
mkdir -p "$SCRIPT_DIR/out"
FINAL_TREE="$SCRIPT_DIR/out/ax-tree-final.txt"
swift "$SCRIPT_DIR/ax-dump.swift" "$FINAL_TREE" >/dev/null 2>&1 || true
echo "[run-spike] final_reply_begin"
python3 - "$FINAL_TREE" <<'PYEOF' || true
import re, sys
path = sys.argv[1]
try:
    text = open(path, encoding="utf-8").read()
except OSError as e:
    print(f"(read failed: {e})")
    sys.exit(0)
# 取主内容区中不可写的 AXTextArea（排除底部输入框与系统备份提示）
hits = []
for line in text.splitlines():
    if "role=AXTextArea" in line and "setVal=false" in line and "已为本次任务备份" not in line:
        m = re.search(r'val="(.*)" frame=', line)
        if m and m.group(1):
            hits.append(m.group(1))
print(hits[-1] if hits else "(no reply AXTextArea found)")
PYEOF
echo "[run-spike] final_reply_end"

echo "[run-spike] focus_summary: ${STOLEN_LINE:-unknown}"
echo "[run-spike] total_elapsed=${TOTAL_ELAPSED}s"

if [[ $GOT_RECEIPT -eq 1 ]]; then
  echo "[run-spike] receipt_received=true"
  echo "[run-spike] receipt_content_begin"
  cat "$RECEIPT_FILE"
  echo ""
  echo "[run-spike] receipt_content_end"
  exit 0
else
  echo "[run-spike] receipt_received=false timeout=${MAX_WAIT}s"
  exit 7
fi
