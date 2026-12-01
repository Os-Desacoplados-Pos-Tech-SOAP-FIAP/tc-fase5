# FIAP X — Sistema de Processamento de Vídeos

Hackathon SOAT Fase 5. O usuário autenticado envia vídeos, acompanha o status do processamento e baixa um `.zip` com os frames extraídos. A especificação completa está em [`SPEC.md`](./SPEC.md).

## Stack

- Node.js 22 + TypeScript (strict) + Express 5
- Monorepo com **npm workspaces** + **Turborepo**
- PostgreSQL (Prisma), Redis, Amazon SNS + SQS, S3 e SES (LocalStack em ambiente local)
- AWS: API Gateway → VPC Link → ALB interno → ECS Fargate, com toda a infra em Terraform
- Qualidade: ESLint (flat config), Prettier, Vitest

## Estrutura

```
apps/                    # microsserviços (a partir da Fase 3)
packages/
  shared/                # @fiapx/shared — código comum (Fase 2)
  tsconfig/              # @fiapx/tsconfig — tsconfig base (base, library, node-app)
  eslint-config/         # @fiapx/eslint-config — flat config compartilhada
infra/                   # docker/localstack/terraform (Fases 1 e 9)
docs/                    # arquitetura, ADRs, OpenAPI
```

## Pré-requisitos

- Node.js 22 (`.nvmrc`)
- npm 10+ (vem com o Node 22)

## Comandos

| Comando                | O que faz                                    |
| ---------------------- | -------------------------------------------- |
| `npm install`          | Instala as dependências de todo o monorepo   |
| `npm run lint`         | ESLint em todos os pacotes (via turbo)       |
| `npm run typecheck`    | `tsc --noEmit` em todos os pacotes           |
| `npm run build`        | Build de todos os pacotes                    |
| `npm run test`         | Testes de todos os pacotes                   |
| `npm run format`       | Formata o código com o Prettier              |
| `npm run format:check` | Confere a formatação sem alterar os arquivos |

## Infra local

Pré-requisitos: Docker com Compose v2, AWS CLI v2 (para o smoke test) e um **auth token do LocalStack**. A conta do plano Hobby é gratuita: crie em [app.localstack.cloud](https://app.localstack.cloud) e copie o token em _Settings → Auth Tokens_. Os motivos estão no [ADR 0005](docs/adr/0005-localstack.md).

```bash
cp .env.example .env        # preencha LOCALSTACK_AUTH_TOKEN
make up                     # docker compose up -d --wait
make smoke                  # verifica filas, filtros SNS→SQS e evento S3→SQS
```

| Serviço    | URL / porta                                                 | Credenciais     |
| ---------- | ----------------------------------------------------------- | --------------- |
| PostgreSQL | `localhost:5432` (`auth_db`, `video_db`, `notification_db`) | `fiapx`/`fiapx` |
| Redis      | `localhost:6379`                                            | —               |
| LocalStack | http://localhost:4566 (S3, SQS, SNS, SES)                   | `test`/`test`   |
| Mailpit    | http://localhost:8025 (SMTP em `1025`)                      | —               |
| Prometheus | http://localhost:9090                                       | —               |
| Grafana    | http://localhost:3000                                       | `admin`/`admin` |

Os recursos AWS locais (bucket `fiapx-videos`, tópico `fiapx-video-events`, 4 filas + 4 DLQs, assinaturas com filter policy, notificação S3→SQS e identidade SES) são criados por [`infra/localstack/init-aws.sh`](infra/localstack/init-aws.sh), que roda a cada start do LocalStack e é idempotente. Atenção: no plano Hobby o LocalStack **não persiste estado**. Objetos no S3 e mensagens nas filas locais se perdem quando o container reinicia (os recursos são recriados pelo init). Postgres e Redis persistem em volume. Outros comandos: `make ps`, `make logs S=localstack`, `make down` e `make reset` (este apaga os volumes).

Para consultar os recursos com a AWS CLI:

```bash
aws --endpoint-url http://localhost:4566 sqs list-queues
```

## Roadmap (SPEC §17)

- [x] 0. Scaffold do monorepo
- [x] 1. Infra local (docker-compose, LocalStack, observabilidade)
- [ ] 2. `@fiapx/shared`
- [ ] 3. `auth-service`
- [ ] 4. `video-service`
- [ ] 5. `processor-worker`
- [ ] 6. `notification-service`
- [ ] 7. Gateway Nginx + Swagger + coleção de requests
- [ ] 8. Observabilidade local
- [ ] 9. Terraform
- [ ] 10. CI/CD
- [ ] 11. Observabilidade na AWS + auto scaling
- [ ] 12. Testes E2E
- [ ] 13. Documentação final
