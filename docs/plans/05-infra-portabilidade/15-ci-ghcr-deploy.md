# 15 — Imagens para `ghcr.io` (GitHub Actions ou build no Mac) e deploy `pull && up -d` (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 01, 13, 14 · **Paralelo com:** 16, Rust

## Objetivo
Uma etiqueta `v*` (ou um clique) constrói e publica as imagens no `ghcr.io` privado da conta **pessoal** do owner; se o plano gratuito não chegar, o mesmo resultado sai de um build no Mac. No VPS, um script aplica as migrations e troca os contentores, com rollback.

## Pode alterar
- `.github/workflows/images.yml`, `infra/scripts/{push-images.sh,deploy.sh}`, `infra/scripts/tests/deploy-test.sh`, `docs/runbooks/deploy.md` (criar) · `docs/CUSTOS.md`

## Não tocar
- Remotes do git e definições do repositório — nunca adicionar remotes; `git remote -v` antes de qualquer push (só a conta pessoal).
- Tokens: nenhum PAT, chave ou URL de repositório em ficheiros; nunca ler `~/.config/gh`, `.env` nem `~/.docker/config.json`.

## Contexto exato (documento do owner §3, decisão de 01/12, spec 12 §3 "Cadeia de fornecimento"; não ler specs)
```
Decisão do owner: ghcr.io privado; builds SÓ por etiqueta ou à mão; NUNCA plano pago. Se os minutos ou o espaço gratuitos não chegarem → build local no Mac.
Workflow: on: workflow_dispatch + push de tags v*. Nunca em cada push nem em pull_request(_target); os testes continuam locais. permissions: contents: read, packages: write (mais nada). Só o GITHUB_TOKEN; zero segredos novos. Actions fixadas pelo SHA completo. Cache de build. linux/amd64.
 Nome: ghcr.io/<dono do repositório em minúsculas, do contexto do Actions>/ptmarket-{api,worker,web,migrate,postgres}; etiqueta = SHA do commit; o resumo do job imprime os digests (vão para o release.env). Pacotes privados. Atestação de proveniência ligada.
push-images.sh <tag> (caminho B, Mac): `docker buildx build --platform linux/amd64 --push` das mesmas 5 imagens com as mesmas etiquetas; recusa correr com alterações por commitar; lê o dono do registo de uma variável de ambiente; imprime os digests. O `docker login ghcr.io` é feito antes pelo owner (o script nunca pede nem lê o token).
docs/runbooks/deploy.md documenta os dois caminhos, como ver o consumo (minutos e espaço de pacotes) e como apagar versões antigas de imagens para libertar espaço (manter as 5 mais recentes).
deploy.sh <release.env novo> [--dry-run], corrido no VPS:
 1. check-migration-compat (cartão 01) na imagem migrate → falha = não avança.   2. docker compose pull (por digest).   3. backup-dump (cartão 11) → falha = não avança.
 4. migrate: sqlx migrate run como migrator, direto ao Postgres; depois event-triggers.sql (superuser). Se o bootstrap da caixa negra mudou: PARA e pede o passo manual de superuser (duas pessoas; infra/README).
 5. up -d por ordem worker → api → web → edge, esperando /health/ready a cada passo (o Caddy retém pedidos até 15 s durante a troca e a API acaba os pedidos em curso: cartões 02 e 04).
 6. Falha em 5 → volta ao release.env anterior (guardado). O schema NÃO volta atrás: regra expand & contract.   7. No fim: verify-audit e uma linha de log com os digests. Nunca imprime variáveis de ambiente.
Staging (decisão do owner): o mesmo deploy.sh num VPS temporário por versão ou no VPS de testes do owner, antes de produção; sem custo fixo. No VPS, o `docker login ghcr.io` é feito pelo owner com um token só de leitura de pacotes.
```

## Feito quando
- [ ] O workflow passa num validador (ex.: `actionlint` em contentor) e não usa nenhuma action por etiqueta móvel; `push-images.sh --dry-run` imprime os 5 comandos `buildx` com `--platform linux/amd64`; `docs/runbooks/deploy.md` cobre os dois caminhos e o que o owner faz uma vez.
- [ ] Teste novo `deploy-test.sh` (stack local do cartão 14, imagens `local`): deploy feliz → `ready`, com 0 respostas 5xx num ciclo de pedidos ao edge; imagem da API avariada de propósito → rollback automático e o serviço continua a responder; migration com `DROP COLUMN` sem cabeçalho → pára no passo 1 sem tocar na BD; `--dry-run` só imprime o plano.

## Prova (um comando)
`infra/scripts/tests/deploy-test.sh` → esperado: `OK: deploy rollback compat dry-run zero-5xx`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- `infra/scripts/tests/check-migration-compat-test.sh` (01) e `infra/scripts/tests/compose-prod-lint.sh` (14).
