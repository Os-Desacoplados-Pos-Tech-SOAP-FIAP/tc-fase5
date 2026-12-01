#!/usr/bin/env bash
# Cria os recursos AWS locais no LocalStack (SPEC §5.1 e §6.4).
# Montado em /etc/localstack/init/ready.d/ e executado a cada start do container.
# É idempotente: cria só o que falta e sempre reaplica os atributos, de modo que
# um estado já existente converge para o que está descrito aqui.
# Deve espelhar infra/terraform/modules/{s3,messaging,ses}.
set -euo pipefail

REGION="${AWS_DEFAULT_REGION:-us-east-1}"
ACCOUNT_ID="000000000000"
TOPIC_NAME="fiapx-video-events"
BUCKET="fiapx-videos"
SES_SENDER="no-reply@fiapx.local"
NOTIFY_ON_SUCCESS="${NOTIFY_ON_SUCCESS:-false}"

RETENTION_14D=1209600
MAX_RECEIVE_COUNT=5

TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT_ID}:${TOPIC_NAME}"
BUCKET_ARN="arn:aws:s3:::${BUCKET}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

log() { echo "[init-aws] $*"; }

# AWS CLI apontando para o próprio LocalStack. Não usamos o `awsl`, que
# está deprecated nas imagens a partir da 2026.x.
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_PAGER=""
awsl() { aws --endpoint-url http://localhost:4566 --region "$REGION" "$@"; }

queue_arn() { echo "arn:aws:sqs:${REGION}:${ACCOUNT_ID}:$1"; }

# Grava um mapa de atributos SQS no arquivo indicado. Recebe JSON; valores que
# são objetos (RedrivePolicy, Policy) viram string JSON, como a API exige.
# Uso: write_attrs <arquivo> <json>
write_attrs() {
  python3 - "$1" "$2" <<'PY'
import json, sys
path, raw = sys.argv[1], sys.argv[2]
attrs = json.loads(raw)
out = {k: (v if isinstance(v, str) else json.dumps(v)) for k, v in attrs.items()}
with open(path, "w") as f:
    json.dump(out, f)
PY
}

# Cria a fila se não existir e reaplica os atributos.
# Uso: ensure_queue <nome> <arquivo-de-atributos>
ensure_queue() {
  local name="$1" attrs_file="$2" url
  if ! url="$(awsl sqs get-queue-url --queue-name "$name" --query QueueUrl --output text 2>/dev/null)"; then
    url="$(awsl sqs create-queue --queue-name "$name" --query QueueUrl --output text)"
    log "fila criada: $name"
  fi
  awsl sqs set-queue-attributes --queue-url "$url" --attributes "file://${attrs_file}"
}

# Policy que permite sqs:SendMessage só a partir de um ARN de origem.
send_policy() {
  local queue="$1" principal="$2" source_arn="$3"
  cat <<EOF
{"Version": "2012-10-17", "Statement": [{"Sid": "AllowSend", "Effect": "Allow", "Principal": {"Service": "${principal}"}, "Action": "sqs:SendMessage", "Resource": "$(queue_arn "$queue")", "Condition": {"ArnEquals": {"aws:SourceArn": "${source_arn}"}}}]}
EOF
}

# ---------------------------------------------------------------------------
# SNS
# ---------------------------------------------------------------------------
awsl sns create-topic --name "$TOPIC_NAME" >/dev/null
awsl sns set-topic-attributes --topic-arn "$TOPIC_ARN" \
  --attribute-name KmsMasterKeyId --attribute-value alias/aws/sns
log "tópico: $TOPIC_ARN"

# ---------------------------------------------------------------------------
# SQS: DLQs e filas principais
# nome | visibility (s) | origem (sns|s3)
# ---------------------------------------------------------------------------
QUEUES=(
  "fiapx-video-uploads|60|s3"
  "fiapx-video-processing|300|sns"
  "fiapx-video-status-updates|60|sns"
  "fiapx-notifications|60|sns"
)

for entry in "${QUEUES[@]}"; do
  IFS='|' read -r name visibility source <<<"$entry"
  dlq="${name}-dlq"

  write_attrs "$TMP_DIR/${dlq}.json" "{
    \"MessageRetentionPeriod\": \"${RETENTION_14D}\",
    \"SqsManagedSseEnabled\": \"true\"
  }"
  ensure_queue "$dlq" "$TMP_DIR/${dlq}.json"

  if [[ "$source" == "s3" ]]; then
    policy="$(send_policy "$name" s3.amazonaws.com "$BUCKET_ARN")"
  else
    policy="$(send_policy "$name" sns.amazonaws.com "$TOPIC_ARN")"
  fi

  write_attrs "$TMP_DIR/${name}.json" "{
    \"VisibilityTimeout\": \"${visibility}\",
    \"ReceiveMessageWaitTimeSeconds\": \"20\",
    \"MessageRetentionPeriod\": \"${RETENTION_14D}\",
    \"SqsManagedSseEnabled\": \"true\",
    \"RedrivePolicy\": {\"deadLetterTargetArn\": \"$(queue_arn "$dlq")\", \"maxReceiveCount\": ${MAX_RECEIVE_COUNT}},
    \"Policy\": ${policy}
  }"
  ensure_queue "$name" "$TMP_DIR/${name}.json"
