# SPEC — FIAP X: Sistema de Processamento de Vídeos (Hackathon SOAT Fase 5)

> Documento de especificação técnica para o agente/desenvolvedor que vai implementar o projeto.
> Fonte: `POSTECH - SOAT - Fase 5 - Hacka.pdf`. Tudo marcado como **[OBRIGATÓRIO]** vem diretamente do enunciado; o resto são decisões de arquitetura tomadas aqui para cumprir esses requisitos (podem ser ajustadas, mas mudanças devem virar um ADR em `docs/adr/`).

---

## 1. Objetivo do projeto

A FIAP X tem um protótipo monolítico, sem boas práticas, que recebe um vídeo, extrai frames (imagens) dele e devolve um `.zip` com essas imagens. Os investidores querem uma versão de produto onde **o usuário autenticado envia vídeos pela API, acompanha o status do processamento e baixa o `.zip` com os frames quando estiver pronto**.

O desafio do hackathon **não é** a extração de frames em si (isso é FFmpeg), e sim demonstrar:

- desenho de arquitetura (documentado);
- microsserviços;
- mensageria (processamento assíncrono, resiliente a picos);
- qualidade de software (testes, lint, cobertura);
- CI/CD;
- persistência, escalabilidade e observabilidade.

### 1.1 Projeto base

O enunciado referencia um projeto base (link do Google Drive no PDF: `https://drive.google.com/file/d/1tFxsvY91Nc6J_iShvD1Evi3qdz61vaaa/view`). Ele **não** foi baixado na criação desta spec. O agente deve, se possível, baixá-lo e conferir **qual o intervalo de captura de frames e o formato das imagens** usados lá, para manter o mesmo comportamento. Até lá, o padrão adotado é: **1 frame a cada 20 segundos, PNG**, configurável por variável de ambiente (`FRAME_INTERVAL_SECONDS`).

---

## 2. Requisitos

### 2.1 Funcionais [OBRIGATÓRIO]

| ID   | Requisito | Como esta spec atende |
|------|-----------|-----------------------|
| RF01 | Processar mais de um vídeo ao mesmo tempo | Workers consumindo fila RabbitMQ com `prefetch` > 1 e múltiplas réplicas (`docker compose --scale worker=N`) |
| RF02 | Em picos, não perder nenhuma requisição | Upload persistido em object storage + registro no banco **antes** de responder; evento via Transactional Outbox; filas/mensagens duráveis; publisher confirms; ack manual; DLQ |
| RF03 | Sistema protegido por usuário e senha | `auth-service` com cadastro/login, senha com bcrypt, JWT nas demais rotas |
| RF04 | Listagem de status dos vídeos do usuário | `GET /videos` (paginado) e `GET /videos/:id` |
| RF05 | Notificar o usuário em caso de erro (e-mail ou outro meio) | `notification-service` consome `video.failed` e envia e-mail (SMTP; Mailpit em dev) |
| RF06 (implícito) | Upload de vídeo e download do zip | `POST /videos` (multipart) e `GET /videos/:id/download` |

### 2.2 Técnicos [OBRIGATÓRIO]

| ID   | Requisito | Como atender |
|------|-----------|--------------|
| RT01 | Persistir os dados | PostgreSQL (via Prisma) + MinIO (arquivos) |
| RT02 | Arquitetura escalável | Serviços stateless, fila entre API e processamento, storage compartilhado (S3), workers escaláveis horizontalmente |
| RT03 | Versionado no GitHub | Monorepo único no GitHub |
| RT04 | Testes que garantam qualidade | Unitários + integração + (opcional) e2e; cobertura mínima 80% em `domain`/`application` |
| RT05 | CI/CD | GitHub Actions: CI em PR, CD em `main` (build e push de imagens Docker no GHCR) |

### 2.3 Entregáveis [OBRIGATÓRIO]

- [ ] Documentação da arquitetura proposta (`docs/architecture.md` + diagramas).
- [ ] Script de criação do banco de dados e demais recursos (migrations Prisma em SQL + `infra/postgres/init.sql` + definição da topologia RabbitMQ + bucket MinIO).
- [ ] Link do(s) repositório(s) no GitHub.
- [ ] Vídeo de até 10 minutos: documentação, arquitetura escolhida, projeto funcionando (roteiro sugerido na seção 14).

### 2.4 Não funcionais (definidos nesta spec)

- Upload máximo por arquivo: 500 MB (configurável `MAX_UPLOAD_MB`).
- Formatos aceitos: `video/mp4`, `video/quicktime`, `video/x-msvideo`, `video/x-matroska`, `video/webm`.
- API responde ao upload em < 2s após o término da transferência (processamento é assíncrono).
- Nenhum serviço guarda estado em memória/disco local entre requisições (exceto arquivos temporários do worker, apagados ao final).
- Logs estruturados em JSON com `correlationId`.
- Todas as configs por variáveis de ambiente (12-factor); `.env.example` em cada app.

---

## 3. Stack

