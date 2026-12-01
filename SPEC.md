# SPEC — FIAP X: Sistema de Processamento de Vídeos (Hackathon SOAT Fase 5)

> Documento de especificação técnica para o agente/desenvolvedor que vai implementar o projeto.
> Fonte: `POSTECH - SOAT - Fase 5 - Hacka.pdf`. Tudo marcado como **[OBRIGATÓRIO]** vem diretamente do enunciado; o resto são decisões de arquitetura tomadas aqui para cumprir esses requisitos (podem ser ajustadas, mas mudanças devem virar um ADR em `docs/adr/`).
>
> **Decisão de infraestrutura:** toda a infra roda na **AWS** e é criada com **Terraform**. Entrada pelo **Amazon API Gateway (HTTP API)**, que encaminha via **VPC Link** para um **ALB interno**; containers no **ECS Fargate** com imagens no **ECR**. Mensageria com **Amazon SQS** (fan-out via **SNS**), arquivos no **S3**, banco no **RDS PostgreSQL**, cache no **ElastiCache Redis**, e-mail via **SES**. Em desenvolvimento local, os serviços AWS são emulados com **LocalStack** e o gateway com **Nginx**, dentro do Docker Compose.
>
> **Consequência do API Gateway no upload:** o API Gateway aceita no máximo **10 MB** por requisição e **30 s** de timeout, então o vídeo **não passa pela API**. A API devolve uma **URL pré-assinada (presigned POST)** e o cliente envia o arquivo **direto para o S3**. O S3 avisa o `video-service` por uma notificação de evento numa fila SQS (seção 4.3).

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
| RF01 | Processar mais de um vídeo ao mesmo tempo | Workers consumindo fila SQS com concorrência interna (`WORKER_CONCURRENCY`) e múltiplas tasks no ECS com auto scaling pelo tamanho da fila |
| RF02 | Em picos, não perder nenhuma requisição | Upload vai direto ao S3 (não depende da capacidade da API); a notificação do S3 cai numa fila SQS durável; registro no banco + evento via Transactional Outbox; SQS retém até 14 dias; mensagem só é apagada após sucesso; redrive para DLQ; throttling no API Gateway protege os serviços |
| RF03 | Sistema protegido por usuário e senha | `auth-service` com cadastro/login, senha com bcrypt, JWT nas demais rotas |
| RF04 | Listagem de status dos vídeos do usuário | `GET /videos` (paginado) e `GET /videos/:id` |
| RF05 | Notificar o usuário em caso de erro (e-mail ou outro meio) | `notification-service` consome `video.failed` e envia e-mail via Amazon SES (Mailpit/SMTP em dev) |
| RF06 (implícito) | Upload de vídeo e download do zip | `POST /videos` devolve URL pré-assinada de upload no S3; `GET /videos/:id/download` devolve URL pré-assinada do zip |

### 2.2 Técnicos [OBRIGATÓRIO]

| ID   | Requisito | Como atender |
|------|-----------|--------------|
| RT01 | Persistir os dados | RDS PostgreSQL (via Prisma) + S3 (arquivos) |
| RT02 | Arquitetura escalável | API Gateway gerenciado → ALB interno → serviços stateless no ECS Fargate; upload direto no S3; fila entre API e processamento; workers com auto scaling baseado na fila |
| RT03 | Versionado no GitHub | Monorepo único no GitHub |
| RT04 | Testes que garantam qualidade | Unitários + integração (Testcontainers + LocalStack) + e2e; cobertura mínima 80% em `domain`/`application` |
| RT05 | CI/CD | GitHub Actions: CI em PR; CD em `main` (push no ECR + deploy no ECS), autenticando na AWS via OIDC |

### 2.3 Entregáveis [OBRIGATÓRIO]

- [ ] Documentação da arquitetura proposta (`docs/architecture.md` + diagramas).
- [ ] Script de criação do banco de dados e demais recursos: migrations Prisma em SQL + `infra/postgres/init.sql` + **Terraform** (`infra/terraform`) para todos os recursos AWS + script LocalStack (`infra/localstack/init-aws.sh`) para o ambiente local.
- [ ] Link do(s) repositório(s) no GitHub.
- [ ] Vídeo de até 10 minutos: documentação, arquitetura escolhida, projeto funcionando (roteiro sugerido na seção 19).

### 2.4 Não funcionais (definidos nesta spec)

- Upload máximo por arquivo: 500 MB (configurável `MAX_UPLOAD_MB`).
- Formatos aceitos: `video/mp4`, `video/quicktime`, `video/x-msvideo`, `video/x-matroska`, `video/webm`.
- Toda chamada à API responde em < 2s (o upload do arquivo vai direto para o S3; o processamento é assíncrono). Nenhuma rota pode depender de corpo > 10 MB nem passar de 29 s (limites do API Gateway).
- Nenhum serviço guarda estado em memória/disco local entre requisições (exceto arquivos temporários do worker, apagados ao final).
- Logs estruturados em JSON com `correlationId`.
- Todas as configs por variáveis de ambiente (12-factor); `.env.example` em cada app.
- O mesmo código roda contra LocalStack (local) e AWS real; a única diferença é a variável `AWS_ENDPOINT_URL` (presente só no local).

---

## 3. Stack

| Camada | Local (Docker Compose) | AWS |
|--------|------------------------|-----|
| Runtime | Node.js 22 LTS + TypeScript (strict) + Express 5 | idem, em containers no **ECS Fargate** |
| Entrada HTTP | Nginx (gateway) | **API Gateway HTTP API** (rotas, throttling, CORS, access logs) → **VPC Link** → **ALB interno** (roteamento por path para os target groups do ECS) |
| ORM / Banco | Prisma + PostgreSQL 16 | Prisma + **RDS PostgreSQL 16** |
| Cache / rate limit | Redis 7 | **ElastiCache Redis** |
| Mensageria | SNS + SQS no **LocalStack** | **Amazon SNS + Amazon SQS** (standard) |
| Object storage | S3 no LocalStack | **Amazon S3** |
| E-mail | Mailpit (SMTP) | **Amazon SES** |
| Segredos | `.env` | **Secrets Manager** / SSM Parameter Store, injetados na task definition |
| Registro de imagens | build local | **Amazon ECR** |
| Logs / métricas | pino (stdout) + Prometheus + Grafana | **CloudWatch Logs**, **CloudWatch Metrics/Alarms/Dashboard**, Container Insights |
| IaC | `infra/localstack/init-aws.sh` | **Terraform** (`infra/terraform`) |

Bibliotecas:

| Uso | Lib |
|-----|-----|
| SQS / SNS | `@aws-sdk/client-sqs`, `@aws-sdk/client-sns` |
| S3 | `@aws-sdk/client-s3`, `@aws-sdk/lib-storage`, `@aws-sdk/s3-request-presigner` (download), `@aws-sdk/s3-presigned-post` (upload com limite de tamanho e content-type) |
| E-mail | `@aws-sdk/client-sesv2` (prod) e `nodemailer` (local), atrás da mesma porta `Notifier` |
| Processamento de vídeo | FFmpeg/ffprobe (binário na imagem do worker, via `child_process.spawn`; **não** usar `fluent-ffmpeg`, que está arquivado) |
| Zip | `archiver` (streaming direto para o S3) |
| Validação | `zod` |
| Auth | `bcrypt` + `jsonwebtoken` |
| Logs | `pino` + `pino-http` |
| Métricas | `prom-client` (endpoint `/metrics`) |
| Concorrência no consumer | `p-limit` |
| Testes | Vitest + Supertest + Testcontainers (`@testcontainers/postgresql`, `@testcontainers/localstack`) |
| Qualidade | ESLint (flat config) + Prettier + `tsc --noEmit` |
| Monorepo | **npm workspaces** + Turborepo |
| Docs de API | OpenAPI 3 (`docs/openapi.yaml`) servido com `swagger-ui-express` em `/docs` |

---

## 4. Arquitetura

### 4.1 Visão geral (C4 — containers, na AWS)

