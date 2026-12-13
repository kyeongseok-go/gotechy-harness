#!/usr/bin/env bash
# Stop 훅 완료 게이트(.claude/hooks/stop-gate.sh) 회귀 테스트.
# 임시 git 저장소에서 가짜 게이트 명령으로 정상·실패 경로 12가지를 확인한다.
#   bash scripts/test-stop-gate.sh        # 전부 통과하면 exit 0
# scripts/init.sh [7]에서 호출된다.

set -uo pipefail
HOOK="$(cd "$(dirname "$0")/.." && pwd)/.claude/hooks/stop-gate.sh"
[ -f "$HOOK" ] || { echo "실패 — $HOOK 없음"; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/stop-gate-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
REPO="$WORK/repo"; MARK="$WORK/runs"
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
printf '.claude/.stop-gate/\n' >"$REPO/.gitignore"
git -C "$REPO" add .gitignore
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q -m ignore

PASS=0; FAIL=0
OUT=""; RC=0

# 훅이 고장 나서 멈춰도 테스트 자체는 끝나야 한다 (30초 상한, timeout 없으면 상한 없음)
GUARD=""; command -v timeout >/dev/null 2>&1 && GUARD="timeout 30"

# run_hook <stdin> [env...]
run_hook() {
  local input="$1"; shift
  OUT=$(cd "$REPO" && printf '%s' "$input" | $GUARD env -u CLAUDE_PROJECT_DIR GOTECHY_STOP_GATE_TIMEOUT=2 "$@" bash "$HOOK" 2>&1)
  RC=$?
}
inp() { printf '{"session_id":"s1","stop_hook_active":%s,"background_tasks":[%s],"cwd":"%s"}' "$1" "${2:-}" "$REPO"; }
runs() { [ -f "$MARK" ] && wc -l <"$MARK" | tr -d ' ' || echo 0; }
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "실패 — $1"; echo "   출력: $OUT"; }
is_allow()  { [ "$RC" = "0" ] && ! printf '%s' "$OUT" | grep -q '"decision":"block"'; }
is_block()  { [ "$RC" = "0" ] && printf '%s' "$OUT" | grep -q '"decision":"block"'; }
is_warn()   { is_allow && printf '%s' "$OUT" | grep -q '"systemMessage"'; }
valid_json() { [ -z "$OUT" ] || printf '%s' "$OUT" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null || printf '%s' "$OUT" | jq . >/dev/null 2>&1; }

OKCMD="echo run >>'$MARK'; exit 0"
FAILCMD="echo run >>'$MARK'; echo 'expect(1).toBe(2) \"quoted\" \\back'; exit 1"

# 1. 변경 없음
rm -f "$MARK"; run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$OKCMD"
{ is_allow && [ "$(runs)" = "0" ]; } && ok || bad "1 변경 없음: 허용 + 게이트 미실행이어야 함"

# 2. 문서만 변경
echo "# doc" >"$REPO/README.md"; mkdir -p "$REPO/docs"; echo x >"$REPO/docs/a.txt"
rm -f "$MARK"; run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$OKCMD"
{ is_allow && [ "$(runs)" = "0" ]; } && ok || bad "2 문서만 변경: 허용 + 게이트 미실행이어야 함"

# 3. 코드 변경 + 성공, 같은 상태 재호출 시 캐시
echo "export const a = 1" >"$REPO/a.ts"
rm -f "$MARK"; run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$OKCMD"
{ is_allow && [ "$(runs)" = "1" ]; } && ok || bad "3a 코드 변경 + 성공: 허용 + 1회 실행"
run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$OKCMD"
{ is_allow && [ "$(runs)" = "1" ]; } && ok || bad "3b 같은 상태 재호출: 게이트 재실행 없어야 함"

# 4. 코드 변경 + 실패 → 차단, reason에 실패 출력 포함, JSON 유효
echo "export const a = 2" >"$REPO/a.ts"
rm -f "$MARK"; run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$FAILCMD"
{ is_block && printf '%s' "$OUT" | grep -q 'toBe(2)' && valid_json; } && ok || bad "4 실패: 차단 + 출력 포함 + 유효 JSON"