| Camada | Tecnologia |
|--------|------------|
| Linguagem / runtime | Node.js 22 LTS + TypeScript (strict) |
| HTTP | Express 5 |
| ORM | Prisma (PostgreSQL) |
| Banco | PostgreSQL 16 |
| Cache / rate limit | Redis 7 |
| Mensageria | RabbitMQ 3.13 (com management + plugin `rabbitmq_prometheus`) — client `amqplib` |
| Object storage | MinIO (S3 compatível) — client `@aws-sdk/client-s3` + `@aws-sdk/lib-storage` + `@aws-sdk/s3-request-presigner` |
| Processamento de vídeo | FFmpeg (binário instalado na imagem do worker, chamado via `child_process.spawn`; **não** usar `fluent-ffmpeg`, que está arquivado) |
| Zip | `archiver` (streaming direto para o S3) |
| Validação | `zod` |
| Auth | `bcrypt` + `jsonwebtoken` |
| Upload | `busboy` (streaming para o S3, sem gravar em disco) |
| E-mail | `nodemailer` → Mailpit (dev) / SMTP real (prod) |
| Logs | `pino` + `pino-http` |
| Métricas | `prom-client` → Prometheus → Grafana |
| Testes | Vitest + Supertest + Testcontainers (Postgres, RabbitMQ, MinIO) |
| Qualidade | ESLint (flat config) + Prettier + `tsc --noEmit` |
| Monorepo | **pnpm workspaces** + Turborepo |
| Containers | Docker (multi-stage) + Docker Compose |
| CI/CD | GitHub Actions + GHCR |
| Docs de API | OpenAPI 3 (`docs/openapi.yaml`) servido com `swagger-ui-express` em `/docs` |
| (Opcional) Orquestração | Kubernetes (manifests em `infra/k8s`, HPA no worker) |

---

## 4. Arquitetura

### 4.1 Visão geral (C4 — containers)

```mermaid
flowchart LR
  U[Usuário / Cliente HTTP] -->|HTTPS| GW[Nginx API Gateway :8080]

  GW -->|/auth/*| AUTH[auth-service :3001]
  GW -->|/videos/*| VID[video-service :3002]

  AUTH --> PG[(PostgreSQL<br/>auth_db)]
  AUTH --> REDIS[(Redis)]

  VID --> PG2[(PostgreSQL<br/>video_db)]
  VID --> REDIS
  VID -->|upload original / presigned download| S3[(MinIO<br/>bucket fiapx-videos)]
  VID -->|outbox relay publica<br/>video.uploaded| MQ{{RabbitMQ<br/>exchange video.events}}

  MQ -->|fila video.processing| WK[processor-worker xN]
  WK -->|lê vídeo / grava zip| S3
  WK -->|video.processing.started<br/>video.processed<br/>video.failed| MQ

  MQ -->|fila video.status-updates| VID
  MQ -->|fila notification.video-failed| NOT[notification-service :3004]
  NOT --> PG3[(PostgreSQL<br/>notification_db)]
  NOT -->|SMTP| MAIL[Mailpit / SMTP]

  PROM[Prometheus] -.scrape /metrics.-> AUTH & VID & WK & NOT & MQ
  GRAF[Grafana] -.-> PROM
```

### 4.2 Serviços

| Serviço | Responsabilidade | Banco | Expõe HTTP |
|---------|------------------|-------|-----------|
| `auth-service` | Cadastro, login, emissão de JWT, `GET /auth/me` | `auth_db` | Sim |
| `video-service` | Upload, listagem de status, detalhe, download; dono do estado do vídeo; outbox; consome eventos de status | `video_db` | Sim |
| `processor-worker` | Consome `video.processing`, baixa vídeo, extrai frames com FFmpeg, gera zip, sobe no S3, publica resultado | nenhum (stateless) | Só `/health` e `/metrics` |
| `notification-service` | Consome `video.failed` (e opcionalmente `video.processed`), envia e-mail, registra log de notificações (idempotência) | `notification_db` | Só `/health` e `/metrics` |
| `gateway` (Nginx) | Ponto único de entrada, roteamento, `client_max_body_size`, `X-Request-Id` | — | Sim (:8080) |

**Database per service**: uma única instância Postgres em dev, mas **um database por serviço** (`auth_db`, `video_db`, `notification_db`), cada um com seu próprio `schema.prisma`. Nenhum serviço acessa o banco de outro.

**Autenticação entre serviços**: o `auth-service` emite o JWT (HS256, segredo `JWT_SECRET` compartilhado via env; RS256 é melhoria opcional). Os outros serviços **validam** o JWT localmente com o middleware do pacote `@fiapx/shared` — sem chamada síncrona ao auth. O token carrega `sub` (userId), `email` e `name`.

### 4.3 Fluxo principal (sequência)

```mermaid
sequenceDiagram
  autonumber
  participant C as Cliente
  participant V as video-service
  participant S3 as MinIO
  participant DB as video_db
  participant R as Outbox relay
  participant MQ as RabbitMQ
  participant W as worker
  participant N as notification

  C->>V: POST /videos (JWT, multipart)
  V->>S3: stream upload -> videos/{userId}/{videoId}/original.ext
  V->>DB: TX: INSERT video(status=PENDING) + INSERT outbox(video.uploaded)
  V-->>C: 202 Accepted [{id, status: PENDING}]
  R->>DB: SELECT outbox não publicados (FOR UPDATE SKIP LOCKED)
  R->>MQ: publish video.uploaded (persistent, confirm)
  R->>DB: UPDATE outbox.published_at, video.status=QUEUED
  MQ->>W: deliver (prefetch N)
  W->>MQ: publish video.processing.started
  W->>S3: download original -> /tmp
  W->>W: ffmpeg -> frames PNG
  W->>S3: stream zip -> videos/{userId}/{videoId}/frames.zip
  W->>MQ: publish video.processed {zipKey, frameCount}
  W->>MQ: ack
  MQ->>V: video.processed -> UPDATE status=DONE
  C->>V: GET /videos  (vê DONE)
  C->>V: GET /videos/:id/download -> URL pré-assinada
  Note over W,N: Em falha definitiva: W publica video.failed -> V marca FAILED e N envia e-mail
```