```mermaid
flowchart LR
  U[Usuário / Cliente HTTP] -->|HTTPS| APIGW[API Gateway<br/>HTTP API]
  U -->|PUT/POST do vídeo<br/>URL pré-assinada| S3
  APIGW -->|VPC Link| ALB[ALB interno]

  subgraph ECS[ECS Fargate cluster - imagens do ECR]
    AUTH[auth-service]
    VID[video-service]
    WK[processor-worker xN<br/>auto scaling pela fila]
    NOT[notification-service]
  end

  ALB -->|/auth/*| AUTH
  ALB -->|/videos/*| VID

  AUTH --> RDS[(RDS PostgreSQL<br/>auth_db)]
  AUTH --> REDIS[(ElastiCache Redis)]

  VID --> RDS2[(RDS PostgreSQL<br/>video_db)]
  VID --> REDIS
  VID -->|gera URLs pré-assinadas| S3[(S3<br/>fiapx-videos)]
  S3 -->|ObjectCreated<br/>videos/*/original.*| Q0[[SQS video-uploads]]
  Q0 --> VID
  VID -->|outbox relay publica<br/>video.uploaded| SNS{{SNS topic<br/>fiapx-video-events}}

  SNS -->|filtro: video.uploaded| Q1[[SQS video-processing]]
  SNS -->|filtro: started/processed/failed| Q2[[SQS video-status-updates]]
  SNS -->|filtro: video.failed| Q3[[SQS notifications]]

  Q1 --> WK
  WK -->|lê vídeo / grava zip| S3
  WK -->|video.processing.started<br/>video.processed<br/>video.failed| SNS

  Q2 --> VID
  Q3 --> NOT
  NOT --> RDS3[(RDS PostgreSQL<br/>notification_db)]
  NOT --> SES[Amazon SES]

  Q1 -.redrive.-> DLQ1[[DLQs]]
  Q2 -.redrive.-> DLQ1
  Q3 -.redrive.-> DLQ1

  CW[CloudWatch Logs / Metrics / Alarms] -.-> ECS
  CW -.-> Q1
```

Localmente o desenho é o mesmo, trocando: API Gateway + ALB → Nginx, RDS → container Postgres, ElastiCache → container Redis, SNS/SQS/S3 → LocalStack, SES → Mailpit, CloudWatch → Prometheus + Grafana.

### 4.2 Serviços

| Serviço | Responsabilidade | Banco | Expõe HTTP |
|---------|------------------|-------|-----------|
| `auth-service` | Cadastro, login, emissão de JWT, `GET /auth/me` | `auth_db` | Sim |
| `video-service` | Gera URLs de upload/download, listagem de status, detalhe; dono do estado do vídeo; consome notificações de upload do S3; outbox; consome eventos de status | `video_db` | Sim |
| `processor-worker` | Consome `video-processing`, baixa vídeo, extrai frames com FFmpeg, gera zip, sobe no S3, publica resultado | nenhum (stateless) | Só `/health` e `/metrics` |
| `notification-service` | Consome `notifications`, envia e-mail, registra log de notificações (idempotência) | `notification_db` | Só `/health` e `/metrics` |
| Gateway | Ponto único de entrada: **API Gateway HTTP API** (+ ALB interno) na AWS, **Nginx** local | — | Sim |

**API Gateway — o que ele faz aqui:**
- Rotas explícitas (`ANY /auth/{proxy+}`, `ANY /videos/{proxy+}`, `ANY /videos`) com integração privada via **VPC Link** para o listener do **ALB interno**; o ALB distribui para os target groups `auth` e `video`. Nenhum serviço fica exposto à internet.
- **Throttling** no stage (`$default`): ex. rate 100 req/s, burst 200; limite mais baixo na rota `POST /auth/login`.
- **CORS** configurado no API Gateway.
- **Access logs** em JSON no CloudWatch Logs (requestId, ip, rota, status, latência, `integrationLatency`).
- Injeta o `$context.requestId` no header `X-Request-Id` (parameter mapping) → vira o `correlationId` nos serviços.
- A validação do JWT continua nos serviços (HS256). Melhoria opcional, registrar em ADR se fizer: trocar para RS256 + endpoint JWKS no `auth-service` e usar o **JWT authorizer** nativo do HTTP API.

**Database per service**: uma única instância (RDS ou container), mas **um database por serviço** (`auth_db`, `video_db`, `notification_db`), cada um com seu próprio `schema.prisma`. Nenhum serviço acessa o banco de outro.

**Autenticação entre serviços**: o `auth-service` emite o JWT (HS256, segredo `JWT_SECRET` vindo do Secrets Manager). Os outros serviços **validam** o JWT localmente com o middleware do pacote `@fiapx/shared` — sem chamada síncrona ao auth. O token carrega `sub` (userId), `email` e `name`.

**Por que SNS + SQS e não só SQS:** os eventos do worker precisam chegar a mais de um consumidor (`video.failed` vai para o `video-service` **e** para o `notification-service`). SQS sozinho é ponto a ponto; o SNS faz o fan-out com **filtro por atributo** (`eventType`) para cada fila. Registrar isso em `docs/adr/0002-sns-sqs.md`.

**Por que SQS standard e não FIFO:** throughput sem limite e mais simples; a ordem não é garantida e pode haver entrega duplicada, o que já é tratado pela máquina de estados e pela idempotência (seção 5.3).

### 4.3 Fluxo principal (sequência)

```mermaid
sequenceDiagram
  autonumber
  participant C as Cliente
  participant GW as API Gateway
  participant V as video-service
  participant S3 as S3
  participant QU as SQS video-uploads
  participant DB as video_db
  participant R as Outbox relay
  participant SNS as SNS
  participant Q as SQS video-processing
  participant W as worker
  participant N as notification

  C->>GW: POST /videos {files:[{originalName,mimeType,sizeBytes}]} (JWT)
  GW->>V: VPC Link -> ALB -> video-service
  V->>DB: INSERT video(status=AWAITING_UPLOAD)
  V-->>C: 201 [{id, upload:{url, fields, expiresIn}}]
  C->>S3: POST multipart direto no S3 (presigned POST) -> videos/{userId}/{videoId}/original.ext
  S3->>QU: evento s3:ObjectCreated
  QU->>V: consumer de uploads
  V->>S3: HeadObject (confere tamanho/content-type)
  V->>DB: TX: UPDATE video(status=PENDING, sizeBytes) + INSERT outbox(video.uploaded)
  R->>DB: SELECT outbox não publicados (FOR UPDATE SKIP LOCKED)
  R->>SNS: Publish video.uploaded (attr eventType)
  R->>DB: UPDATE outbox.published_at, video.status=QUEUED
  SNS->>Q: entrega (filtro eventType=video.uploaded)
  W->>Q: ReceiveMessage (long polling 20s)
  W->>SNS: Publish video.processing.started
  W->>S3: download original -> /tmp
  W->>W: ffmpeg -> frames PNG (heartbeat estende visibility)
  W->>S3: stream zip -> videos/{userId}/{videoId}/frames.zip
  W->>SNS: Publish video.processed {zipKey, frameCount}
  W->>Q: DeleteMessage
  SNS->>V: via SQS video-status-updates -> UPDATE status=DONE
  C->>V: GET /videos  (vê DONE)
  C->>V: GET /videos/:id/download -> URL pré-assinada do S3
  Note over W,N: Em falha definitiva: W publica video.failed -> V marca FAILED e N envia e-mail (SES)
```

### 4.4 Máquina de estados do vídeo

```
AWAITING_UPLOAD ──(S3 avisou o upload)──> PENDING ──(outbox publicou)──> QUEUED ──(worker começou)──> PROCESSING ──> DONE
       │                                                                    │                              │
       └──(sem upload em UPLOAD_EXPIRATION_MINUTES)──> EXPIRED               └──────(falha após retries)────────> FAILED
```

