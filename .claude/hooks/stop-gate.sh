#!/usr/bin/env bash
# Stop 훅 완료 게이트 (docs/AI_PLAYBOOK.md 3절 L3).
# 작업 트리에 코드 변경이 있고 그 변경이 아직 게이트를 통과하지 않았으면 턴 종료를 막는다.
# 설계와 실패 경로: docs/exec-plans/active/2026-12-13-stop-gate.md
#
# 출력 계약 (Claude Code Stop 훅):
#   종료 허용          exit 0, stdout 비움 (또는 systemMessage JSON — 사람에게 경고 표시)
#   종료 차단          exit 0, stdout {"decision":"block","reason":"..."} — reason이 에이전트에게 전달됨
#
# 환경변수 (기본값):
#   GOTECHY_STOP_GATE=off             게이트 끄기. 끈 이유는 tech-debt-tracker에 남긴다
#   GOTECHY_STOP_GATE_CMD             게이트 명령 (npm run gate --silent)
#   GOTECHY_STOP_GATE_TIMEOUT         게이트 명령 내부 타임아웃 초 (240). settings.json의 timeout(300)보다 작아야 한다
#   GOTECHY_STOP_GATE_MAX_BLOCKS      한 턴에서 연속 차단 상한 (3). 넘으면 경고와 함께 종료 허용
#   GOTECHY_STOP_GATE_STATE_DIR       상태 파일 위치 (.claude/.stop-gate, gitignore 대상)
#
# 한계: 이 스크립트가 없거나 settings의 timeout에 걸리면 Claude Code는 판정 없이 종료를 허용한다
#       (Stop 훅에는 onFailure: block이 효과 없음). 그래서 등록·존재 여부는 scripts/init.sh가 검사한다.

set -uo pipefail

GATE_CMD="${GOTECHY_STOP_GATE_CMD:-npm run gate --silent}"
GATE_TIMEOUT="${GOTECHY_STOP_GATE_TIMEOUT:-240}"
MAX_BLOCKS="${GOTECHY_STOP_GATE_MAX_BLOCKS:-3}"
TAIL_LINES=40

# --- 출력 헬퍼 (jq·python 없이도 안전한 JSON 문자열을 만든다) ---
json_str() {
  printf '%s' "$1" | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' -e 's/\r//g' \
    | LC_ALL=C tr -d '\000-\010\013\014\016-\037' \
    | awk 'BEGIN{ORS=""} NR>1{print "\\n"} {print}'
}
allow() { exit 0; }
allow_warn() { printf '{"systemMessage":"%s"}\n' "$(json_str "[stop-gate] $1")"; exit 0; }
block() { printf '{"decision":"block","reason":"%s"}\n' "$(json_str "[stop-gate] $1")"; exit 0; }

[ "${GOTECHY_STOP_GATE:-on}" = "off" ] && allow

INPUT=$(cat)