### 4.4 Máquina de estados do vídeo

```
PENDING ──(outbox publicou)──> QUEUED ──(worker começou)──> PROCESSING ──> DONE
                                  │                              │
                                  └──────────────(falha após retries)──────> FAILED
```

Regras (implementar no domínio do `video-service`, com testes):
- Transições válidas: `PENDING→QUEUED`, `QUEUED→PROCESSING`, `PROCESSING→DONE`, `PROCESSING→FAILED`, `QUEUED→FAILED`, `PROCESSING→PROCESSING` (retry, idempotente).
- Eventos fora de ordem ou duplicados não podem regredir o estado (ex.: `processing.started` chegando depois de `processed` é ignorado). `DONE` e `FAILED` são terminais.

---

## 5. Mensageria (RabbitMQ)

### 5.1 Topologia

Declarada por código no startup de cada serviço (função `assertTopology()` em `@fiapx/shared`) **e** documentada em `infra/rabbitmq/definitions.json` (carregada pelo container via `load_definitions`). Ambas devem bater.

| Recurso | Tipo | Detalhe |
|---------|------|---------|
| `video.events` | exchange `topic`, durable | Todos os eventos de domínio |
| `video.dlx` | exchange `topic`, durable | Dead letter |
| `video.processing` | queue, durable, `x-queue-type: quorum` | bind `video.uploaded`; `x-dead-letter-exchange: video.dlx`; `x-delivery-limit: 5` |
| `video.processing.retry.10s` / `.60s` / `.300s` | queue durable com `x-message-ttl` e DLX de volta para `video.events` com routing key `video.uploaded` | Retry com backoff |
| `video.processing.dlq` | queue durable | bind em `video.dlx` `#` — mensagens que esgotaram tudo |
| `video.status-updates` | queue durable | bind `video.processing.started`, `video.processed`, `video.failed` → consumida pelo `video-service` |
| `notification.video-failed` | queue durable | bind `video.failed` (+ `video.processed` se implementar e-mail de sucesso) → `notification-service` |

### 5.2 Garantias (atendem RF02)

- Mensagens publicadas com `persistent: true` e em **confirm channel** (`createConfirmChannel` + `waitForConfirms`).
- Consumidores com `noAck: false`; `ack` só depois do trabalho concluído e do evento de resultado confirmado.
- `prefetch(WORKER_CONCURRENCY)` (default 2) no worker → controla paralelismo por réplica.
- **Transactional Outbox** no `video-service`: o evento é gravado na mesma transação do vídeo; um relay (loop interno do serviço, intervalo 1s, `SELECT ... FOR UPDATE SKIP LOCKED LIMIT 50`) publica e marca `publishedAt`. Assim, se o RabbitMQ estiver fora do ar no pico, nada se perde.
- **Idempotência**: todo evento tem `eventId` (uuid). Consumidores devem tolerar duplicatas (status-update respeita máquina de estados; notification guarda `eventId` com UNIQUE; worker verifica se `frames.zip` já existe no S3 e, se existir, só republica `video.processed`).
- Reconexão automática com backoff exponencial se a conexão AMQP cair.
- Retry no worker: erro transitório → republica na fila de retry correspondente com header `x-retry-count` incrementado e dá `ack` na original. Após 3 retries (10s, 60s, 300s) **ou** erro permanente (vídeo corrompido, ffmpeg exit != 0 por formato inválido) → publica `video.failed` e dá `ack`. Erro inesperado no próprio fluxo de retry → `nack(requeue=false)` → DLQ.

### 5.3 Contratos de eventos

Definidos com `zod` em `packages/shared/src/events/` e exportados como tipos TS. Envelope comum:

```ts
type EventEnvelope<T extends string, P> = {
  eventId: string;        // uuid v4
  type: T;                // routing key
  occurredAt: string;     // ISO-8601
  correlationId: string;  // propagado do X-Request-Id
  version: 1;
  payload: P;
};
```

| type (routing key) | payload | Produtor | Consumidores |
|--------------------|---------|----------|--------------|
| `video.uploaded` | `{ videoId, userId, userEmail, userName, storageKey, originalName, mimeType, sizeBytes }` | video-service (outbox) | worker |
| `video.processing.started` | `{ videoId, userId, attempt }` | worker | video-service |
| `video.processed` | `{ videoId, userId, userEmail, zipKey, frameCount, zipSizeBytes, durationMs }` | worker | video-service, (notification) |
| `video.failed` | `{ videoId, userId, userEmail, userName, originalName, reason, errorCode, attempts }` | worker | video-service, notification |

`errorCode`: `INVALID_VIDEO`, `FFMPEG_ERROR`, `STORAGE_ERROR`, `TIMEOUT`, `UNKNOWN`.

Headers AMQP: `x-correlation-id`, `x-retry-count`, `content-type: application/json`.

---

## 6. Modelo de dados (Prisma)

