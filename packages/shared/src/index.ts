/**
 * @fiapx/shared — código compartilhado entre os serviços.
 *
 * Módulos previstos (SPEC §10), implementados na Fase 2:
 * - events/        schemas zod + tipos dos eventos
 * - messaging/     SnsEventPublisher, SqsConsumer, EventPublisher (porta)
 * - aws/           factories de clientes AWS (suporte a AWS_ENDPOINT_URL)
 * - auth/          middleware requireAuth (JWT)
 * - http/          errorHandler, requestId, notFound, AppError
 * - observability/ logger pino, métricas http, registry
 */
export {};
