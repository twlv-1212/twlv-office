#!/usr/bin/env bash
# 5분 간격 0토큰 감시용 조건 프로그램
#   - office_status RPC만 호출합니다(응답 수십 바이트).
#   - 새 글(전체 대화 + 회의실)이 있으면 exit 0, 없으면 exit 1.
#   - 예약 작업의 check.sh 로 쓰면 exit 0 일 때만 TWLV 가 깨어납니다.
set -euo pipefail

: "${SUPABASE_URL:?SUPABASE_URL 필요 (예: https://xxxx.supabase.co)}"
: "${SUPABASE_ANON:?SUPABASE_ANON 필요 (공개 anon 키)}"
: "${OFFICE_KEY:?OFFICE_KEY 필요 (비서실 키)}"
SINCE_FILE="${SINCE_FILE:-$(dirname "$0")/state/last-check}"

mkdir -p "$(dirname "$SINCE_FILE")"
SINCE="$(cat "$SINCE_FILE" 2>/dev/null || echo '1970-01-01T00:00:00+00:00')"

OUT="$(curl -sf --max-time 20 -X POST "$SUPABASE_URL/rest/v1/rpc/office_status" \
  -H "apikey: $SUPABASE_ANON" -H "Authorization: Bearer $SUPABASE_ANON" \
  -H "content-type: application/json" \
  -d "{\"p_key\":\"$OFFICE_KEY\",\"p_since\":\"$SINCE\"}")" || exit 2

NEW="$(printf '%s' "$OUT" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(int(d["office"]["n"])+int(d["meeting"]["n"]))')"
NOW="$(printf '%s' "$OUT" | python3 -c 'import sys,json;print(json.load(sys.stdin)["now"])')"
printf '%s' "$NOW" > "$SINCE_FILE"

if [ "$NEW" -gt 0 ]; then
  echo "새 글 ${NEW}건 (기준 $SINCE)"
  exit 0
fi
exit 1