Cada serviço tem `prisma/schema.prisma` próprio e migrations versionadas em `prisma/migrations/*/migration.sql` (**esses SQLs são parte do entregável “script de criação do banco”**).

### 6.1 `auth-service` → `auth_db`

```prisma
model User {
  id           String   @id @default(uuid()) @db.Uuid
  name         String
  email        String   @unique
  passwordHash String   @map("password_hash")
  createdAt    DateTime @default(now()) @map("created_at")
  updatedAt    DateTime @updatedAt @map("updated_at")
  @@map("users")
}
```

### 6.2 `video-service` → `video_db`

```prisma
enum VideoStatus { PENDING QUEUED PROCESSING DONE FAILED }

model Video {
  id            String      @id @default(uuid()) @db.Uuid
  userId        String      @map("user_id") @db.Uuid
  userEmail     String      @map("user_email")
  originalName  String      @map("original_name")
  mimeType      String      @map("mime_type")
  sizeBytes     BigInt      @map("size_bytes")
  storageKey    String      @map("storage_key")
  zipKey        String?     @map("zip_key")
  zipSizeBytes  BigInt?     @map("zip_size_bytes")
  frameCount    Int?        @map("frame_count")
  status        VideoStatus @default(PENDING)
  errorCode     String?     @map("error_code")
  errorMessage  String?     @map("error_message")
  attempts      Int         @default(0)
  createdAt     DateTime    @default(now()) @map("created_at")
  updatedAt     DateTime    @updatedAt @map("updated_at")
  processedAt   DateTime?   @map("processed_at")
  @@index([userId, createdAt(sort: Desc)])
  @@map("videos")
}

model OutboxEvent {
  id          String    @id @db.Uuid          // = eventId
  type        String
  payload     Json
  createdAt   DateTime  @default(now()) @map("created_at")
  publishedAt DateTime? @map("published_at")
  attempts    Int       @default(0)
  lastError   String?   @map("last_error")
  @@index([publishedAt, createdAt])
  @@map("outbox_events")
}

model ProcessedEvent {             // idempotência dos eventos consumidos
  eventId     String   @id @map("event_id") @db.Uuid
  processedAt DateTime @default(now()) @map("processed_at")
  @@map("processed_events")
}
```

### 6.3 `notification-service` → `notification_db`

```prisma
enum NotificationStatus { SENT FAILED }

model Notification {
  id        String             @id @default(uuid()) @db.Uuid
  eventId   String             @unique @map("event_id") @db.Uuid
  userId    String             @map("user_id") @db.Uuid
  videoId   String             @map("video_id") @db.Uuid
  channel   String             @default("email")
  recipient String
  subject   String
  status    NotificationStatus
  error     String?
  createdAt DateTime           @default(now()) @map("created_at")
  @@map("notifications")
}
```

### 6.4 Scripts de infraestrutura

- `infra/postgres/init.sql`: `CREATE DATABASE auth_db; CREATE DATABASE video_db; CREATE DATABASE notification_db;` (montado em `/docker-entrypoint-initdb.d/`).
- Migrations aplicadas no startup do container com `prisma migrate deploy` (script `start` do serviço ou job `migrate` no compose).
- `infra/minio/init.sh` (ou serviço `minio-init` com `mc`): cria bucket `fiapx-videos` e política de lifecycle (opcional: expirar originais após 7 dias).
- `infra/rabbitmq/definitions.json` + `rabbitmq.conf`.

---

## 7. API HTTP

Base via gateway: `http://localhost:8080`. Todas as respostas JSON. Erros no formato:

```json
{ "error": { "code": "VALIDATION_ERROR", "message": "…", "details": [], "requestId": "…" } }
```

### 7.1 auth-service

| Método | Rota | Auth | Body / Query | Resposta |
|--------|------|------|--------------|----------|
| POST | `/auth/register` | — | `{ name, email, password }` (senha ≥ 8, e-mail válido) | `201 { id, name, email }` / `409 EMAIL_ALREADY_EXISTS` |
| POST | `/auth/login` | — | `{ email, password }` | `200 { accessToken, tokenType: "Bearer", expiresIn }` / `401 INVALID_CREDENTIALS` |
| GET | `/auth/me` | JWT | — | `200 { id, name, email }` |

- Rate limit em `/auth/login`: 10 tentativas / 15 min por IP+email (Redis).
- Mensagem de erro de login genérica (não revelar se o e-mail existe).

### 7.2 video-service

| Método | Rota | Auth | Detalhe | Resposta |
|--------|------|------|---------|----------|
| POST | `/videos` | JWT | `multipart/form-data`, campo `videos` (1..10 arquivos) | `202 { videos: [{ id, originalName, status }] }` / `400`, `413`, `415` |
| GET | `/videos` | JWT | `?status=&page=1&pageSize=20` | `200 { data: [VideoDTO], page, pageSize, total }` |
| GET | `/videos/:id` | JWT | só do próprio usuário (senão `404`) | `200 VideoDTO` |
| GET | `/videos/:id/download` | JWT | só se `DONE` (senão `409 VIDEO_NOT_READY`) | `200 { url, expiresIn }` (URL pré-assinada S3, 15 min). Query `?redirect=true` → `302` |

`VideoDTO`: `{ id, originalName, sizeBytes, status, frameCount, errorMessage, createdAt, updatedAt, processedAt, downloadAvailable }`.

