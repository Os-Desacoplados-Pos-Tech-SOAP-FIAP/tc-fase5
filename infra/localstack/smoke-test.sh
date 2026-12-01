#!/usr/bin/env bash
# Verifica o critério de aceite da Fase 1 contra o LocalStack em execução:
#   1. as 8 filas existem;
#   2. o filtro por eventType entrega cada evento só nas filas certas;
#   3. um objeto em videos/... gera mensagem em fiapx-video-uploads;
#   4. o redrive move para a DLQ a mensagem recebida mais de maxReceiveCount vezes.
# Uso: npm run infra:smoke   (ou: make smoke)
# ATENÇÃO: esvazia as filas (purge-queue). Use só no ambiente local.
set -euo pipefail

export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-test}"
export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-test}"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
export AWS_PAGER=""
ENDPOINT="${AWS_ENDPOINT_URL:-http://localhost:4566}"

TOPIC_ARN="arn:aws:sns:${AWS_DEFAULT_REGION}:000000000000:fiapx-video-events"
BUCKET="fiapx-videos"

awsl() { aws --endpoint-url "$ENDPOINT" "$@"; }

FAILURES=0
pass() { echo "  ✔ $*"; }
fail() {
  echo "  ✘ $*" >&2
  FAILURES=$((FAILURES + 1))
}

qurl() { awsl sqs get-queue-url --queue-name "$1" --query QueueUrl --output text; }

# Lê (e apaga) as mensagens disponíveis na fila e imprime um JSON por linha:
# {"body": ..., "eventType": ...}
drain() {
  local url="$1" wait="${2:-5}" out
  out="$(awsl sqs receive-message --queue-url "$url" --max-number-of-messages 10 \
    --wait-time-seconds "$wait" --message-attribute-names All --output json)"
  [[ -z "$out" ]] && return 0
  python3 -c '
import json, sys
for m in json.loads(sys.argv[1]).get("Messages", []):
    et = m.get("MessageAttributes", {}).get("eventType", {}).get("StringValue")
    print(json.dumps({"body": m["Body"], "eventType": et, "rh": m["ReceiptHandle"]}))
' "$out" | while IFS= read -r line; do
    echo "$line"
    rh="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["rh"])' "$line")"
    awsl sqs delete-message --queue-url "$url" --receipt-handle "$rh"
  done
}

count_lines() { if [[ -z "$1" ]]; then echo 0; else wc -l <<<"$1" | tr -d ' '; fi; }

echo "▶ LocalStack em $ENDPOINT"

# ---------------------------------------------------------------------------
echo "▶ 1. Filas"
EXPECTED_QUEUES=(
  fiapx-video-uploads fiapx-video-uploads-dlq
  fiapx-video-processing fiapx-video-processing-dlq
  fiapx-video-status-updates fiapx-video-status-updates-dlq
  fiapx-notifications fiapx-notifications-dlq
)
ACTUAL="$(awsl sqs list-queues --query 'QueueUrls[]' --output text | tr '\t' '\n' | sed 's#.*/##' | sort)"
EXPECTED="$(printf '%s\n' "${EXPECTED_QUEUES[@]}" | sort)"
if [[ "$ACTUAL" == "$EXPECTED" ]]; then
  pass "8 filas presentes"
else
  fail "filas diferentes do esperado. Encontradas:"$'\n'"$ACTUAL"
fi

U_URL="$(qurl fiapx-video-uploads)"
P_URL="$(qurl fiapx-video-processing)"
S_URL="$(qurl fiapx-video-status-updates)"
N_URL="$(qurl fiapx-notifications)"

for url in "$U_URL" "$P_URL" "$S_URL" "$N_URL"; do
  awsl sqs purge-queue --queue-url "$url"
done
sleep 2

# ---------------------------------------------------------------------------
publish() {
  local type="$1"
  awsl sns publish --topic-arn "$TOPIC_ARN" \
    --message "{\"eventId\":\"smoke-$RANDOM\",\"type\":\"${type}\",\"version\":1,\"payload\":{}}" \
    --message-attributes "{\"eventType\":{\"DataType\":\"String\",\"StringValue\":\"${type}\"}}" \
    >/dev/null
}

