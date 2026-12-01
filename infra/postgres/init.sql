-- Cria um database por serviço (SPEC §4.2 e §6.4).
-- Local: montado em /docker-entrypoint-initdb.d/ e executado só na primeira
-- inicialização do volume (pgdata). Para recriar: `make reset`.
-- AWS: executar uma vez contra o RDS (ver README).
CREATE DATABASE auth_db;
CREATE DATABASE video_db;
CREATE DATABASE notification_db;