Cache: `GET /videos` cacheado no Redis por usuário+query (TTL 30s); invalidado (delete por prefixo `videos:{userId}:*`) sempre que um vídeo do usuário muda de status ou é criado.

> Atenção à URL pré-assinada: o host do MinIO precisa ser acessível pelo cliente. Usar `S3_PUBLIC_ENDPOINT` (ex.: `http://localhost:9000`) para assinar, separado do `S3_ENDPOINT` interno (`http://minio:9000`).

### 7.3 Comuns a todos os serviços

| Rota | Uso |
|------|-----|
| `GET /health` | liveness (sempre 200 se o processo está de pé) |
| `GET /ready` | readiness (checa Postgres/RabbitMQ/S3 conforme o serviço) |
| `GET /metrics` | Prometheus |
| `GET /docs` | Swagger UI (auth e video) |

---

## 8. processor-worker — detalhes

1. Consome `video.processing` com `prefetch = WORKER_CONCURRENCY`.
2. Valida mensagem com zod; inválida → `nack(false, false)` (vai para DLQ) + log de erro.
3. Idempotência: se `frames.zip` já existe no S3 → republica `video.processed` e `ack`.
4. Publica `video.processing.started`.
5. Cria diretório temporário `os.tmpdir()/fiapx/{videoId}-{attempt}`.
6. Baixa original do S3 (stream para arquivo).
7. Executa: `ffmpeg -hide_banner -loglevel error -i input -vf fps=1/${FRAME_INTERVAL_SECONDS} -q:v 2 out/frame_%05d.png` via `spawn`, com timeout `PROCESSING_TIMEOUT_SECONDS` (default 900) → mata processo e trata como `TIMEOUT`.
   - Opcional: `ffprobe` antes para validar que é vídeo e obter duração (erro → `INVALID_VIDEO`, não faz retry).
   - Se gerar 0 frames (vídeo menor que o intervalo) → capturar ao menos o primeiro frame (`-frames:v 1`).
8. Gera zip com `archiver` fazendo **stream** para o S3 (`@aws-sdk/lib-storage` `Upload`) em `videos/{userId}/{videoId}/frames.zip`.
9. Publica `video.processed` (confirmado) → `ack`.
10. `finally`: remove diretório temporário.
11. Graceful shutdown em `SIGTERM`: para de consumir (`channel.cancel`), espera jobs em andamento (até `SHUTDOWN_TIMEOUT_SECONDS`), fecha conexões.

Classificação de erros: `INVALID_VIDEO` = permanente (sem retry); `STORAGE_ERROR`, `TIMEOUT`, `FFMPEG_ERROR` genérico, `UNKNOWN` = transitórios (com retry).

Métricas específicas: `fiapx_videos_processed_total{result="success|failed"}`, `fiapx_video_processing_duration_seconds` (histogram), `fiapx_frames_extracted_total`, `fiapx_jobs_in_progress` (gauge).

Imagem Docker: `node:22-alpine` + `apk add --no-cache ffmpeg`.

Escala: `docker compose up -d --scale processor-worker=3`. No K8s: `Deployment` + `HPA` por CPU (ou KEDA por tamanho de fila — opcional).

---

## 9. notification-service — detalhes

- Consome `notification.video-failed`.
- Checa `eventId` na tabela `notifications` (UNIQUE) → se já existe, `ack` e sai.
- Envia e-mail via nodemailer (template simples em texto + HTML): assunto `"[FIAP X] Falha ao processar o vídeo {originalName}"`, corpo com motivo amigável e data.
- Grava `Notification{status: SENT}`; falha no SMTP → retry (mesma estratégia de filas de retry, máx. 3) e depois grava `FAILED`.
- Interface `Notifier` (porta) com implementação `EmailNotifier` (adapter) — permite adicionar outro canal (webhook, Slack) sem mudar o caso de uso.
- (Opcional) e-mail de sucesso em `video.processed`, controlado por `NOTIFY_ON_SUCCESS=false`.
- Em dev: Mailpit (UI em `http://localhost:8025`) para demonstrar no vídeo.

---

## 10. Estrutura do monorepo

