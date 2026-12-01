# FIAP X — Sistema de Processamento de Vídeos

Hackathon SOAT Fase 5. O usuário autenticado envia vídeos, acompanha o status do processamento e baixa um `.zip` com os frames extraídos. A especificação completa está em [`SPEC.md`](./SPEC.md).

## Stack

- Node.js 22 + TypeScript (strict) + Express 5
- Monorepo com **pnpm workspaces** + **Turborepo**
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
- pnpm via corepack: `corepack enable` (a versão é fixada no campo `packageManager` do `package.json`)

## Comandos

| Comando             | O que faz                                    |
| ------------------- | -------------------------------------------- |
| `pnpm install`      | Instala as dependências de todo o monorepo   |
| `pnpm lint`         | ESLint em todos os pacotes (via turbo)       |
| `pnpm typecheck`    | `tsc --noEmit` em todos os pacotes           |
| `pnpm build`        | Build de todos os pacotes                    |
| `pnpm test`         | Testes de todos os pacotes                   |
| `pnpm format`       | Formata o código com o Prettier              |
| `pnpm format:check` | Confere a formatação sem alterar os arquivos |

## Roadmap (SPEC §17)

- [x] 0. Scaffold do monorepo
- [ ] 1. Infra local (docker-compose, LocalStack, observabilidade)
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
