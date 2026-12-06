# 16 — Cloudflare: certificado de origem, origem fechada e domínios das Câmaras (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 02, 14 · **Paralelo com:** 15, Rust

## Objetivo
Trocar de VPS passa a ser mudar um IP na Cloudflare. A origem só fala com a Cloudflare, e um domínio de Câmara liga-se com um CNAME e um comando. O que é da conta Cloudflare é feito à mão pelo owner, por uma checklist.

## Pode alterar
- `infra/caddy/sites/prod.caddy`, `infra/caddy/cf-ips.env`, `infra/scripts/{cf-ips-refresh.sh,firewall.sh,cf-custom-hostname.sh,cf-prereq-check.sh}`, `infra/scripts/tests/edge-prod-test.sh`, `docs/runbooks/cloudflare.md` (criar) · `infra/env/edge.env.example` (editar: nomes) · `docs/CUSTOS.md` (tarefa mensal)

## Não tocar
- `infra/caddy/routes.caddy` — as rotas são as mesmas de dev (é esse o objetivo).
- `backend-rust/**`, `migrations/**` — o registo automático do hostname pelo backoffice é do épico de backoffice. A conta Cloudflare: nenhum script cria zonas, certificados, buckets ou registos DNS.

## Contexto exato (spec 12 §1 e decisões do owner de 01/12; não ler specs)
```
PRÉ-REQUISITO MANUAL DO OWNER (checklist em docs/runbooks/cloudflare.md, com caixa de verificação e "como confirmar" por linha):
 [ ] Origin Certificate criado (cobre os nossos domínios) e posto em /etc/ptmarket/certs no VPS (0600; nunca no git nem na conversa)   [ ] SSL "Full (strict)"
 [ ] mTLS: Authenticated Origin Pulls ligado   [ ] registos dos nossos domínios proxied para o IP do VPS
 [ ] bucket R2 da media + domínio público `cdn.ptmarket.pt` ligado ao bucket (leitura pública de objetos, sem listagem), token S3 só desse bucket para a API
 [ ] Cloudflare for SaaS: hostname de recurso e `clientes.ptmarket.pt` (alvo do CNAME das Câmaras)   [ ] token de API só para Custom Hostnames dessa zona (para o script)
 [ ] alerta de faturação. cf-prereq-check.sh confirma de fora o que é verificável (DNS de cdn e clientes, resposta 200 de um objeto de teste em cdn, TLS da origem a exigir certificado de cliente) e lista o que falta; não altera nada.
prod.caddy: um único site :443 com o Origin Certificate, que exige e verifica o certificado de cliente da Cloudflare (mTLS), aceita QUALQUER Host (nossos domínios e hostnames das Câmaras) e faz `import ptm_routes`. Host desconhecido → a API responde 404 (travão de Hosts: 30/min). Sem porta 80. O `on_demand_tls` fica desligado.
EDGE_TRUSTED_PROXIES = redes da Cloudflare (cf-ips.env; cf-ips-refresh.sh compara com a lista oficial e mostra a diferença, sem aplicar sozinho; tarefa mensal). Só assim o Caddy aceita CF-Connecting-IP.
firewall.sh: 443 só das redes da Cloudflare; SSH só por chave. ATENÇÃO: o Docker publica portas à frente do UFW; a regra tem de ficar na cadeia DOCKER-USER (ou equivalente nftables), senão a origem fica aberta.
HSTS: `includeSubDomains; preload` só nos nossos domínios; nos das Câmaras só max-age (é o que o Next já faz). Cache: HTML e /api/* nunca; as imagens são do domínio cdn (cache longa pelo Cache-Control gravado no upload).
Câmaras (100 hostnames grátis, depois 0,10 $/hostname/mês): a Câmara cria 1 CNAME `mercado.<domínio dela>` → `clientes.ptmarket.pt`. Só subdomínios. Sem Cloudflare for SaaS, um CNAME de outra conta Cloudflare dá erro 1014.
cf-custom-hostname.sh create|status|delete <hostname> [--dry-run]: API "Custom Hostnames" com CF_API_TOKEN e CF_ZONE_ID do ambiente; recusa domínios raiz e hostnames dos nossos domínios; `status` espera `status = active` e `ssl.status = active`; nunca imprime o token.
A confirmar na documentação atual da Cloudflare ANTES de escrever: como "Full (strict)" e o mTLS validam a origem para custom hostnames. Se o Origin Certificate não servir: parar e reportar alternativas e custo.
```

Nota do cartão 05/11 (backups, 06/12): o firewall de saída (DOCKER-USER) tem de limitar a rede `<projeto>_storagebox` (só o contentor `backup-shipper`) ao IP da Storage Box, porta 23; o contentor do Postgres não tem rede de saída. A rede externa `replication` (túnel WireGuard) TEM de ser `--internal`, senão devolve saída ao Postgres: o `firewall.sh --check` deve correr também `infra/scripts/check-pg-networks.sh <rede de replicação>` e falhar se ela não for interna.

## Feito quando
- [ ] `caddy validate` com `EDGE_ENV=prod` e certificados fictícios; o runbook tem a checklist acima, a troca do IP de origem e o que fazer se um item falhar.
- [ ] Teste novo `edge-prod-test.sh`: sem certificado de cliente → recusado no TLS; com o da CA de teste → 200; Host qualquer chega intacto ao upstream; `CF-Connecting-IP` só é aceite de um peer em `EDGE_TRUSTED_PROXIES`; `/media/x.webp` → 404 na origem; `cf-custom-hostname.sh --dry-run` recusa `camara.pt` e `x.ptmarket.pt` e aceita `mercado.cm-exemplo.pt`; `firewall.sh --check` e `cf-prereq-check.sh --dry-run` não alteram nada.

## Prova (um comando)
`infra/scripts/tests/edge-prod-test.sh` → esperado: `OK: mtls host ip media hostname firewall`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Edge de dev (02) — `infra/scripts/tests/edge-dev-test.sh`.