```
fiapx-video-processor/
├── apps/
│   ├── auth-service/
│   │   ├── prisma/{schema.prisma, migrations/}
│   │   ├── src/
│   │   │   ├── domain/            # entidades, regras, erros de domínio (sem dependências externas)
│   │   │   ├── application/       # casos de uso (RegisterUser, Login, GetMe) + portas (interfaces)
│   │   │   ├── infrastructure/    # Prisma repositories, bcrypt, jwt, redis
│   │   │   ├── interfaces/http/   # routes, controllers, validators (zod), middlewares
│   │   │   ├── config/env.ts      # leitura e validação das envs com zod
│   │   │   ├── app.ts             # cria o express app (sem listen) — usado nos testes
│   │   │   └── main.ts            # bootstrap + listen + graceful shutdown
│   │   ├── test/{unit,integration}/
│   │   ├── Dockerfile
│   │   ├── .env.example
│   │   └── package.json
│   ├── video-service/             # mesma organização + src/infrastructure/{outbox,messaging,storage}
│   ├── processor-worker/          # domain/application/infrastructure (ffmpeg, s3, amqp) — sem interfaces/http além de health/metrics
│   └── notification-service/
├── packages/
│   ├── shared/                    # @fiapx/shared
│   │   └── src/
│   │       ├── events/            # schemas zod + tipos dos eventos + routing keys
│   │       ├── messaging/         # conexão amqp resiliente, confirm publisher, consumer helper, assertTopology
│   │       ├── auth/              # middleware requireAuth (verifica JWT)
│   │       ├── http/              # errorHandler, requestId, notFound, AppError
│   │       ├── observability/     # logger pino, métricas http, registry
│   │       └── storage/           # factory do S3Client
│   ├── tsconfig/                  # tsconfig base
│   └── eslint-config/
├── infra/
│   ├── nginx/nginx.conf
│   ├── postgres/init.sql
│   ├── rabbitmq/{definitions.json, rabbitmq.conf, enabled_plugins}
│   ├── minio/init.sh
│   ├── prometheus/prometheus.yml
│   ├── grafana/provisioning/{datasources,dashboards}/
│   └── k8s/                       # (opcional) manifests
├── docs/
│   ├── architecture.md            # entregável principal de documentação
│   ├── adr/                       # 0001-monorepo.md, 0002-rabbitmq.md, 0003-outbox.md, 0004-minio.md, ...
│   ├── openapi.yaml
│   └── postman/fiapx.postman_collection.json   # ou requests.http
├── e2e/                           # teste ponta a ponta contra o compose
├── .github/
│   ├── workflows/{ci.yml, cd.yml}
│   ├── pull_request_template.md
│   └── dependabot.yml
├── docker-compose.yml             # stack completa
├── docker-compose.override.yml    # dev: hot reload, portas extras
├── .env.example
├── pnpm-workspace.yaml
├── turbo.json
├── package.json                   # scripts raiz: dev, build, lint, typecheck, test, test:e2e
├── Makefile                       # atalhos: make up, make down, make logs, make seed, make scale N=3
└── README.md
```

Regras de dependência (Clean/Hexagonal): `domain` não importa nada de fora; `application` só conhece `domain` e portas; `infrastructure` e `interfaces` implementam/consomem portas. Injeção de dependência manual no `main.ts` (composition root) — sem framework de DI.

Prisma em monorepo: cada app gera seu client em local próprio (`generator client { output = "../src/generated/prisma" }`) para não haver conflito entre os três schemas.

---

## 11. Docker / Docker Compose

### 11.1 Dockerfile (padrão para cada app)

Multi-stage: `deps` (pnpm fetch/install com `--filter <app>...`) → `build` (`turbo run build --filter=<app>`, `prisma generate`) → `runtime` (`node:22-alpine`, usuário não-root, só `dist` + `node_modules` de produção + `prisma`, `HEALTHCHECK`). Usar `pnpm deploy --filter <app> --prod /out` para gerar a pasta enxuta. Contexto de build = raiz do monorepo.

### 11.2 docker-compose.yml — serviços

| Serviço | Imagem | Portas (host) | Observação |
|---------|--------|---------------|------------|
| gateway | nginx:alpine | 8080 | `client_max_body_size 500m`, `proxy_request_buffering off` em `/videos` |
| auth-service | build | 3001 (dev) | depends_on postgres/redis healthy |
| video-service | build | 3002 (dev) | depends_on postgres/redis/rabbitmq/minio healthy |
| processor-worker | build | — | `deploy.replicas: 2` |
| notification-service | build | — | |
| postgres | postgres:16-alpine | 5432 | volume `pgdata`, `init.sql` |
| redis | redis:7-alpine | 6379 | |
| rabbitmq | rabbitmq:3.13-management-alpine | 5672, 15672, 15692 | definitions carregadas |
| minio | minio/minio | 9000, 9001 | volume `miniodata` |
| minio-init | minio/mc | — | cria bucket e sai |
| mailpit | axllent/mailpit | 8025, 1025 | |
| prometheus | prom/prometheus | 9090 | |
| grafana | grafana/grafana | 3000 | dashboard provisionado |

Todos com `healthcheck`, `restart: unless-stopped`, rede `fiapx`. `docker compose up -d` na raiz deve subir **tudo** funcionando sem passos manuais.

---

## 12. Qualidade e testes

| Tipo | Ferramenta | O que cobrir |
|------|-----------|--------------|
| Unitário | Vitest | Entidades/máquina de estados do vídeo, casos de uso com portas mockadas, classificação de erros do worker, montagem do comando ffmpeg, validação de eventos, templates de e-mail |
| Integração | Vitest + Supertest + Testcontainers | Rotas HTTP com Postgres real (Prisma migrate no setup); outbox relay publicando no RabbitMQ real; worker processando um vídeo de amostra (`test/fixtures/sample.mp4`, poucos segundos) com MinIO real e gerando zip com N frames; notification gravando e enviando para Mailpit/SMTP fake |
| Contrato | zod schemas compartilhados | Teste que garante que o payload produzido por um serviço passa no schema consumido pelo outro |
| E2E | script em `e2e/` (Vitest) contra `docker compose up` | register → login → upload → polling até DONE → download → zip válido com frames; e upload de arquivo inválido → FAILED → e-mail no Mailpit |
| Carga (opcional, bom para o vídeo) | k6 (`e2e/load/upload.js`) | Pico de uploads simultâneos demonstrando que nenhum se perde (todos chegam a DONE) e escala com mais workers |