# Confere que a fila recebeu exatamente 1 mensagem com o eventType esperado e
# corpo raw (o nosso JSON, não o envelope do SNS).
expect_one() {
  local label="$1" url="$2" type="$3" msgs n
  msgs="$(drain "$url" 5)"
  n="$(count_lines "$msgs")"
  if [[ "$n" != "1" ]]; then
    fail "$label: esperava 1 mensagem, recebeu $n"
    return
  fi
  if python3 -c '
import json, sys
m = json.loads(sys.argv[1]); body = json.loads(m["body"])
assert m["eventType"] == sys.argv[2], "atributo eventType ausente/errado"
assert body.get("type") == sys.argv[2], "corpo não é raw (envelope do SNS?)"
' "$msgs" "$type" 2>/dev/null; then
    pass "$label: 1 mensagem $type (raw, com atributo eventType)"
  else
    fail "$label: mensagem sem raw delivery ou sem atributo eventType: $msgs"
  fi
}

expect_none() {
  local label="$1" url="$2" msgs n
  msgs="$(drain "$url" 3)"
  n="$(count_lines "$msgs")"
  if [[ "$n" == "0" ]]; then pass "$label: nenhuma mensagem"; else fail "$label: recebeu $n mensagem(ns) indevida(s)"; fi
}

echo "▶ 2a. Publish eventType=video.uploaded"
publish video.uploaded
expect_one "processing" "$P_URL" video.uploaded
expect_none "status-updates" "$S_URL"
expect_none "notifications" "$N_URL"

echo "▶ 2b. Publish eventType=video.failed"
publish video.failed
expect_one "status-updates" "$S_URL" video.failed
expect_one "notifications" "$N_URL" video.failed
expect_none "processing" "$P_URL"

# ---------------------------------------------------------------------------
echo "▶ 3. Upload no S3 -> fiapx-video-uploads"
KEY="videos/smoke-user/smoke-$RANDOM/original.mp4"
TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT
echo "fake video" >"$TMP_FILE"
awsl s3 cp "$TMP_FILE" "s3://${BUCKET}/${KEY}" --only-show-errors

FOUND=0
for _ in 1 2 3; do
  msgs="$(drain "$U_URL" 5)"
  if [[ -n "$msgs" ]] && python3 -c '
import json, sys
key = sys.argv[2]
for line in sys.argv[1].splitlines():
    body = json.loads(json.loads(line)["body"])
    for r in body.get("Records", []):  # s3:TestEvent não tem Records
        if r["s3"]["object"]["key"] == key and r["eventName"].startswith("ObjectCreated"):
            sys.exit(0)
sys.exit(1)
' "$msgs" "$KEY"; then
    FOUND=1
    break
  fi
done
if [[ "$FOUND" == "1" ]]; then
  pass "evento ObjectCreated para $KEY"
else
  fail "nenhum evento do S3 para $KEY em fiapx-video-uploads"
fi
awsl s3 rm "s3://${BUCKET}/${KEY}" --only-show-errors

# ---------------------------------------------------------------------------
echo "▶ 4. Redrive: mensagem nunca apagada vai para a DLQ após maxReceiveCount (5)"
D_URL="$(qurl fiapx-video-processing-dlq)"
awsl sqs purge-queue --queue-url "$D_URL"
sleep 1
MARK="redrive-$RANDOM"
awsl sqs send-message --queue-url "$P_URL" --message-body "{\"smoke\":\"${MARK}\"}" >/dev/null
for _ in 1 2 3 4 5 6; do
  # visibility 0: a mensagem volta na hora, simulando falhas sucessivas
  awsl sqs receive-message --queue-url "$P_URL" --visibility-timeout 0 \
    --wait-time-seconds 2 --output json >/dev/null
done
msgs="$(drain "$D_URL" 5)"
if grep -q "$MARK" <<<"$msgs"; then
  pass "mensagem chegou em fiapx-video-processing-dlq"
else
  fail "mensagem não foi para a DLQ"
fi
drain "$P_URL" 1 >/dev/null

# ---------------------------------------------------------------------------
if [[ "$FAILURES" -gt 0 ]]; then
  echo "✘ smoke test falhou ($FAILURES checagem(ns))" >&2
  exit 1
fi
echo "✔ smoke test ok"
