.PHONY: up down reset logs ps smoke

up: ## Sobe a infra local e espera todos os serviços ficarem healthy
	docker compose up -d --wait

down: ## Para os containers (mantém os volumes)
	docker compose down

reset: ## Para os containers e apaga os volumes (dados locais)
	docker compose down -v

logs: ## Acompanha os logs (ex.: make logs S=localstack)
	docker compose logs -f $(S)

ps: ## Estado dos serviços
	docker compose ps

smoke: ## Smoke test da mensageria/S3 no LocalStack
	npm run infra:smoke