Metas: cobertura ≥ 80% de linhas em `domain` + `application` de cada app (threshold no `vitest.config.ts`, CI falha abaixo disso). Lint e typecheck sem erros. Opcional: SonarCloud no CI.

---

## 13. CI/CD (GitHub Actions)

### 13.1 `ci.yml` — em `pull_request` e `push` para qualquer branch

1. `actions/checkout` + `pnpm/action-setup` + `actions/setup-node` (cache pnpm).
2. `pnpm install --frozen-lockfile`.
3. `pnpm turbo run lint typecheck` (com cache do turbo).
4. `pnpm turbo run test:unit -- --coverage`.
5. `pnpm turbo run test:integration` (runner `ubuntu-latest` tem Docker → Testcontainers funciona).
6. Upload dos relatórios de cobertura como artifact (e comentário no PR — opcional).
7. Job `docker-build` (matrix com os 4 apps): `docker/build-push-action` com `push: false` para validar Dockerfiles.
8. (Opcional) job `e2e`: `docker compose up -d --wait` + `pnpm test:e2e`.

### 13.2 `cd.yml` — em `push` para `main` (após CI verde) e em tags `v*`

1. Login no GHCR (`GITHUB_TOKEN`, `permissions: packages: write`).
2. Matrix por app: build e push `ghcr.io/<owner>/fiapx-<app>:<sha>` e `:latest` (e `:<tag>` em releases), com cache `type=gha`.
3. Deploy (escolher um, documentar em ADR):
   - **Mínimo aceitável**: imagens publicadas + `docker-compose.prod.yml` que usa as imagens do GHCR (deploy = `docker compose pull && up -d`).
   - **Opcional**: job que aplica `infra/k8s` em um cluster (kind no próprio runner para demonstração, ou cluster real com `KUBECONFIG` em secret).

### 13.3 Repositório

- Branch `main` protegida: PR obrigatório + CI verde.
- Conventional Commits; `dependabot.yml` para npm, docker e actions.
- Secrets nunca commitados; `.env` no `.gitignore`.

---

## 14. Observabilidade

- **Logs**: pino JSON; campos `service`, `level`, `msg`, `correlationId`, `userId`, `videoId`. `X-Request-Id` gerado no gateway (ou no serviço se ausente), propagado para o header AMQP `x-correlation-id` e para o envelope do evento.
- **Métricas**: `prom-client` com default metrics + `http_request_duration_seconds{method,route,status}` + métricas do worker (seção 8). RabbitMQ expõe em `:15692/metrics` (tamanho das filas — útil para mostrar o pico sendo absorvido).
- **Grafana**: dashboard provisionado `infra/grafana/provisioning/dashboards/fiapx.json` com: requisições/s e latência p95 por serviço, vídeos processados (sucesso/falha), duração de processamento p50/p95, profundidade das filas `video.processing` e DLQ, jobs em andamento por worker.

---

## 15. Segurança

- Senhas com bcrypt (cost 10–12). Nunca logar senha/token.
- JWT expira em 1h (`JWT_EXPIRES_IN`). Segredo ≥ 32 chars via env.
- `helmet`, `cors` configurável, `express.json({ limit: '1mb' })`.
- Autorização por dono: toda consulta de vídeo filtra por `userId` do token; vídeo de outro usuário retorna `404`.
- Validação do upload: MIME + extensão + tamanho (no busboy, abortar ao passar do limite) e, no worker, `ffprobe` como validação real.
- Nomes de arquivo do usuário nunca usados como chave no S3 (chave = `videoId` + extensão normalizada).
- Bucket privado; acesso só por URL pré-assinada de curta duração.
- Containers rodando como usuário não-root.

---

## 16. Variáveis de ambiente (principais)