Regras (implementar no domínio do `video-service`, com testes):
- `AWAITING_UPLOAD→PENDING` quando chega o evento do S3; `AWAITING_UPLOAD→EXPIRED` por um job periódico do `video-service` (a cada 5 min, vídeos sem upload há mais de `UPLOAD_EXPIRATION_MINUTES`, default 60). `EXPIRED` é terminal; evento do S3 tardio para vídeo expirado é ignorado (e o objeto apagado).
- Transições válidas após o upload: `PENDING→QUEUED`, `QUEUED→PROCESSING`, `PROCESSING→DONE`, `PROCESSING→FAILED`, `QUEUED→FAILED`, `PROCESSING→PROCESSING` (retry, idempotente). Também aceitar `QUEUED→DONE` e `PENDING→PROCESSING/DONE/FAILED`, porque com SQS standard o evento do worker pode chegar antes da confirmação do outbox.
- Eventos fora de ordem ou duplicados não podem regredir o estado (ex.: `processing.started` chegando depois de `processed` é ignorado). `DONE` e `FAILED` são terminais.

---

## 5. Mensageria (Amazon SNS + SQS)

### 5.1 Topologia

Definida em **Terraform** (`infra/terraform/modules/messaging`) para a AWS e em **`infra/localstack/init-aws.sh`** (montado em `/etc/localstack/init/ready.d/`) para o local. Os nomes vêm de variáveis de ambiente (`SNS_TOPIC_ARN`, `SQS_*_URL`); os serviços **não** criam recursos em runtime.

| Recurso | Tipo | Configuração |
|---------|------|--------------|
| `fiapx-video-uploads` | SQS standard | Destino da **notificação de evento do S3** (`s3:ObjectCreated:*`, filtro de prefixo `videos/` e sufixo não aplicável — filtrar `original.` no consumer). Queue policy permite `sqs:SendMessage` do bucket (`aws:SourceArn`). Visibility 60s; redrive `maxReceiveCount = 5` → `fiapx-video-uploads-dlq` |
| `fiapx-video-uploads-dlq` | SQS standard | Retenção 14 dias; alarme se > 0 |
| `fiapx-video-events` | SNS topic standard | Todos os eventos de domínio; cada publish leva o atributo `eventType` (String) |
| `fiapx-video-processing` | SQS standard | Assinatura do tópico com **filter policy** `{"eventType": ["video.uploaded"]}`, **raw message delivery = true**; `VisibilityTimeout = 300s`; `ReceiveMessageWaitTimeSeconds = 20`; `MessageRetentionPeriod = 14 dias`; redrive `maxReceiveCount = 5` → DLQ |
| `fiapx-video-processing-dlq` | SQS standard | Retenção 14 dias; alarme CloudWatch se `ApproximateNumberOfMessagesVisible > 0` |
| `fiapx-video-status-updates` | SQS standard | Filtro `["video.processing.started", "video.processed", "video.failed"]`, raw delivery; visibility 60s; redrive `maxReceiveCount = 5` → `fiapx-video-status-updates-dlq` |
| `fiapx-notifications` | SQS standard | Filtro `["video.failed"]` (+ `video.processed` se `NOTIFY_ON_SUCCESS`); raw delivery; visibility 60s; redrive → `fiapx-notifications-dlq` |
| Queue policies | — | Cada fila de eventos permite `sqs:SendMessage` apenas do ARN do tópico; a de uploads, apenas do bucket |

**Mensagem do S3** (fila `fiapx-video-uploads`): o corpo **não** é o nosso envelope, é o formato de evento do S3 (`Records[].s3.object.key`, `size`, `eTag`). O consumer:
1. ignora `s3:TestEvent` (enviado quando a notificação é configurada) apagando a mensagem;
2. faz `decodeURIComponent` da chave (vem URL-encoded, `+` = espaço) e extrai `userId`/`videoId` do padrão `videos/{userId}/{videoId}/original.{ext}`; chave fora do padrão → loga e apaga;
3. busca o vídeo; se não existir ou já tiver passado de `AWAITING_UPLOAD` → apaga (idempotente);
4. `HeadObject` para conferir tamanho e content-type; se inválido → marca `FAILED` (`INVALID_UPLOAD`), apaga o objeto;
5. numa transação: status `PENDING`, grava `sizeBytes` real e insere `video.uploaded` no outbox; depois apaga a mensagem.
| Criptografia | — | SSE-SQS e SSE no SNS habilitados |

### 5.2 Garantias (atendem RF02)

- **Durabilidade**: SNS e SQS são gerenciados e duráveis; mensagens ficam até 14 dias na fila. Picos se acumulam na fila e o auto scaling aumenta os workers.
- **Exclusão só após sucesso**: o consumer só chama `DeleteMessage` depois que o trabalho terminou e o evento de resultado foi publicado com sucesso no SNS. Se o processo morrer no meio, a mensagem volta a ficar visível após o visibility timeout e outro worker a pega.
- **Transactional Outbox** no `video-service`: o evento é gravado na mesma transação do vídeo; um relay (loop interno do serviço, intervalo 1s, `SELECT ... FOR UPDATE SKIP LOCKED LIMIT 50`) publica no SNS e marca `publishedAt`. Assim, se o SNS falhar ou houver erro de rede no pico, nada se perde. Usar `PublishBatch` (até 10 por chamada) quando houver vários eventos.
- **Heartbeat de visibility**: processamento de vídeo pode passar do visibility timeout. O consumer chama `ChangeMessageVisibility` a cada `VISIBILITY_HEARTBEAT_SECONDS` (default 60s) estendendo para mais 300s enquanto o job estiver rodando. Limite: 12h no total.
- **At-least-once / idempotência**: SQS standard pode entregar duplicado. Todo evento tem `eventId` (uuid). O `video-service` registra em `processed_events` e respeita a máquina de estados; o `notification-service` usa `eventId` UNIQUE; o worker verifica se `frames.zip` já existe no S3 e, se existir, só republica `video.processed` e apaga a mensagem.
- **Retry com backoff** no worker (sem filas extras): em erro transitório, o worker **não apaga** a mensagem e chama `ChangeMessageVisibility` com atraso conforme `ApproximateReceiveCount` (1 → 10s, 2 → 60s, 3 → 300s). Quando `ApproximateReceiveCount > MAX_RETRIES` (default 3) **ou** erro permanente (vídeo inválido) → publica `video.failed` e apaga a mensagem. Se nem isso der certo (ex.: SNS fora), a mensagem continua voltando até `maxReceiveCount = 5` e vai para a DLQ.
- **Mensagem malformada** (não passa no schema zod): loga erro e não apaga; ela vai para a DLQ pelo redrive. O valor de `maxReceiveCount` (5) deve ser sempre maior que `MAX_RETRIES` (3).
- **Tamanho**: payloads pequenos (< 2 KB); o limite do SQS/SNS é 256 KB. Arquivos nunca trafegam na fila, só chaves do S3.
- **Redrive manual**: documentar no README como reprocessar a DLQ (`aws sqs start-message-move-task`).

### 5.3 Contratos de eventos

Definidos com `zod` em `packages/shared/src/events/` e exportados como tipos TS. O corpo da mensagem (raw delivery) é o envelope JSON:

```ts
type EventEnvelope<T extends string, P> = {
  eventId: string;        // uuid v4
  type: T;                // igual ao atributo SNS eventType
  occurredAt: string;     // ISO-8601
  correlationId: string;  // propagado do X-Request-Id
  version: 1;
  payload: P;
};
```

Atributos de mensagem SNS (viram `MessageAttributes` no SQS com raw delivery): `eventType` (usado nos filtros) e `correlationId`.

| type | payload | Produtor | Consumidores (fila) |
|------|---------|----------|---------------------|
| `video.uploaded` | `{ videoId, userId, userEmail, userName, storageKey, originalName, mimeType, sizeBytes }` | video-service (outbox) | worker (`video-processing`) |
| `video.processing.started` | `{ videoId, userId, attempt }` | worker | video-service (`video-status-updates`) |
| `video.processed` | `{ videoId, userId, userEmail, zipKey, frameCount, zipSizeBytes, durationMs }` | worker | video-service, (notification se habilitado) |
| `video.failed` | `{ videoId, userId, userEmail, userName, originalName, reason, errorCode, attempts }` | worker | video-service, notification (`notifications`) |