# --- 입력 파싱: jq → python3. 실패하면 stop_hook_active를 모르므로 루프 위험 → fail-open + 경고 ---
SESSION=""; ACTIVE=""; BG=""; HOOK_CWD=""; PARSED=0
if [ -n "$INPUT" ] && command -v jq >/dev/null 2>&1; then
  if OUT=$(printf '%s' "$INPUT" | jq -r '[(.session_id // "unknown"), (.stop_hook_active // false | tostring),
        ((.background_tasks // []) | length | tostring), (.cwd // "")] | join("\u001f")' 2>/dev/null); then
    PARSED=1
  fi
fi
if [ "$PARSED" = "0" ] && [ -n "$INPUT" ] && command -v python3 >/dev/null 2>&1; then
  if OUT=$(printf '%s' "$INPUT" | python3 -c 'import json,sys
d=json.load(sys.stdin)
if not isinstance(d,dict): sys.exit(1)
print("\x1f".join([str(d.get("session_id") or "unknown"), "true" if d.get("stop_hook_active") else "false",
                   str(len(d.get("background_tasks") or [])), str(d.get("cwd") or "")]))' 2>/dev/null); then
    PARSED=1
  fi
fi
[ "$PARSED" = "0" ] && allow_warn "훅 입력을 파싱하지 못해 게이트를 건너뜀 (jq 또는 python3 확인). 완료 여부를 직접 검증하라."
IFS=$'\x1f' read -r SESSION ACTIVE BG HOOK_CWD <<<"$OUT"

# 백그라운드 작업이 있으면 세션이 끝난 게 아니라 쉬는 중이다
[ "${BG:-0}" != "0" ] && allow

# --- 프로젝트 루트로 이동 ---
ROOT="${CLAUDE_PROJECT_DIR:-${HOOK_CWD:-$PWD}}"
cd "$ROOT" 2>/dev/null || allow_warn "프로젝트 디렉터리($ROOT)로 이동하지 못해 게이트를 건너뜀."
if ! command -v git >/dev/null 2>&1 || ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  allow_warn "git 저장소가 아니라 변경 여부를 판정할 수 없어 게이트를 건너뜀."
fi

STATE_DIR="${GOTECHY_STOP_GATE_STATE_DIR:-.claude/.stop-gate}"
mkdir -p "$STATE_DIR" 2>/dev/null
SAFE_SESSION=$(printf '%s' "$SESSION" | tr -c 'A-Za-z0-9_-' '_')
COUNT_FILE="$STATE_DIR/blocks-$SAFE_SESSION"
PASS_FILE="$STATE_DIR/last-pass"

# --- 변경 감지: 문서(*.md, docs/) 외의 변경이 있는가 ---
CODE_CHANGED=0
MANIFEST=""
while IFS= read -r -d '' rec; do
  st="${rec:0:2}"; path="${rec:3}"
  case "$st" in R*|C*) IFS= read -r -d '' _orig ;; esac   # -z 형식에서 rename은 원래 경로가 다음 레코드
  case "$path" in "$STATE_DIR"/*) continue ;; esac
  case "$path" in
    *.md|docs/*) ;;
    *) CODE_CHANGED=1 ;;
  esac
  if [ -f "$path" ]; then h=$(git hash-object -- "$path" 2>/dev/null || echo unreadable); else h=deleted; fi
  MANIFEST+="$st $path $h"$'\n'
done < <(git status --porcelain=v1 -z --untracked-files=all 2>/dev/null)

if [ "$CODE_CHANGED" = "0" ]; then rm -f "$COUNT_FILE"; allow; fi

HASH=$(printf '%s' "$MANIFEST" | git hash-object --stdin)
if [ -f "$PASS_FILE" ] && [ "$(cat "$PASS_FILE" 2>/dev/null)" = "$HASH" ]; then rm -f "$COUNT_FILE"; allow; fi

# --- 루프 방지: 새 턴(stop_hook_active=false)이면 카운터를 0부터 ---
[ "$ACTIVE" != "true" ] && rm -f "$COUNT_FILE"
COUNT=$(cat "$COUNT_FILE" 2>/dev/null || echo 0)
case "$COUNT" in ''|*[!0-9]*) COUNT=0 ;; esac

# --- 게이트 실행 (내부 타임아웃: settings timeout에 걸리면 fail-open이므로 먼저 끊는다) ---
run_with_timeout() {
  if command -v timeout >/dev/null 2>&1; then timeout -k 5 "$GATE_TIMEOUT" sh -c "$GATE_CMD"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout -k 5 "$GATE_TIMEOUT" sh -c "$GATE_CMD"
  elif command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV' "$GATE_TIMEOUT" sh -c "$GATE_CMD"
  else sh -c "$GATE_CMD"
  fi
}
LOG=$(mktemp "${TMPDIR:-/tmp}/stop-gate.XXXXXX")
run_with_timeout >"$LOG" 2>&1 </dev/null
RC=$?
TAIL=$(tail -n "$TAIL_LINES" "$LOG"); rm -f "$LOG"

if [ "$RC" = "0" ]; then
  printf '%s' "$HASH" >"$PASS_FILE"; rm -f "$COUNT_FILE"; allow
fi

case "$RC" in
  124|142|137) WHY="게이트 명령이 ${GATE_TIMEOUT}초 안에 끝나지 않음 (timed out). 멈춘 테스트나 watch 모드를 확인하라." ;;
  127) WHY="게이트 명령을 찾을 수 없음 (exit 127). 명령 부재는 스킵이 아니라 실패다." ;;
  *) WHY="게이트 명령 실패 (exit $RC)." ;;
esac

COUNT=$((COUNT + 1))
if [ "$COUNT" -gt "$MAX_BLOCKS" ]; then
  rm -f "$COUNT_FILE"
  allow_warn "게이트 미통과 상태로 종료됨 (연속 ${MAX_BLOCKS}회 차단 후 상한 도달). $WHY 명령: $GATE_CMD"
fi
printf '%s' "$COUNT" >"$COUNT_FILE"
block "코드 변경이 완료 게이트를 통과하지 못해 턴을 끝낼 수 없다 (차단 ${COUNT}/${MAX_BLOCKS}).
$WHY
명령: $GATE_CMD
고칠 수 없는 실패라면 (예: gate 스크립트가 미설정 스텁) 억지로 우회하지 말고 사용자에게 실패를 그대로 보고하라.
--- 출력 마지막 ${TAIL_LINES}줄 ---
$TAIL"