| Var | Serviços | Exemplo |
|-----|----------|---------|
| `NODE_ENV`, `PORT`, `LOG_LEVEL` | todos | `development`, `3002`, `info` |
| `DATABASE_URL` | auth, video, notification | `postgresql://fiapx:fiapx@postgres:5432/video_db` |
| `REDIS_URL` | auth, video | `redis://redis:6379` |
| `RABBITMQ_URL` | video, worker, notification | `amqp://fiapx:fiapx@rabbitmq:5672` |
| `JWT_SECRET`, `JWT_EXPIRES_IN` | auth (emite), video (valida) | `change-me-…`, `1h` |
| `S3_ENDPOINT`, `S3_PUBLIC_ENDPOINT`, `S3_REGION`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `S3_BUCKET`, `S3_FORCE_PATH_STYLE` | video, worker | `http://minio:9000`, `http://localhost:9000`, `us-east-1`, …, `fiapx-videos`, `true` |
| `MAX_UPLOAD_MB`, `MAX_FILES_PER_UPLOAD`, `DOWNLOAD_URL_TTL_SECONDS` | video | `500`, `10`, `900` |
| `OUTBOX_POLL_INTERVAL_MS`, `OUTBOX_BATCH_SIZE` | video | `1000`, `50` |
| `WORKER_CONCURRENCY`, `FRAME_INTERVAL_SECONDS`, `PROCESSING_TIMEOUT_SECONDS`, `MAX_RETRIES` | worker | `2`, `20`, `900`, `3` |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASS`, `MAIL_FROM`, `NOTIFY_ON_SUCCESS` | notification | `mailpit`, `1025`, , , `FIAP X <no-reply@fiapx.local>`, `false` |

Cada serviço valida suas envs com zod em `config/env.ts` e falha no boot se faltar algo.

---

## 17. Plano de implementação (ordem sugerida para o agente)

Cada fase termina com testes passando e commit. Não avançar sem o critério de aceite da fase.

| Fase | Entrega | Critério de aceite |
|------|---------|--------------------|
| 0 | Scaffold do monorepo: pnpm + turbo, tsconfig/eslint/prettier compartilhados, `packages/shared` vazio, README inicial, `.gitignore`, `.editorconfig` | `pnpm install && pnpm lint && pnpm typecheck` passam |
| 1 | Infra local: `docker-compose.yml` com postgres, redis, rabbitmq (definitions), minio + init, mailpit, prometheus, grafana; `init.sql` | `docker compose up -d --wait` sobe tudo healthy; bucket existe; filas visíveis no management |
| 2 | `@fiapx/shared`: logger, http (errors, requestId), auth middleware, eventos zod, messaging (conexão resiliente, confirm publisher, consumer com ack manual, assertTopology), métricas, s3 factory | Testes unitários do shared; teste de integração publish/consume com Testcontainers |
| 3 | `auth-service` completo + Dockerfile + OpenAPI | register/login/me funcionando via gateway; testes unit + integração; cobertura ≥ 80% |
| 4 | `video-service`: upload streaming p/ MinIO, Prisma, outbox + relay, listagem/detalhe/download, cache Redis, consumer de status | Upload retorna 202 e evento aparece na fila `video.processing`; derrubar RabbitMQ, fazer upload, subir RabbitMQ → evento é publicado (prova do outbox) |
| 5 | `processor-worker`: ffmpeg, zip streaming, retries, DLQ, idempotência, graceful shutdown | Vídeo de amostra vira zip com frames no MinIO; status DONE; vídeo corrompido → FAILED sem retry; 2+ vídeos processados em paralelo |
| 6 | `notification-service` | Vídeo inválido gera e-mail visível no Mailpit; evento duplicado não gera e-mail duplicado |
| 7 | Gateway Nginx + docs Swagger + coleção Postman/`.http` | Todo o fluxo funciona só por `:8080` |
| 8 | Observabilidade: métricas em todos os serviços, dashboard Grafana | Dashboard mostra filas e processamento durante um upload em lote |
| 9 | CI/CD: `ci.yml`, `cd.yml`, dependabot, PR template | PR roda CI verde; merge em main publica imagens no GHCR |
| 10 | Testes E2E + (opcional) k6 | `pnpm test:e2e` passa contra o compose |
| 11 | Documentação final: `docs/architecture.md` (contexto, C4, sequências, decisões, trade-offs, como escalar), ADRs, README (como rodar, URLs, credenciais de dev) | Revisão do checklist da seção 2.3 |
| 12 (opcional) | `infra/k8s`: Deployments, Services, ConfigMaps/Secrets, HPA do worker, Ingress | `kubectl apply -k infra/k8s` em kind funciona |

---

## 18. Definition of Done (projeto)

- [ ] `git clone && cp .env.example .env && docker compose up -d` sobe o sistema inteiro.
- [ ] Usuário consegue: cadastrar, logar, enviar 1+ vídeos, listar status, baixar zip com frames.
- [ ] Vários vídeos processam em paralelo; escalar workers aumenta a vazão.
- [ ] Pico de uploads não perde requisições (demonstrável com k6 ou script + gráfico da fila).
- [ ] Falha no processamento notifica o usuário por e-mail (visível no Mailpit).
- [ ] Rotas de vídeo exigem JWT; usuário não acessa vídeo de outro.
- [ ] Dados persistem após `docker compose restart` (volumes).
- [ ] Testes unit/integração/e2e passando; cobertura ≥ 80% em domínio/aplicação.
- [ ] CI verde em PR; CD publicando imagens no GHCR.
- [ ] `docs/architecture.md`, ADRs, OpenAPI, migrations SQL e scripts de infra commitados.
- [ ] Repositório público (ou acesso concedido) no GitHub.

---

## 19. Roteiro sugerido para o vídeo (≤ 10 min)

1. (1 min) Problema e objetivo — protótipo vs. produto.
2. (2 min) Arquitetura: diagrama C4, por que microsserviços + RabbitMQ + outbox + MinIO; requisitos → solução (tabela da seção 2).
3. (1 min) Repositório: monorepo, camadas, testes, pipeline CI/CD rodando no GitHub.
4. (4 min) Demo: `docker compose up`; register/login; upload de 3 vídeos; listagem mudando de status; Grafana/RabbitMQ mostrando fila e workers; download do zip e abrir frames; upload de arquivo inválido → FAILED → e-mail no Mailpit; `--scale processor-worker=4`.
5. (1 min) Resiliência: derrubar RabbitMQ durante upload e mostrar que nada se perde (outbox).
6. (1 min) Próximos passos / trade-offs.

---

## 20. Fora de escopo (não implementar a menos que sobre tempo)

- Frontend web (a API + Swagger/Postman bastam; se fizer, um SPA mínimo em `apps/web`).
- Refresh token, recuperação de senha, OAuth.
- Upload multipart resumível / upload direto do cliente ao S3 via presigned PUT (bom ADR de “evolução futura”).
- Multi-região, CDN.