`errorCode`: `INVALID_VIDEO`, `FFMPEG_ERROR`, `STORAGE_ERROR`, `TIMEOUT`, `UNKNOWN` (worker) e `INVALID_UPLOAD` (video-service, sem evento `video.failed` — só atualiza o status).

### 5.4 Componentes de mensageria em `@fiapx/shared`

- `EventPublisher` (porta) → `SnsEventPublisher` (adapter): `publish(envelope)` e `publishBatch(envelopes)`, sempre preenchendo o atributo `eventType`.
- `SqsConsumer`: loop de long polling próprio (não usar libs de terceiros), com:
  - `ReceiveMessage` com `MaxNumberOfMessages = min(10, vagas livres)`, `WaitTimeSeconds = 20`, `MessageSystemAttributeNames: ["ApproximateReceiveCount"]`, `MessageAttributeNames: ["All"]`;
  - concorrência limitada por `p-limit(concurrency)`;
  - heartbeat de visibility por mensagem em processamento;
  - `handler(envelope, ctx)` retorna `{ action: "delete" } | { action: "retry", delaySeconds }` (ou lança erro → retry padrão);
  - parada graciosa: `stop()` para de buscar novas e espera as em andamento até um timeout;
  - backoff exponencial se a própria chamada `ReceiveMessage` falhar.
- Cliente AWS criado por factory que lê `AWS_REGION` e, se presente, `AWS_ENDPOINT_URL` (LocalStack). Na AWS as credenciais vêm da **IAM task role** (nunca de chave fixa).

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
enum VideoStatus { AWAITING_UPLOAD PENDING QUEUED PROCESSING DONE FAILED EXPIRED }

