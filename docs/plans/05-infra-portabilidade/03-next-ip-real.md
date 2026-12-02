# 03 — Next: reenviar o IP real do cliente à API (épico: 05-infra-portabilidade)

**Agente:** agy (Antigravity) — **executor: agy; auditoria e prova: Claude Code** (`security-auditor` + `ux-reviewer`) · **Modelo:** — · **Depende de:** 02 (contrato do cabeçalho) · **Paralelo com:** cartões Rust/BD/infra; **não** com outro trabalho em curso em `src/lib/api/`

## Objetivo
Os pedidos do SSR e das Server Actions chegam à API com o IP do visitante, para os travões por IP e a caixa negra deixarem de ver o IP do Next. Fecha a dívida (2) do ESTADO de 27/11.

## Pode alterar
- `frontend-web/src/lib/api/server.ts` (editar) · `frontend-web/src/lib/api/client.test.ts` (editar)

## Não tocar
- `frontend-web/src/proxy.ts` (é o cartão 19), `next.config.ts`, `src/app/**`.
- `backend-rust/**` — a API já confia em `CF-Connecting-IP` pelo peer; não muda.

## Contexto exato (não ler specs)
```
Edge (cartão 02): o Caddy reescreve SEMPRE `CF-Connecting-IP` com o IP validado do cliente antes de entregar ao
Next. Em produção o Next só é alcançável pelo Caddy (rede interna). Em dev sem edge o cabeçalho não existe.
API (backend-rust/src/http/client_ip.rs): usa `CF-Connecting-IP` só se o peer TCP estiver em TRUSTED_PROXY_CIDRS
e o cabeçalho tiver UM só valor que seja um IP válido; senão usa o peer.
server.ts hoje reenvia: X-Forwarded-Host (validado), X-Internal-Token, Cookie, X-Request-Id.
Novo: se o pedido de entrada tiver `cf-connecting-ip` com um único IPv4/IPv6 válido (sem vírgulas, sem porta,
≤ 45 caracteres), reenviar `CF-Connecting-IP: <valor>`; qualquer outra forma → não reenviar nada (nunca erro,
nunca X-Forwarded-For). O cliente do browser (`baseUrl: ""`) não muda.
Dados pessoais (RGPD): o IP não vai para logs nem para mensagens de erro do Next.
```

## Feito quando
- [ ] `createServerApi` reenvia o cabeçalho só na forma válida; nada muda para quem não o traz.
- [ ] Teste novo em `client.test.ts`: IPv4 válido e IPv6 válido reenviados; lista com vírgula, texto, valor com porta e valor com `\r\n` não reenviados; o token interno continua a não aparecer em erros.
- [ ] Com o perfil `edge` do cartão 02, um login de staff falhado fica na caixa negra com o IP do browser e não com o do Next (ver o evento `auth.staff_login` pela timeline ou por SQL em dev).

## Prova (um comando)
`cd frontend-web && npm run verify` → esperado: verde, com os casos novos.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Painel: login de staff + 2FA (04/07) através do edge — prova do Claude Code, Chromium e WebKit, com e sem JS; usar um utilizador novo por corrida (o travão de 2FA acumula).
- Montra (04/10–12), se já existir: uma página pública por `demo-camara.localhost` através do edge.

## Revisão (02/12/2026): código aprovado; prova pelo edge pendente do 02
Auditoria sem Crítico/Alto. O Médio é de configuração, de dev: com o Next acessível fora do `127.0.0.1` e o peer dele confiado na API, o IP é forjável. Passou para o cartão 02 ("Nota da auditoria do cartão 03"). `npm run verify` verde (177). **Falta (o Claude Code faz quando o 02 fechar):** o 3.º "Feito quando" (login de staff falhado na caixa negra com o IP do browser) e o "Re-provar" pelo edge. **Baixos (agy, sem pressa):** fixar por teste os casos `>45 caracteres`, `:::`, `::ffff:999.1.1.1`, espaços nas pontas e `\t`/`\x7f` (o código já os trata).