done

# ---------------------------------------------------------------------------
# Assinaturas SNS -> SQS (raw delivery + filter policy por eventType)
# ---------------------------------------------------------------------------
ensure_subscription() {
  local queue="$1" filter_policy="$2" endpoint sub_arn
  endpoint="$(queue_arn "$queue")"
  sub_arn="$(awsl sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" \
    --query "Subscriptions[?Endpoint=='${endpoint}'].SubscriptionArn | [0]" --output text)"

  if [[ -z "$sub_arn" || "$sub_arn" == "None" ]]; then
    sub_arn="$(awsl sns subscribe --topic-arn "$TOPIC_ARN" --protocol sqs \
      --notification-endpoint "$endpoint" --return-subscription-arn \
      --query SubscriptionArn --output text)"
    log "assinatura criada: $queue"
  fi

  awsl sns set-subscription-attributes --subscription-arn "$sub_arn" \
    --attribute-name RawMessageDelivery --attribute-value true
  awsl sns set-subscription-attributes --subscription-arn "$sub_arn" \
    --attribute-name FilterPolicy --attribute-value "$filter_policy"
}

if [[ "$NOTIFY_ON_SUCCESS" == "true" ]]; then
  NOTIFICATION_EVENTS='["video.failed", "video.processed"]'
else
  NOTIFICATION_EVENTS='["video.failed"]'
fi

ensure_subscription fiapx-video-processing '{"eventType": ["video.uploaded"]}'
ensure_subscription fiapx-video-status-updates \
  '{"eventType": ["video.processing.started", "video.processed", "video.failed"]}'
ensure_subscription fiapx-notifications "{\"eventType\": ${NOTIFICATION_EVENTS}}"

# ---------------------------------------------------------------------------
# S3: bucket privado, CORS e notificação de upload -> fiapx-video-uploads
# ---------------------------------------------------------------------------
if ! awsl s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  awsl s3api create-bucket --bucket "$BUCKET" >/dev/null
  log "bucket criado: $BUCKET"
fi

awsl s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

awsl s3api put-bucket-encryption --bucket "$BUCKET" \
  --server-side-encryption-configuration \
  '{"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}'

awsl s3api put-bucket-cors --bucket "$BUCKET" --cors-configuration '{
  "CORSRules": [{
    "AllowedOrigins": ["*"],
    "AllowedMethods": ["POST", "GET"],
    "AllowedHeaders": ["*"],
    "ExposeHeaders": ["ETag"],
    "MaxAgeSeconds": 3000
  }]
}'

awsl s3api put-bucket-notification-configuration --bucket "$BUCKET" \
  --notification-configuration "{
  \"QueueConfigurations\": [{
    \"Id\": \"video-uploads\",
    \"QueueArn\": \"$(queue_arn fiapx-video-uploads)\",
    \"Events\": [\"s3:ObjectCreated:*\"],
    \"Filter\": {\"Key\": {\"FilterRules\": [{\"Name\": \"prefix\", \"Value\": \"videos/\"}]}}
  }]
}"

# ---------------------------------------------------------------------------
# SES
# ---------------------------------------------------------------------------
awsl ses verify-email-identity --email-address "$SES_SENDER"

# ---------------------------------------------------------------------------
# Resumo
# ---------------------------------------------------------------------------
log "pronto"
log "  SNS_TOPIC_ARN=${TOPIC_ARN}"
log "  S3_BUCKET=${BUCKET}"
for entry in "${QUEUES[@]}"; do
  name="${entry%%|*}"
  log "  ${name}: $(awsl sqs get-queue-url --queue-name "$name" --query QueueUrl --output text)"
done