model Video {
  id            String      @id @default(uuid()) @db.Uuid
  userId        String      @map("user_id") @db.Uuid
  userEmail     String      @map("user_email")
  originalName  String      @map("original_name")
  mimeType      String      @map("mime_type")
  sizeBytes     BigInt      @map("size_bytes")       // declarado no POST; atualizado com o real após o upload
  storageKey    String      @map("storage_key")
  uploadedAt    DateTime?   @map("uploaded_at")
  zipKey        String?     @map("zip_key")
  zipSizeBytes  BigInt?     @map("zip_size_bytes")
  frameCount    Int?        @map("frame_count")
  status        VideoStatus @default(AWAITING_UPLOAD)
  errorCode     String?     @map("error_code")
  errorMessage  String?     @map("error_message")
  attempts      Int         @default(0)
  createdAt     DateTime    @default(now()) @map("created_at")
  updatedAt     DateTime    @updatedAt @map("updated_at")
  processedAt   DateTime?   @map("processed_at")
  @@index([userId, createdAt(sort: Desc)])
  @@index([status, createdAt])                      // job de expiração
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

- `infra/postgres/init.sql`: `CREATE DATABASE auth_db; CREATE DATABASE video_db; CREATE DATABASE notification_db;` (local: montado em `/docker-entrypoint-initdb.d/`; AWS: executado uma vez contra o RDS — documentar no README, ou via provider `cyrilgdn/postgresql` no Terraform).
- Migrations aplicadas com `prisma migrate deploy` no entrypoint do container (Prisma usa advisory lock, então várias tasks subindo juntas não conflitam).
- `infra/localstack/init-aws.sh`: cria bucket S3 (com CORS para POST do navegador/cliente), notificação de evento do bucket → fila `fiapx-video-uploads`, tópico SNS, filas SQS + DLQs + redrive + assinaturas com filter policy e raw delivery, e verifica identidade SES. **Deve espelhar o Terraform.**
- `infra/terraform/`: ver seção 11.3.

---

## 7. API HTTP

Base: local `http://localhost:8080` (Nginx); AWS: URL do stage do API Gateway (`https://{apiId}.execute-api.{region}.amazonaws.com`). Todas as respostas JSON. Erros no formato:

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
| POST | `/videos` | JWT | JSON `{ files: [{ originalName, mimeType, sizeBytes }] }` (1..10 itens; valida MIME, extensão e `sizeBytes ≤ MAX_UPLOAD_MB`) | `201 { videos: [{ id, originalName, status: "AWAITING_UPLOAD", upload: { url, fields, expiresIn } }] }` / `400`, `413`, `415` |
| GET | `/videos` | JWT | `?status=&page=1&pageSize=20` | `200 { data: [VideoDTO], page, pageSize, total }` |
| GET | `/videos/:id` | JWT | só do próprio usuário (senão `404`) | `200 VideoDTO` |
| GET | `/videos/:id/download` | JWT | só se `DONE` (senão `409 VIDEO_NOT_READY`) | `200 { url, expiresIn }` (URL pré-assinada S3, 15 min). Query `?redirect=true` → `302` |

`VideoDTO`: `{ id, originalName, sizeBytes, status, frameCount, errorMessage, createdAt, updatedAt, uploadedAt, processedAt, downloadAvailable }`.

**Upload com presigned POST** (`createPresignedPost`):
- `Key = videos/{userId}/{videoId}/original.{ext}` (ext normalizada a partir do MIME; nunca o nome enviado pelo usuário).
- `Conditions`: `["content-length-range", 1, MAX_UPLOAD_MB * 1024 * 1024]`, `{"Content-Type": mimeType}`, `{"key": Key}` — o próprio S3 rejeita arquivo maior que o permitido ou de outro tipo.
- `Expires = UPLOAD_URL_TTL_SECONDS` (default 900).
- O cliente faz `POST url` como `multipart/form-data` com todos os `fields` devolvidos **e** o campo `file` por último. Exemplo no README e na coleção Postman:
  ```bash
  curl -X POST "$URL" $(jq -r '.fields | to_entries[] | "-F \(.key)=\(.value)"' upload.json) -F "file=@video.mp4"
  ```
- Para vídeos acima de 5 GB seria preciso multipart upload do S3 — fora de escopo (limite atual 500 MB).

Cache: `GET /videos` cacheado no Redis por usuário+query (TTL 30s); invalidado (delete por prefixo `videos:{userId}:*`) sempre que um vídeo do usuário muda de status ou é criado.

> URLs pré-assinadas (upload e download) no local: o host do LocalStack precisa ser acessível pelo cliente. Usar `S3_PUBLIC_ENDPOINT` (ex.: `http://localhost:4566`) só para assinar, separado do endpoint interno (`http://localstack:4566`). Na AWS essa variável fica vazia e a URL é a padrão do S3.

### 7.3 Comuns a todos os serviços

| Rota | Uso |
|------|-----|
| `GET /health` | liveness (sempre 200 se o processo está de pé) — usado pelo health check do ALB/ECS; **não** é publicado no API Gateway |
| `GET /ready` | readiness (checa Postgres/Redis/S3/SQS conforme o serviço) |
| `GET /metrics` | Prometheus (usado localmente) |
| `GET /docs` | Swagger UI (auth e video) |

---

## 8. processor-worker — detalhes

1. Consome `fiapx-video-processing` com `SqsConsumer` (`concurrency = WORKER_CONCURRENCY`, default 2).
2. Valida o corpo com zod; inválido → loga e não apaga (vai para DLQ pelo redrive).
3. Idempotência: se `frames.zip` já existe no S3 (`HeadObject`) → republica `video.processed` e apaga a mensagem.
4. Publica `video.processing.started` (com `attempt = ApproximateReceiveCount`).
5. Cria diretório temporário `os.tmpdir()/fiapx/{videoId}-{attempt}`.
6. Baixa o original do S3 (stream para arquivo).
7. `ffprobe` para validar que é vídeo e obter duração (falha → `INVALID_VIDEO`, sem retry).
8. Executa `ffmpeg -hide_banner -loglevel error -i input -vf fps=1/${FRAME_INTERVAL_SECONDS} -q:v 2 out/frame_%05d.png` via `spawn`, com timeout `PROCESSING_TIMEOUT_SECONDS` (default 900) → mata o processo e trata como `TIMEOUT`.
   - Se gerar 0 frames (vídeo menor que o intervalo) → capturar ao menos o primeiro frame (`-frames:v 1`).
9. Gera zip com `archiver` fazendo **stream** para o S3 (`@aws-sdk/lib-storage` `Upload`) em `videos/{userId}/{videoId}/frames.zip`.
10. Publica `video.processed` → `DeleteMessage`.
11. `finally`: para o heartbeat e remove o diretório temporário.
12. Graceful shutdown em `SIGTERM` (o ECS manda SIGTERM e espera `stopTimeout`, configurar 120s): para de buscar mensagens, espera jobs em andamento; o que não terminar volta para a fila sozinho pelo visibility timeout.

Classificação de erros: `INVALID_VIDEO` = permanente (sem retry); `STORAGE_ERROR`, `TIMEOUT`, `FFMPEG_ERROR` genérico, `UNKNOWN` = transitórios (retry com backoff da seção 5.2).

Métricas específicas (`/metrics` local + logs estruturados na AWS; opcional publicar como métricas customizadas via CloudWatch Embedded Metric Format): `fiapx_videos_processed_total{result="success|failed"}`, `fiapx_video_processing_duration_seconds` (histogram), `fiapx_frames_extracted_total`, `fiapx_jobs_in_progress` (gauge), `fiapx_queue_messages_visible` (gauge, via `GetQueueAttributes` a cada 15s — permite ver a fila no Grafana local).

Imagem Docker: `node:22-alpine` + `apk add --no-cache ffmpeg`.

Escala:
- Local: `docker compose up -d --scale processor-worker=3`.
- AWS: ECS Service com **Application Auto Scaling** — step scaling por alarme em `ApproximateNumberOfMessagesVisible` da fila `fiapx-video-processing` (ex.: > 5 → +1 task, > 20 → +3, = 0 por 5 min → −1), mínimo 1, máximo 10. Task do worker com `ephemeralStorage = 50 GiB` e 1 vCPU / 2 GB.

---

## 9. notification-service — detalhes

- Consome `fiapx-notifications` com `SqsConsumer`.
- Checa `eventId` na tabela `notifications` (UNIQUE) → se já existe, apaga a mensagem e sai.
- Envia e-mail: assunto `"[FIAP X] Falha ao processar o vídeo {originalName}"`, corpo (texto + HTML) com motivo amigável e data.
- Porta `Notifier` com dois adapters, escolhidos por `NOTIFIER_DRIVER`:
  - `ses` → `SesEmailNotifier` (`@aws-sdk/client-sesv2` `SendEmail`) — usado na AWS;
  - `smtp` → `SmtpEmailNotifier` (nodemailer → Mailpit) — usado localmente, porque dá para mostrar o e-mail no vídeo de demonstração.
- Grava `Notification{status: SENT}`; falha de envio → retry via visibility (máx. 3), depois grava `FAILED` e apaga a mensagem.
- Novo canal (webhook, SMS via SNS) = novo adapter, sem mudar o caso de uso.
- (Opcional) e-mail de sucesso em `video.processed`, controlado por `NOTIFY_ON_SUCCESS=false`.
- **SES sandbox**: em conta nova o SES só envia para endereços verificados. Para a demo, verificar o e-mail remetente e os destinatários de teste (Terraform `aws_sesv2_email_identity`) e documentar isso no README.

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
│   ├── processor-worker/          # domain/application/infrastructure (ffmpeg, s3, sqs/sns) — HTTP só health/metrics
│   └── notification-service/      # infrastructure/notifiers/{ses,smtp}
├── packages/
│   ├── shared/                    # @fiapx/shared
│   │   └── src/
│   │       ├── events/            # schemas zod + tipos dos eventos + nomes dos tipos
│   │       ├── messaging/         # SnsEventPublisher, SqsConsumer, EventPublisher (porta)
│   │       ├── aws/               # factories de clientes (S3, SQS, SNS, SES) com suporte a AWS_ENDPOINT_URL
│   │       ├── auth/              # middleware requireAuth (verifica JWT)
│   │       ├── http/              # errorHandler, requestId, notFound, AppError
│   │       └── observability/     # logger pino, métricas http, registry
│   ├── tsconfig/                  # tsconfig base
│   └── eslint-config/
├── infra/
│   ├── nginx/nginx.conf           # gateway local
│   ├── postgres/init.sql
│   ├── localstack/init-aws.sh     # S3, SNS, SQS, DLQs, assinaturas, SES (local)
│   ├── prometheus/prometheus.yml  # local
│   ├── grafana/provisioning/{datasources,dashboards}/   # local
│   └── terraform/
│       ├── bootstrap/             # bucket S3 + tabela DynamoDB do state, OIDC provider + role do GitHub
│       ├── modules/{network,ecr,rds,elasticache,s3,messaging,ses,ecs-cluster,ecs-service,alb,api-gateway,observability}/
│       └── envs/dev/{main.tf, variables.tf, outputs.tf, terraform.tfvars.example, backend.tf}
├── docs/
│   ├── architecture.md            # entregável principal de documentação
│   ├── adr/                       # 0001-monorepo, 0002-sns-sqs, 0003-outbox, 0004-ecs-fargate-ecr, 0005-localstack, 0006-api-gateway-vpc-link, 0007-upload-direto-s3, ...
│   ├── openapi.yaml
│   └── postman/fiapx.postman_collection.json   # ou requests.http
├── e2e/                           # teste ponta a ponta contra o compose
├── .github/
│   ├── workflows/{ci.yml, cd.yml, terraform.yml}
│   ├── pull_request_template.md
│   └── dependabot.yml
├── docker-compose.yml             # stack completa local
├── docker-compose.override.yml    # dev: hot reload, portas extras
├── .env.example
├── package-lock.json
├── turbo.json
├── package.json                   # workspaces (npm) + scripts raiz: dev, build, lint, typecheck, test, test:e2e
├── Makefile                       # make up, make down, make logs, make scale N=3, make tf-plan, make tf-apply
└── README.md
```

Regras de dependência (Clean/Hexagonal): `domain` não importa nada de fora; `application` só conhece `domain` e portas; `infrastructure` e `interfaces` implementam/consomem portas. Injeção de dependência manual no `main.ts` (composition root) — sem framework de DI. Nenhum import do AWS SDK fora de `infrastructure/` ou `@fiapx/shared/aws|messaging`.

Prisma em monorepo: cada app gera seu client em local próprio (`generator client { output = "../src/generated/prisma" }`) para não haver conflito entre os três schemas.

---

## 11. Containers e infraestrutura

### 11.1 Dockerfile (padrão para cada app)

Multi-stage: `prune` (`npx turbo prune <app> --docker`, que gera um subconjunto do monorepo só com o app, suas dependências internas e um `package-lock.json` reduzido) → `deps` (`npm ci` sobre o resultado do prune) → `build` (`npx turbo run build --filter=<app>`, `prisma generate`) → `runtime` (`node:22-alpine`, usuário não-root, só `dist` + `node_modules` de produção (`npm ci --omit=dev`) + `prisma`, `HEALTHCHECK`). Contexto de build = raiz do monorepo. Imagens `linux/amd64` (ou `arm64` se usar Graviton no Fargate — escolher um e manter).

### 11.2 docker-compose.yml (local)

| Serviço | Imagem | Portas (host) | Observação |
|---------|--------|---------------|------------|
| gateway | nginx:alpine | 8080 | Simula o API Gateway: roteia `/auth` e `/videos`, gera `X-Request-Id`, `client_max_body_size 10m` (mesmo limite do API Gateway, para pegar erro cedo) |
| auth-service | build | 3001 (dev) | depends_on postgres/redis healthy |
| video-service | build | 3002 (dev) | depends_on postgres/redis/localstack healthy |
| processor-worker | build | — | `deploy.replicas: 2` |
| notification-service | build | — | `NOTIFIER_DRIVER=smtp` |
| postgres | postgres:16-alpine | 5432 | volume `pgdata`, `init.sql` |
| redis | redis:7-alpine | 6379 | |
| localstack | localstack/localstack | 4566 | `SERVICES=s3,sqs,sns,ses`; `LOCALSTACK_AUTH_TOKEN` obrigatório (desde a 2026.03; plano Hobby gratuito — ADR 0005); `init-aws.sh` em `ready.d`; healthcheck só passa após o init (`/_localstack/init/ready`); volume para persistência |
| mailpit | axllent/mailpit | 8025, 1025 | |
| prometheus | prom/prometheus | 9090 | |
| grafana | grafana/grafana | 3000 | dashboard provisionado |

Todos com `healthcheck`, `restart: unless-stopped`, rede `fiapx`. Variáveis locais: `AWS_ENDPOINT_URL=http://localstack:4566`, `AWS_REGION=us-east-1`, `AWS_ACCESS_KEY_ID=test`, `AWS_SECRET_ACCESS_KEY=test`. `docker compose up -d` na raiz deve subir **tudo** funcionando sem passos manuais.

> Verificar no início da implementação se as funcionalidades usadas (filter policy SNS→SQS, raw delivery, redrive) estão disponíveis na versão/plano gratuito atual do LocalStack. Se algo faltar, registrar a limitação e o contorno em ADR.

### 11.3 AWS (Terraform)

Região padrão `us-east-1` (variável). State remoto em S3 + lock no DynamoDB (criados por `infra/terraform/bootstrap`).

| Módulo | Recursos |
|--------|----------|
| `network` | VPC, 2 AZs, subnets públicas e privadas, security groups. Para reduzir custo no hackathon: tasks em subnet pública com `assignPublicIp` **ou** subnets privadas com VPC endpoints (S3 gateway, SQS, SNS, ECR, Logs, Secrets Manager) em vez de NAT Gateway. Documentar a escolha em ADR. |
| `ecr` | 1 repositório por app (`fiapx-auth-service`, `fiapx-video-service`, `fiapx-processor-worker`, `fiapx-notification-service`), tags imutáveis, scan on push, lifecycle mantendo as 10 últimas imagens |
| `rds` | PostgreSQL 16 `db.t4g.micro`, subnet privada, senha gerada e guardada no Secrets Manager |
| `elasticache` | Redis `cache.t4g.micro`, 1 nó |
| `s3` | bucket `fiapx-videos-<env>-<account>`: privado, bloqueio de acesso público, SSE, CORS (`POST` para upload, `GET` para download), **notificação de evento** `s3:ObjectCreated:*` com prefixo `videos/` → fila `fiapx-video-uploads` (`aws_s3_bucket_notification`, com `depends_on` da queue policy), lifecycle (originais expiram em 7 dias, zips em 30, multipart incompleto em 1 — opcional) |
| `messaging` | Tópico SNS, 4 filas (uploads, processing, status-updates, notifications) + 4 DLQs, assinaturas com filter policy e raw delivery, queue policies |
| `ses` | identidade do remetente e destinatários de teste (sandbox) |
| `ecs-cluster` | cluster com Container Insights |
| `ecs-service` (reutilizável) | task definition, service, IAM task role e execution role, log group CloudWatch, secrets do Secrets Manager, auto scaling opcional |
| `alb` | ALB **interno** (`internal = true`, subnets privadas), listener HTTP, target groups `auth` e `video` (tipo `ip`, para Fargate), regras por path `/auth*` e `/videos*`, health check em `/health`. Security group aceita tráfego só do security group do VPC Link |
| `api-gateway` | `aws_apigatewayv2_api` (protocolo HTTP), `aws_apigatewayv2_vpc_link` (subnets privadas + SG próprio), `aws_apigatewayv2_integration` (`HTTP_PROXY`, `connection_type = VPC_LINK`, `integration_uri` = ARN do listener do ALB, parameter mapping `append:header.X-Request-Id = $context.requestId`), `aws_apigatewayv2_route` (`ANY /auth/{proxy+}`, `ANY /videos`, `ANY /videos/{proxy+}`, `GET /docs/{proxy+}` opcional), `aws_apigatewayv2_stage` `$default` com `auto_deploy`, throttling (`default_route_settings` + `route_settings` para `POST /auth/login`), access logs em log group próprio, CORS. Domínio próprio (ACM + Route 53) opcional |
| `observability` | alarmes (qualquer DLQ > 0, idade da mensagem mais antiga > 15 min, 5xx e latência no API Gateway, 5xx no ALB), dashboard CloudWatch, alarmes de scaling do worker |

Ordem de dependência no `envs/dev/main.tf`: `network` → `ecr` → `rds`/`elasticache`/`s3`/`messaging`/`ses` → `ecs-cluster` → `alb` → `ecs-service` (x4) → `api-gateway` → `observability`. O primeiro `apply` precisa de imagens no ECR: ou rodar o CD uma vez antes, ou criar os services com `desired_count = 0` e subir depois (documentar no README).

IAM de menor privilégio por task role:
- `auth-service`: nenhum acesso AWS além de logs/secrets.
- `video-service`: `s3:PutObject` (necessário para assinar o presigned POST), `GetObject`, `HeadObject`, `DeleteObject` no prefixo `videos/*`; `sns:Publish` no tópico; `sqs:ReceiveMessage`/`DeleteMessage`/`ChangeMessageVisibility`/`GetQueueAttributes` em `video-uploads` e `video-status-updates`.
- `processor-worker`: `s3:GetObject`/`PutObject`/`HeadObject` em `videos/*`; `sns:Publish`; SQS em `video-processing`.
- `notification-service`: `ses:SendEmail`; SQS em `notifications`.

Saídas do Terraform: **URL do API Gateway** (endpoint público do sistema), URLs das filas, ARN do tópico, nome do bucket, URLs dos repositórios ECR, nomes do cluster e dos services ECS (usados pelo CD).

---

## 12. Qualidade e testes

| Tipo | Ferramenta | O que cobrir |
|------|-----------|--------------|
| Unitário | Vitest | Entidades/máquina de estados do vídeo, casos de uso com portas mockadas, classificação de erros e cálculo de backoff do worker, montagem do comando ffmpeg, validação de eventos, templates de e-mail, `SqsConsumer` com cliente SQS mockado (delete vs. retry vs. heartbeat) |
| Integração | Vitest + Supertest + Testcontainers (Postgres + **LocalStack**) | Rotas HTTP com Postgres real; presigned POST aceito pelo S3 e arquivo acima do limite rejeitado; evento do S3 chegando em `video-uploads` e vídeo indo para `PENDING`; `s3:TestEvent` ignorado; job de expiração; outbox relay publicando no SNS e a mensagem chegando na fila certa pelo filtro; worker processando um vídeo de amostra (`test/fixtures/sample.mp4`, poucos segundos) com S3 do LocalStack e gerando zip com N frames; mensagem inválida indo para a DLQ após `maxReceiveCount`; notification gravando e enviando via SMTP fake |
| Contrato | schemas zod compartilhados | Payload produzido por um serviço passa no schema consumido pelo outro |
| E2E | script em `e2e/` (Vitest) contra `docker compose up` | register → login → `POST /videos` → upload no S3 pela URL pré-assinada → polling até DONE → download → zip válido com frames; upload de arquivo inválido → FAILED → e-mail no Mailpit |
| Smoke na AWS | mesmo script e2e com `BASE_URL` = URL do API Gateway | Executado no CD após o deploy |
| Carga (opcional, bom para o vídeo) | k6 (`e2e/load/upload.js`) | Pico de uploads simultâneos: todos chegam a DONE e o auto scaling sobe mais workers |

Metas: cobertura ≥ 80% de linhas em `domain` + `application` de cada app (threshold no `vitest.config.ts`, CI falha abaixo disso). Lint e typecheck sem erros. Opcional: SonarCloud no CI.

---

## 13. CI/CD (GitHub Actions)

Autenticação na AWS **sem chaves fixas**: GitHub OIDC → `aws-actions/configure-aws-credentials` assumindo a role `fiapx-github-actions` (criada no `terraform/bootstrap`, com trust restrito ao repositório e à branch `main`/ambiente). Secrets/vars do repositório: `AWS_ROLE_ARN`, `AWS_REGION`.

### 13.1 `ci.yml` — em `pull_request` e `push` para qualquer branch

1. `actions/checkout` + `actions/setup-node` (`cache: npm`). Secret `LOCALSTACK_AUTH_TOKEN` exposto como env nos jobs que sobem o LocalStack (Testcontainers e e2e).
2. `npm ci`.
3. `npx turbo run lint typecheck` (com cache do turbo).
4. `npx turbo run test:unit -- --coverage`.
5. `npx turbo run test:integration` (runner `ubuntu-latest` tem Docker → Testcontainers com LocalStack funciona).
6. Upload dos relatórios de cobertura como artifact.
7. Job `docker-build` (matrix com os 4 apps): `docker/build-push-action` com `push: false` para validar Dockerfiles.
8. (Opcional) job `e2e`: `docker compose up -d --wait` + `npm run test:e2e`.

### 13.2 `terraform.yml` — em PR e push que alterem `infra/terraform/**`

- PR: `terraform fmt -check`, `validate`, `tflint`, `checkov` ou `tfsec` (opcional) e `plan` (plano publicado como comentário no PR; role OIDC de **leitura** para PRs).
- Push em `main`: `terraform apply` (com `environment: dev` e aprovação manual opcional).

### 13.3 `cd.yml` — em `push` para `main` (após CI verde) e em tags `v*`

1. Configurar credenciais AWS via OIDC.
2. `aws-actions/amazon-ecr-login`.
3. Matrix por app: build e push `<account>.dkr.ecr.<region>.amazonaws.com/fiapx-<app>:<sha>` (e `:<tag>` em releases), cache `type=gha`. Apenas apps alterados (usar `turbo` ou `dorny/paths-filter`; mudanças em `packages/*` reconstroem todos).
4. Deploy no ECS: `aws-actions/amazon-ecs-render-task-definition` + `aws-actions/amazon-ecs-deploy-task-definition` com `wait-for-service-stability: true`. Rollback automático via **deployment circuit breaker** do ECS (ligar no Terraform).
5. Smoke test e2e contra a URL do API Gateway (lida do output do Terraform ou de uma variável do repositório).

> Separação de responsabilidades: o **Terraform** cria e versiona a infra (incluindo a task definition inicial e os repositórios ECR); o **CD** só publica imagens no ECR e registra novas revisões da task definition com a nova tag. Para o Terraform não “desfazer” o deploy, usar `lifecycle { ignore_changes = [task_definition] }` no `aws_ecs_service` (documentar em ADR).

### 13.4 Repositório

- Branch `main` protegida: PR obrigatório + CI verde.
- Conventional Commits; `dependabot.yml` para npm, docker, actions e terraform.
- Secrets nunca commitados; `.env` e `*.tfvars` no `.gitignore` (só `*.tfvars.example` vai para o repo).

---

## 14. Observabilidade

- **Logs**: pino JSON em stdout; campos `service`, `level`, `msg`, `correlationId`, `userId`, `videoId`. Na AWS vão para o CloudWatch Logs (driver `awslogs`, um log group por serviço, retenção 14 dias) e são consultáveis no Logs Insights. `X-Request-Id` vem do API Gateway (`$context.requestId`) ou do Nginx local (ou é gerado no serviço se ausente), aparece também nos access logs do API Gateway e é propagado no atributo SNS `correlationId` e no envelope do evento — dá para seguir uma requisição do gateway até o worker.
- **AWS (CloudWatch)**: métricas nativas do API Gateway (`Count`, `4xx`, `5xx`, `Latency`, `IntegrationLatency`), de SQS (`ApproximateNumberOfMessagesVisible`, `ApproximateAgeOfOldestMessage`, mensagens na DLQ), ALB (requisições, latência p95, 5xx), ECS/Container Insights (CPU, memória, nº de tasks). Dashboard `fiapx-dev` no Terraform com esses gráficos + métricas customizadas do worker (EMF, opcional). Alarmes da seção 11.3.
- **Local (Prometheus + Grafana)**: `prom-client` com default metrics + `http_request_duration_seconds{method,route,status}` + métricas do worker (seção 8), incluindo o gauge de tamanho da fila. Dashboard provisionado `infra/grafana/provisioning/dashboards/fiapx.json` com requisições/s e latência p95 por serviço, vídeos processados (sucesso/falha), duração de processamento p50/p95, profundidade da fila e jobs em andamento.

---

## 15. Segurança

- Senhas com bcrypt (cost 10–12). Nunca logar senha/token.
- JWT expira em 1h (`JWT_EXPIRES_IN`). Segredo ≥ 32 chars, guardado no Secrets Manager.
- `helmet`, `cors` configurável, `express.json({ limit: '1mb' })`.
- Autorização por dono: toda consulta de vídeo filtra por `userId` do token; vídeo de outro usuário retorna `404`.
- Única porta de entrada pública: API Gateway. ALB interno e tasks em subnets privadas, sem IP público; o ALB só aceita tráfego do VPC Link.
- Throttling no API Gateway (stage e `POST /auth/login`) + rate limit de login no Redis.
- Validação do upload em três camadas: `POST /videos` valida MIME/extensão/tamanho declarado; o presigned POST impõe `content-length-range`, `Content-Type` e a chave exata (o S3 rejeita o resto); o worker valida com `ffprobe`.
- Nomes de arquivo do usuário nunca usados como chave no S3 (chave = `videoId` + extensão normalizada).
- Bucket privado com Block Public Access; acesso só por URL pré-assinada de curta duração.
- IAM task roles de menor privilégio (seção 11.3); nenhuma access key fixa em código, imagem ou CI.
- RDS e ElastiCache em subnets privadas, acessíveis só pelos security groups das tasks.
- Criptografia em repouso: S3 (SSE-S3), SQS (SSE-SQS), SNS, RDS (storage encrypted).
- Containers rodando como usuário não-root; scan de imagens no ECR.

---

## 16. Variáveis de ambiente (principais)

| Var | Serviços | Exemplo (local) |
|-----|----------|-----------------|
| `NODE_ENV`, `PORT`, `LOG_LEVEL` | todos | `development`, `3002`, `info` |
| `DATABASE_URL` | auth, video, notification | `postgresql://fiapx:fiapx@postgres:5432/video_db` |
| `REDIS_URL` | auth, video | `redis://redis:6379` |
| `AWS_REGION` | video, worker, notification | `us-east-1` |
| `AWS_ENDPOINT_URL` | idem (**só local**) | `http://localstack:4566` |
| `LOCALSTACK_AUTH_TOKEN` | container do LocalStack (**só local/CI**, nunca commitado) | `ls-…` |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | idem (**só local**, valor `test`) | na AWS vêm da task role |
| `SNS_TOPIC_ARN` | video, worker | `arn:aws:sns:us-east-1:000000000000:fiapx-video-events` |
| `SQS_VIDEO_PROCESSING_URL` | worker | `http://localstack:4566/000000000000/fiapx-video-processing` |
| `SQS_STATUS_UPDATES_URL` | video | `…/fiapx-video-status-updates` |
| `SQS_VIDEO_UPLOADS_URL` | video | `…/fiapx-video-uploads` |
| `SQS_NOTIFICATIONS_URL` | notification | `…/fiapx-notifications` |
| `S3_BUCKET`, `S3_PUBLIC_ENDPOINT`, `S3_FORCE_PATH_STYLE` | video, worker | `fiapx-videos`, `http://localhost:4566`, `true` (os dois últimos só local) |
| `JWT_SECRET`, `JWT_EXPIRES_IN` | auth (emite), video (valida) | `change-me-…`, `1h` |
| `MAX_UPLOAD_MB`, `MAX_FILES_PER_UPLOAD`, `UPLOAD_URL_TTL_SECONDS`, `DOWNLOAD_URL_TTL_SECONDS`, `UPLOAD_EXPIRATION_MINUTES` | video | `500`, `10`, `900`, `900`, `60` |
| `OUTBOX_POLL_INTERVAL_MS`, `OUTBOX_BATCH_SIZE` | video | `1000`, `50` |
| `CONSUMER_CONCURRENCY` | video, notification | `5` |
| `WORKER_CONCURRENCY`, `FRAME_INTERVAL_SECONDS`, `PROCESSING_TIMEOUT_SECONDS`, `MAX_RETRIES`, `VISIBILITY_HEARTBEAT_SECONDS` | worker | `2`, `20`, `900`, `3`, `60` |
| `NOTIFIER_DRIVER`, `MAIL_FROM`, `NOTIFY_ON_SUCCESS` | notification | `smtp`, `FIAP X <no-reply@fiapx.local>`, `false` |
| `SMTP_HOST`, `SMTP_PORT` | notification (driver smtp) | `mailpit`, `1025` |

Cada serviço valida suas envs com zod em `config/env.ts` e falha no boot se faltar algo.

---

## 17. Plano de implementação (ordem sugerida para o agente)

Cada fase termina com testes passando e commit. Não avançar sem o critério de aceite da fase.

| Fase | Entrega | Critério de aceite |
|------|---------|--------------------|
| 0 | Scaffold do monorepo: npm workspaces + turbo, tsconfig/eslint/prettier compartilhados, `packages/shared` vazio, README inicial, `.gitignore`, `.editorconfig` | `npm install && npm run lint && npm run typecheck` passam |
| 1 | Infra local: `docker-compose.yml` com postgres, redis, localstack + `init-aws.sh`, mailpit, prometheus, grafana; `init.sql` | `docker compose up -d --wait` sobe tudo healthy; `aws --endpoint-url http://localhost:4566 sqs list-queues` mostra as 8 filas; publicar no tópico com `eventType=video.uploaded` entrega **só** na fila de processamento; `aws s3 cp` de um arquivo em `videos/...` gera mensagem em `fiapx-video-uploads` |
| 2 | `@fiapx/shared`: logger, http (errors, requestId), auth middleware, eventos zod, factories AWS, `SnsEventPublisher`, `SqsConsumer`, métricas | Testes unitários do shared; integração publish SNS → consume SQS com LocalStack (incluindo retry por visibility e ida para DLQ) |
| 3 | `auth-service` completo + Dockerfile + OpenAPI | register/login/me funcionando via gateway; testes unit + integração; cobertura ≥ 80% |
| 4 | `video-service`: `POST /videos` com presigned POST, consumer de `video-uploads`, job de expiração, Prisma, outbox + relay, listagem/detalhe/download, cache Redis, consumer de status | `POST /videos` → upload pela URL → vídeo vai para `PENDING` e a mensagem aparece em `fiapx-video-processing`; arquivo maior que o limite é recusado pelo S3; com o SNS indisponível o evento fica no outbox e é publicado quando volta |
| 5 | `processor-worker`: ffprobe/ffmpeg, zip streaming, heartbeat, retries, idempotência, graceful shutdown | Vídeo de amostra vira zip com frames no S3; status DONE; vídeo corrompido → FAILED sem retry; 2+ vídeos processados em paralelo; matar o worker no meio → mensagem reprocessada por outro |
| 6 | `notification-service` (adapters SMTP e SES) | Vídeo inválido gera e-mail visível no Mailpit; evento duplicado não gera e-mail duplicado; teste do adapter SES contra LocalStack |
| 7 | Gateway Nginx + docs Swagger + coleção Postman/`.http` | Todo o fluxo funciona só por `:8080` |
| 8 | Observabilidade local: métricas em todos os serviços, dashboard Grafana | Dashboard mostra fila e processamento durante um upload em lote |
| 9 | Terraform: bootstrap (state + OIDC), módulos (incluindo `ecr`, `ecs-*`, `alb` interno e `api-gateway`), `envs/dev` | `terraform plan` limpo; `apply` cria tudo; `init.sql` aplicado no RDS; `curl $API_URL/auth/login` responde pelo API Gateway; ALB não é acessível da internet |
| 10 | CI/CD: `ci.yml`, `terraform.yml`, `cd.yml`, dependabot, PR template | PR roda CI verde e plan do Terraform; merge em `main` publica no ECR, atualiza o ECS e o smoke test passa na URL do API Gateway |
| 11 | Observabilidade AWS: dashboard e alarmes CloudWatch, auto scaling do worker | Upload em lote faz o número de tasks do worker subir e depois descer |
| 12 | Testes E2E + (opcional) k6 | `npm run test:e2e` passa contra o compose e contra o ALB |
| 13 | Documentação final: `docs/architecture.md` (contexto, C4, sequências, decisões, trade-offs, como escalar, custos estimados), ADRs, README (como rodar local e na AWS, URLs, credenciais de dev, como destruir a infra) | Revisão do checklist da seção 2.3 |

---

## 18. Definition of Done (projeto)

- [ ] `git clone && cp .env.example .env && docker compose up -d` sobe o sistema inteiro localmente.
- [ ] `terraform apply` + pipeline de CD sobem o sistema na AWS (ECS + ECR), acessível só pela URL do API Gateway.
- [ ] Usuário consegue: cadastrar, logar, enviar 1+ vídeos, listar status, baixar zip com frames.
- [ ] Vários vídeos processam em paralelo; o auto scaling aumenta os workers conforme a fila.
- [ ] Pico de uploads não perde requisições (demonstrável com k6 + gráfico da fila no CloudWatch/Grafana).
- [ ] Falha no processamento notifica o usuário por e-mail (Mailpit local / SES na AWS).
- [ ] Rotas de vídeo exigem JWT; usuário não acessa vídeo de outro.
- [ ] Dados persistem após reinício (volumes locais / RDS + S3).
- [ ] Testes unit/integração/e2e passando; cobertura ≥ 80% em domínio/aplicação.
- [ ] CI verde em PR; CD publicando no ECR e atualizando o ECS.
- [ ] `docs/architecture.md`, ADRs, OpenAPI, migrations SQL, Terraform e `init-aws.sh` commitados.
- [ ] Repositório público (ou acesso concedido) no GitHub.
- [ ] `terraform destroy` documentado para não gerar custo após a apresentação.

---

## 19. Roteiro sugerido para o vídeo (≤ 10 min)

1. (1 min) Problema e objetivo — protótipo vs. produto.
2. (2 min) Arquitetura: diagrama C4 na AWS, API Gateway → VPC Link → ALB interno → ECS, por que upload direto no S3, por que SNS+SQS, outbox; requisitos → solução (tabela da seção 2).
3. (1 min) Repositório: monorepo, camadas, testes, Terraform, pipeline CI/CD rodando no GitHub.
4. (4 min) Demo na AWS (ou local): register/login; upload de vários vídeos; listagem mudando de status; console da AWS mostrando a fila SQS e o número de tasks do worker subindo; download do zip e abrir os frames; upload de arquivo inválido → FAILED → e-mail recebido.
5. (1 min) Resiliência: matar uma task do worker durante o processamento e mostrar a mensagem sendo reprocessada; mostrar a DLQ e o alarme.
6. (1 min) Próximos passos / trade-offs / custos.

---

## 20. Fora de escopo (não implementar a menos que sobre tempo)

- Frontend web (a API + Swagger/Postman bastam; se fizer, um SPA mínimo em `apps/web` hospedado em S3 + CloudFront).
- Refresh token, recuperação de senha, OAuth / Cognito.
- Multipart upload do S3 para vídeos acima de 5 GB.
- JWT authorizer nativo do API Gateway (exige trocar para RS256 + JWKS), WAF na frente do API Gateway.
- Trocar o worker por AWS Batch/Lambda ou o outbox por EventBridge Pipes.
- Multi-região, CDN, HTTPS com domínio próprio (ACM + Route 53).
