# 17 — Runbook de cutover de VPS + ensaio local (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 03, 05, 09, 10, 11, 12, 14, 15, 16 · **Paralelo com:** —

## Objetivo
Mudar de VPS segue uma lista escrita, ensaiada com dois stacks locais, com zero pedidos falhados e zero dados perdidos.

## Pode alterar
- `docs/runbooks/cutover-vps.md`, `infra/scripts/cutover-rehearsal.sh` (criar) · `infra/README.md` (ligação)

## Não tocar
- Scripts e configurações dos cartões 02–16 — se o ensaio falhar por causa de um deles, parar e reportar qual.
- Volumes e dados de dev (`ptmarket-dev`) — o ensaio usa dois projetos compose próprios (`ptm-old`, `ptm-new`), removidos no fim.

## Contexto exato (documento do owner §1 e §3 + decisões deste épico; não ler specs)
```
Antes (dias): VPS novo com Debian + Docker; firewall (16); /etc/ptmarket/*.env copiados pelo owner por canal seguro; túnel WireGuard entre os dois; pull das MESMAS imagens (digests iguais). Nenhuma migration na janela.
1. Novo: Postgres como standby do antigo (pg-standby-init.sh); esperar atraso ≈ 0. Resto do stack novo parado.
2. Antigo: pgbouncer-pause.sh (os pedidos ficam retidos, não falham; alvo ≤ 30 s no total dos passos 2–4).
3. Confirmar que o standby recebeu tudo (LSN igual) → pg-promote.sh no novo.
4. Antigo: PgBouncer aponta ao novo primário pelo túnel → RELOAD → pgbouncer-resume.sh (o antigo continua a servir, já com a BD nova).
5. Novo: arrancar api/worker/web; /health/ready = 200; smoke por Host (portal, admin, um domínio de Câmara).
6. Cloudflare: trocar o IP de origem dos registos (proxied) e do hostname de recurso das Câmaras.
7. Antigo, com o tráfego a zero: parar a api (acaba os pedidos); `drain-check --flush-alerts` até dar 0 (o worker antigo escoa o Redis antigo para a BD nova); só então parar worker e Redis antigos.
8. Novo: backups (11) a correr e 1.º backup base feito; verify-audit sem quebras; a raiz diária chega ao WORM.
9. Antigo, 24 h depois: guardar os logs do pgaudit conforme a retenção, destruir discos e servidor; rodar passwords da BD, INTERNAL_PROXY_TOKEN e token do registo. NÃO rodar na janela: CSRF_KEY, ACCOUNT_HASH_KEY, TOTP_ENC_KEY (essa roda-se com TOTP_ENC_KEYS_OLD).
Retrocesso: antes do passo 3 = RESUME no antigo e nada mudou; depois do 3 não se volta ao primário antigo: o retrocesso é manter o tráfego no VPS antigo a usar a BD nova (passo 4).
Efeitos aceites do Redis novo vazio: staff inativo há mais de 30 min (plataforma 15 min) volta a fazer login; travões recomeçam a contar; clientes não notam. Media: nada a copiar (bucket). WORM e backups: externos. Depois de um restauro PITR (não é este caso): reaplicar os pedidos de apagamento RGPD posteriores ao ponto.
```

## Feito quando
- [ ] O runbook tem, por passo: comando exato, verificação, critério de avanço, retrocesso e quem faz (owner ou supervisor); e uma tabela "o que vive onde" (Postgres, Redis, bucket de media, WORM, backups, `/etc/ptmarket`) com o que acontece a cada um se o VPS morrer sem aviso.
- [ ] `cutover-rehearsal.sh` executa os passos 1–7 entre `ptm-old` e `ptm-new` com um ciclo contínuo de leituras e escritas pelo edge e afirma: 0 respostas 5xx, pausa máxima ≤ 30 s, todas as escritas confirmadas existem no novo, `audit.audit_verify_chain` sem quebras, `drain-check` = 0 no antigo, eventos depois do passo 4 com `db_user = ptmarket_app`.

## Prova (um comando)
`infra/scripts/cutover-rehearsal.sh` → esperado: `OK: 0 falhas, pausa <= 30 s, cadeia íntegra, redis a zero`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Todos os `infra/scripts/tests/*.sh` do épico; no stack novo do ensaio, login de staff + 2FA e uma página da montra por Host de Câmara (`ux-reviewer`).
