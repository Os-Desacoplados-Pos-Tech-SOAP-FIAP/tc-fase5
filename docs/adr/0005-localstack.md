# ADR 0005 — LocalStack para emular a AWS localmente

- **Status:** aceito
- **Data:** 2026-12-01

## Contexto

O sistema usa S3, SNS, SQS e SES (SPEC §3). O mesmo código precisa rodar localmente, nos testes de integração (Testcontainers) e no CI, sem acessar a AWS real. A única diferença entre os ambientes deve ser a variável `AWS_ENDPOINT_URL` (SPEC §2.4).

Desde a versão **2026.03**, a imagem `localstack/localstack` virou uma imagem única que **exige auth token** para iniciar. A Community Edition sem conta deixou de existir, e a liberação temporária sem token terminou em 06/04/2026.

## Decisão

- Usar o **LocalStack** (`localstack/localstack`, com tag fixa no `docker-compose.yml`) com o token do plano **Hobby**, que é gratuito para uso não comercial, passado em `LOCALSTACK_AUTH_TOKEN`.
- Localmente, o token fica no `.env`, que não é commitado. O `docker compose` falha logo de cara, com mensagem clara, se ele estiver ausente.
- No CI, o token vira o secret `LOCALSTACK_AUTH_TOKEN` do repositório e é repassado aos jobs que sobem o LocalStack (Testcontainers e e2e).
- Os recursos são criados por `infra/localstack/init-aws.sh` (em `ready.d`), que espelha o Terraform. O script é idempotente porque roda a cada start e o estado persiste em volume.

## Verificação dos recursos usados (SPEC §11.2)

Rodando `npm run infra:smoke` contra `localstack/localstack:2026.11.1` (plano Hobby):

| Recurso                                                              | Resultado                                                                                    |
| -------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Filter policy por atributo (`eventType`) SNS → SQS                   | ✅ cada evento chega só nas filas assinadas                                                  |
| Raw message delivery (corpo e `MessageAttributes` preservados)       | ✅                                                                                           |
| Redrive para DLQ (`RedrivePolicy`)                                   | ✅ após 5 recebimentos a mensagem vai para a DLQ                                             |
| Notificação de evento S3 `ObjectCreated` → SQS com filtro de prefixo | ✅ exige `sts` em `SERVICES` (o LocalStack usa STS internamente para entregar a notificação) |

### Limitações encontradas

- **Sem persistência de estado no plano Hobby:** a licença ativada é `freemium`, e `PERSISTENCE=1` não tem efeito. Os recursos (bucket, tópico, filas, assinaturas) são recriados pelo `init-aws.sh` a cada start, mas **objetos no S3 e mensagens nas filas se perdem quando o container do LocalStack reinicia**. O Postgres e o Redis persistem normalmente em volumes. Na AWS (S3/SQS reais) a limitação não existe. O volume `localstack-data` é mantido só para guardar o cache da licença.
- **Imagem sem `curl`/`wget`:** o healthcheck usa o `python3` que já vem na imagem.
- **`awslocal` deprecated na 2026.x:** o init usa `aws --endpoint-url http://localhost:4566`, que também vem na imagem.

## Alternativas consideradas

- **Fixar uma imagem Community anterior à 2026.03:** não exige conta, mas a imagem fica congelada, sem correções e sem os serviços atualizados.
- **moto (`moto_server`, MIT):** não exige conta e cobre S3, SNS, SQS e SES. Em contrapartida, emula com menos fidelidade (notificações do S3, políticas) e obrigaria a reescrever a SPEC e os testes de integração planejados com `@testcontainers/localstack`.

## Consequências

- Cada desenvolvedor precisa criar uma conta gratuita no LocalStack, e o repositório precisa do secret no GitHub.
- Se o plano gratuito mudar, a alternativa com moto continua viável: os serviços dependem só de `AWS_ENDPOINT_URL`.
