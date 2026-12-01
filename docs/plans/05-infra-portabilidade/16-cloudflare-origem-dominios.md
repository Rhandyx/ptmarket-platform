# 16 — Cloudflare: certificado de origem, origem fechada e domínios das Câmaras (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 02, 14 · **Paralelo com:** 15, Rust

## Objetivo
Trocar de VPS passa a ser mudar um IP na Cloudflare. A origem só fala com a Cloudflare, e um domínio de Câmara liga-se com um CNAME e um comando.

## Pode alterar
- `infra/caddy/sites/prod.caddy`, `infra/caddy/cf-ips.env`, `infra/scripts/{cf-ips-refresh.sh,firewall.sh,cf-custom-hostname.sh}`, `infra/scripts/tests/edge-prod-test.sh`, `docs/runbooks/cloudflare.md` (criar) · `infra/env/edge.env.example` (editar: nomes) · `docs/CUSTOS.md` (tarefa mensal)

## Não tocar
- `infra/caddy/routes.caddy` — as rotas são as mesmas de dev (é esse o objetivo).
- `backend-rust/**`, `migrations/**` — o registo automático do hostname pelo backoffice (tabela, worker, ecrã) é do épico de backoffice.

## Contexto exato (spec 12 §1 e decisão do owner sobre domínios; não ler specs)
```
TLS na edge = Cloudflare. Origem: Caddy com certificado Origin CA (ficheiros em /etc/ptmarket/certs, só de leitura; nunca no git), modo SSL "Full (strict)" e Authenticated Origin Pulls (o Caddy exige e verifica o certificado de cliente da Cloudflare). O `on_demand_tls` é só recurso, desligado.
prod.caddy: um único site :443 que aceita QUALQUER Host (nossos domínios e hostnames das Câmaras) e faz `import ptm_routes`. Host desconhecido → a API responde 404 (travão de Hosts: 30/min). Sem porta 80.
EDGE_TRUSTED_PROXIES = redes da Cloudflare (cf-ips.env; cf-ips-refresh.sh compara com a lista oficial e mostra a diferença, sem aplicar sozinho; tarefa mensal). Só assim o Caddy aceita CF-Connecting-IP.
firewall.sh: 443 só das redes da Cloudflare; SSH só por chave. ATENÇÃO: o Docker publica portas à frente do UFW; a regra tem de ficar na cadeia DOCKER-USER (ou equivalente nftables), senão a origem fica aberta.
HSTS: `includeSubDomains; preload` só nos nossos domínios; nos das Câmaras só max-age (é o que o Next já faz).
Cache na Cloudflare: só /media/* (imutável); HTML e /api/* nunca.
Câmaras (Cloudflare for SaaS; 100 hostnames grátis, depois 0,10 $/hostname/mês): a Câmara cria 1 CNAME `mercado.<domínio dela>` → `clientes.ptmarket.pt`. Só subdomínios (o domínio raiz exige Enterprise). Sem isto, um CNAME vindo de outra conta Cloudflare dá erro 1014.
cf-custom-hostname.sh create|status|delete <hostname> [--dry-run]: API "Custom Hostnames" com CF_API_TOKEN (âmbito mínimo, só essa zona) e CF_ZONE_ID do ambiente; recusa domínios raiz e hostnames dos nossos domínios; `status` espera `status = active` e `ssl.status = active`; nunca imprime o token.
A confirmar na documentação atual da Cloudflare ANTES de escrever: como "Full (strict)" e Authenticated Origin Pulls validam a origem para custom hostnames. Se o Origin CA não servir: parar e reportar alternativas e custo.
```

## Feito quando
- [ ] `caddy validate` com `EDGE_ENV=prod` e certificados fictícios; `docs/runbooks/cloudflare.md` lista o que o owner configura na conta (registos, SSL, AOP, cache, hostname de recurso, token) e como se troca o IP de origem.
- [ ] Teste novo `edge-prod-test.sh`: sem certificado de cliente → recusado no TLS; com o da CA de teste → 200; Host qualquer chega intacto ao upstream; `CF-Connecting-IP` só é aceite de um peer em `EDGE_TRUSTED_PROXIES`; `cf-custom-hostname.sh --dry-run` recusa `camara.pt` e `x.ptmarket.pt` e aceita `mercado.cm-exemplo.pt`; `firewall.sh --check` imprime as regras sem as aplicar.

## Prova (um comando)
`infra/scripts/tests/edge-prod-test.sh` → esperado: `OK: mtls host ip hostname firewall`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Edge de dev e media (02, 08) — `edge-dev-test.sh` e `edge-media-test.sh`.