# 5. 실패 지속: 연속 3회 차단(4의 1회 포함), 4번째 허용 + 경고
run_hook "$(inp true)" GOTECHY_STOP_GATE_CMD="$FAILCMD"; B2=$(is_block && echo y)
run_hook "$(inp true)" GOTECHY_STOP_GATE_CMD="$FAILCMD"; B3=$(is_block && echo y)
run_hook "$(inp true)" GOTECHY_STOP_GATE_CMD="$FAILCMD"
{ [ "$B2" = "y" ] && [ "$B3" = "y" ] && is_warn && printf '%s' "$OUT" | grep -q '상한' && valid_json; } && ok \
  || bad "5 루프 방지: 2·3회째 차단, 4회째 허용 + systemMessage"

# 6. 실패 후 수정되어 성공 → 허용, 카운터 초기화
run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$FAILCMD"      # 새 턴 첫 차단 (1/3)
echo "export const a = 3" >"$REPO/a.ts"
run_hook "$(inp true)" GOTECHY_STOP_GATE_CMD="$OKCMD"
{ is_allow && [ ! -f "$REPO/.claude/.stop-gate/blocks-s1" ]; } && ok || bad "6 수정 후 성공: 허용 + 카운터 삭제"

# 7. 멈춘 게이트 → 내부 타임아웃(테스트 2초)으로 차단, 전체 소요 < 10초
echo "export const a = 4" >"$REPO/a.ts"
T0=$(date +%s); run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="sleep 999"; T1=$(date +%s)
{ is_block && printf '%s' "$OUT" | grep -q 'timed out' && [ $((T1 - T0)) -lt 10 ]; } && ok \
  || bad "7 타임아웃: timed out 차단 + 10초 이내 (실측 $((T1 - T0))초)"

# 8. 게이트 명령 없음 → 차단 (스킵 아님)
run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="no-such-gate-cmd-xyz"
{ is_block && printf '%s' "$OUT" | grep -q '127'; } && ok || bad "8 명령 없음: 차단 + exit 127 사유"

# 8b. 기본 명령(npm run gate)이 스텁이거나 스크립트가 없으면 차단
printf '{"scripts":{"gate":"echo 미설정 && exit 1"}}' >"$REPO/package.json"
if command -v npm >/dev/null 2>&1; then
  run_hook "$(inp false)"
  is_block && ok || bad "8b gate 스텁: 차단이어야 함"
else
  echo "참고 — npm 없음, 8b 건너뜀 (8에서 명령 부재 차단은 확인됨)"; ok
fi

# 9. 깨진 stdin → 허용 + 경고, 멈추지 않음
run_hook "not json {"  GOTECHY_STOP_GATE_CMD="$FAILCMD"
is_warn && ok || bad "9 깨진 입력: 허용 + systemMessage"

# 10. 백그라운드 작업 진행 중 → 허용
run_hook "$(inp false '{"id":"t1","type":"shell","status":"running"}')" GOTECHY_STOP_GATE_CMD="$FAILCMD"
is_allow && ok || bad "10 백그라운드 작업: 허용"

# 11. 끄기 스위치
run_hook "$(inp false)" GOTECHY_STOP_GATE_CMD="$FAILCMD" GOTECHY_STOP_GATE=off
is_allow && ok || bad "11 GOTECHY_STOP_GATE=off: 허용"

# 12. git 저장소가 아님 → 허용 + 경고
mkdir -p "$WORK/nogit"
OUT=$(cd "$WORK/nogit" && printf '{"session_id":"s1","stop_hook_active":false,"cwd":"%s"}' "$WORK/nogit" \
  | env -u CLAUDE_PROJECT_DIR GOTECHY_STOP_GATE_CMD="$FAILCMD" GIT_CEILING_DIRECTORIES="$WORK" bash "$HOOK" 2>&1); RC=$?
is_warn && ok || bad "12 git 아님: 허용 + systemMessage"

TOTAL=$((PASS + FAIL))
if [ "$FAIL" = "0" ]; then echo "통과 — stop-gate ${TOTAL}케이스 정상."; exit 0; fi
echo "stop-gate ${TOTAL}케이스 중 ${FAIL}개 실패."; exit 1
