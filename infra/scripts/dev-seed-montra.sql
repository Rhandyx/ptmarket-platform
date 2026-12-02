-- Dados de demonstração da montra (épico 04, cartão 13; spec 14 §1-§2).
-- SÓ DESENVOLVIMENTO. NUNCA em staging nem em produção.
--
-- Corre com psql como o migrator de dev (nunca superuser) e RECUSA correr sem `-v confirm_dev=yes`:
--   psql "postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket" -v confirm_dev=yes -f infra/scripts/dev-seed-montra.sql
--   ... -v confirm_dev=yes -v mode=remove -f ...      (remove; `mode=seed` é o valor por defeito)
-- Idempotente: ids derivados do slug/chave (md5) + ON CONFLICT DO NOTHING; o seed repetido não muda nada.
-- Tudo o que cria tem slug com o prefixo `demo-` (lojas, tenants, entidades, categorias). Caixa negra: ator
-- `system` e request id próprio (sem desligar triggers nem tocar em audit.*). Sem migrations.

\set ON_ERROR_STOP on
\if :{?confirm_dev}
\else
  \set confirm_dev no
\endif
\if :{?mode}
\else
  \set mode seed
\endif
SELECT set_config('demo.confirm', :'confirm_dev', false), set_config('demo.mode', :'mode', false);
DO $$
BEGIN
    IF current_setting('demo.confirm') <> 'yes' THEN
        RAISE EXCEPTION 'dev-seed-montra: recusado. Só dev; passa -v confirm_dev=yes';
    END IF;
    IF current_setting('demo.mode') NOT IN ('seed', 'remove') THEN
        RAISE EXCEPTION 'dev-seed-montra: mode tem de ser seed ou remove (recebido %)', current_setting('demo.mode');
    END IF;
    IF current_user <> 'ptmarket_migrator' THEN
        RAISE EXCEPTION 'dev-seed-montra: corre como ptmarket_migrator (recebido %)', current_user;
    END IF;
END
$$;
SELECT :'mode' = 'remove' AS is_remove \gset

BEGIN;
SELECT set_config('app.actor_type', 'system', true);
SELECT set_config('app.actor_label', 'dev-seed-montra', true);
SELECT set_config('app.request_id', uuidv7()::text, true);

-- Contexto partilhado (o papel app lê-o): canal nacional PT e canal white-label.
CREATE TEMP TABLE demo_ctx (national uuid, camara uuid);
GRANT SELECT ON demo_ctx TO ptmarket_app;

\if :is_remove
-- ===========================================================================
-- REMOVE
-- ===========================================================================
INSERT INTO demo_ctx
SELECT (SELECT id FROM tenants WHERE tenant_type = 'national_portal' AND country_code = 'PT'),
       (SELECT id FROM tenants WHERE slug = 'demo-camara');

-- Patrocínios das entidades demo- (só o migrator os apaga; as lojas demo- só têm patrocínios destas entidades).
DELETE FROM store_sponsorships ss
WHERE ss.sponsor_entity_id IN (SELECT id FROM sponsor_entities WHERE slug LIKE 'demo-%');

SET LOCAL ROLE ptmarket_app;
SELECT set_config('app.current_tenant_id', (SELECT national::text FROM demo_ctx), true);
DO $$
DECLARE
    r record;
    v_deleted int := 0;
    v_kept    int := 0;
BEGIN
    -- Lojas do próprio tenant nacional (as de outro tenant nunca são tocadas: filtro por prefixo demo-).
    FOR r IN SELECT md5('demo-store-' || n)::uuid AS id FROM unnest(ARRAY[
             'demo-padaria-do-rossio', 'demo-quinta-do-vale', 'demo-mercearia-da-ribeira',
             'demo-artesanato-da-serra', 'demo-garrafeira-do-largo', 'demo-doces-da-avo']) AS n LOOP
        PERFORM set_config('app.store_id', r.id::text, true);
        BEGIN
            DELETE FROM public.stores WHERE id = r.id;   -- cascata: produtos e variantes
            v_deleted := v_deleted + 1;
        EXCEPTION WHEN foreign_key_violation OR insufficient_privilege THEN
            -- product_price_history é ON DELETE RESTRICT e não se apaga: despublicar e desativar.
            UPDATE public.products SET is_published = false WHERE store_id = r.id;
            UPDATE public.stores SET is_active = false WHERE id = r.id;
            v_kept := v_kept + 1;
        END;
    END LOOP;
    PERFORM set_config('app.store_id', '', true);
    PERFORM set_config('demo.kept', v_kept::text, true);
    RAISE NOTICE 'remove: % lojas apagadas, % desativadas (histórico de preços não se apaga) e produtos despublicados',
        v_deleted, v_kept;
END
$$;
RESET ROLE;

DELETE FROM sponsor_entities WHERE slug LIKE 'demo-%';
DELETE FROM categories WHERE slug LIKE 'demo-%';
DELETE FROM tenants t WHERE t.slug = 'demo-camara';
DELETE FROM tenants t WHERE t.slug = 'demo-portal' AND current_setting('demo.kept')::int = 0;

COMMIT;
\else
-- ===========================================================================
-- SEED
-- ===========================================================================
-- 1. Tenants: canal nacional PT (reutiliza o existente; senão cria demo-portal) e white-label demo-camara.
INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code)
SELECT md5('demo-tenant-portal')::uuid, 'demo-portal', 'demo-portal.localhost', 'Portal Demo (dev)',
       'national_portal', 'PT'
WHERE NOT EXISTS (SELECT 1 FROM tenants WHERE tenant_type = 'national_portal' AND country_code = 'PT');

INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code)
VALUES (md5('demo-tenant-camara')::uuid, 'demo-camara', 'demo-camara.localhost', 'Câmara Demo (dev)',
        'municipal', 'PT')
ON CONFLICT DO NOTHING;

INSERT INTO demo_ctx
SELECT (SELECT id FROM tenants WHERE tenant_type = 'national_portal' AND country_code = 'PT'),
       (SELECT id FROM tenants WHERE slug = 'demo-camara');

-- 2. Entidades (áreas DICOFRE reais: 0101 Águeda; 010103 freguesia de Águeda).
INSERT INTO sponsor_entities (id, kind, country_code, name, slug, area_code, channel_tenant_id)
SELECT md5('demo-entity-camara')::uuid, 'municipality', 'PT', 'Câmara Municipal Demo', 'demo-camara-municipio',
       '0101', (SELECT camara FROM demo_ctx)
UNION ALL
SELECT md5('demo-entity-junta')::uuid, 'parish', 'PT', 'Junta de Freguesia Demo', 'demo-junta-freguesia',
       '010103', NULL
UNION ALL
SELECT md5('demo-entity-associacao')::uuid, 'association', 'PT', 'Associação de Comerciantes Demo',
       'demo-associacao-comerciantes', NULL, NULL
ON CONFLICT DO NOTHING;

-- 3. Categorias: 4 raízes + 8 filhas; demo-casa e demo-utilidades ficam sem produtos.
INSERT INTO categories (id, parent_id, slug, name, default_vat_rate_bps, is_featured, sort_order)
SELECT md5('demo-cat-' || v.slug)::uuid, md5('demo-cat-' || v.parent)::uuid, v.slug,
       jsonb_build_object('pt', v.nm), v.vat, v.feat, v.ord
FROM (VALUES
    ('demo-alimentacao', NULL,               'Alimentação',          600, true,  1),
    ('demo-bebidas',     NULL,               'Bebidas',              2300, false, 2),
    ('demo-artesanato',  NULL,               'Artesanato',           2300, true,  3),
    ('demo-casa',        NULL,               'Casa',                 2300, false, 4),
    ('demo-padaria',     'demo-alimentacao', 'Padaria',              600, false, 1),
    ('demo-queijos',     'demo-alimentacao', 'Queijos e enchidos',   600, false, 2),
    ('demo-conservas',   'demo-alimentacao', 'Conservas',            1300, false, 3),
    ('demo-doces',       'demo-alimentacao', 'Doces e compotas',     600, false, 4),
    ('demo-vinhos',      'demo-bebidas',     'Vinhos',               2300, false, 1),
    ('demo-ceramica',    'demo-artesanato',  'Cerâmica',             2300, false, 1),
    ('demo-texteis',     'demo-artesanato',  'Têxteis',              2300, false, 2),
    ('demo-utilidades',  'demo-casa',        'Utilidades',           2300, false, 1)
) AS v(slug, parent, nm, vat, feat, ord)
ORDER BY (v.parent IS NOT NULL)
ON CONFLICT DO NOTHING;

-- 4. Dados das lojas e dos produtos (tabelas temporárias legíveis pela app).
--    escopo: national | local_only | pickup_only. 6 lojas, todas no canal nacional.
CREATE TEMP TABLE demo_stores AS SELECT * FROM (VALUES
    (1, 'demo-padaria-do-rossio',    'Padaria do Rossio',      'national',    false, false, '010109'),
    (2, 'demo-quinta-do-vale',       'Quinta do Vale',         'local_only',  false, true,  '010103'),
    (3, 'demo-mercearia-da-ribeira', 'Mercearia da Ribeira',   'pickup_only', false, false, '010112'),
    (4, 'demo-artesanato-da-serra',  'Artesanato da Serra',    'national',    true,  false, '010109'),
    (5, 'demo-garrafeira-do-largo',  'Garrafeira do Largo',    'national',    false, false, '010103'),
    (6, 'demo-doces-da-avo',         'Doces da Avó',           'national',    false, false, '010112')
) AS t(n, slug, nm, scope, art53, vacation, dicofre);

-- (chave, loja, categoria, título, preço em cêntimos, stock, publicado)
CREATE TEMP TABLE demo_products AS SELECT * FROM (VALUES
    ('p01', 1, 'demo-padaria',   'Pão de Mafra',                    420, 30, true),
    ('p02', 1, 'demo-padaria',   'Broa de milho',                   380, 25, true),
    ('p03', 1, 'demo-padaria',   'Pão de centeio integral',         450, 12, true),
    ('p04', 1, 'demo-padaria',   'Bolo-rei artesanal',             1890, 8,  true),
    ('p05', 1, 'demo-doces',     'Pastéis de nata (caixa de 6)',    690, 20, true),
    ('p06', 1, 'demo-doces',     'Queijadas de Sintra',             550, 0,  true),
    ('p07', 1, 'demo-padaria',   'Pão de ló de Ovar',              1450, 6,  true),
    ('p08', 2, 'demo-queijos',   'Queijo da Serra amanteigado',    1650, 14, true),
    ('p09', 2, 'demo-queijos',   'Chouriço de carne',               790, 40, true),
    ('p10', 2, 'demo-queijos',   'Presunto cortado à faca',        1990, 9,  true),
    ('p11', 2, 'demo-conservas', 'Azeitonas curadas em salmoura',   420, 35, true),
    ('p12', 2, 'demo-conservas', 'Mel de rosmaninho',               850, 22, true),
    ('p13', 2, 'demo-queijos',   'Queijo de ovelha curado',        1290, 0,  true),
    ('p14', 2, 'demo-conservas', 'Azeite virgem extra (500 ml)',   1190, 50, true),
    ('p15', 3, 'demo-conservas', 'Conserva de sardinha em azeite',  320, 80, true),
    ('p16', 3, 'demo-conservas', 'Atum em lombos',                  490, 60, true),
    ('p17', 3, 'demo-doces',     'Compota de figo',                 560, 18, true),
    ('p18', 3, 'demo-doces',     'Doce de abóbora e noz',           590, 15, true),
    ('p19', 3, 'demo-bebidas',   'Sumo de laranja natural',         290, 40, true),
    ('p20', 3, 'demo-bebidas',   'Aguardente de medronho',         1890, 10, true),
    ('p21', 3, 'demo-queijos',   'Alheira de Mirandela',            640, 28, true),
    ('p22', 4, 'demo-ceramica',  'Prato de barro negro',           2400, 7,  true),
    ('p23', 4, 'demo-ceramica',  'Caneca de grés esmaltada',       1400, 16, true),
    ('p24', 4, 'demo-ceramica',  'Galo de Barcelos pintado à mão', 1800, 11, true),
    ('p25', 4, 'demo-texteis',   'Manta de lã de Trás-os-Montes',  5900, 4,  true),
    ('p26', 4, 'demo-texteis',   'Toalha de linho bordada',        3800, 0,  true),
    ('p27', 4, 'demo-texteis',   'Colcha de retalhos',             8500, 3,  true),
    ('p28', 4, 'demo-ceramica',  'Azulejo pintado (peça)',          950, 45, true),
    ('p29', 5, 'demo-vinhos',    'Vinho tinto do Dão reserva',     1590, 24, true),
    ('p30', 5, 'demo-vinhos',    'Vinho branco Vinho Verde',        790, 36, true),
    ('p31', 5, 'demo-vinhos',    'Vinho do Porto Tawny 10 anos',   2490, 12, true),
    ('p32', 5, 'demo-conservas', 'Pimentos assados em conserva',    410, 33, true),
    ('p33', 5, 'demo-vinhos',    'Espumante bruto da Bairrada',    1250, 17, true),
    ('p34', 5, 'demo-bebidas',   'Ginjinha de Óbidos',             1390, 21, true),
    ('p35', 6, 'demo-doces',     'Ovos moles de Aveiro',            950, 14, true),
    ('p36', 6, 'demo-doces',     'Arroz doce (tigela)',             350, 26, true),
    ('p37', 6, 'demo-padaria',   'Bolachas de azeite',              480, 37, true),
    ('p38', 6, 'demo-doces',     'Pão-de-ló de Margaride',         1250, 9,  true),
    ('p39', 6, 'demo-doces',     'Compota de abóbora',              540, 19, true),
    ('p40', 6, 'demo-padaria',   'Pão de água',                     240, 44, true),
    ('p41', 1, 'demo-padaria',   'Bolo de bolacha (rascunho)',      990, 5,  false),
    ('p42', 3, 'demo-doces',     'Marmelada caseira (rascunho)',    620, 5,  false)
) AS t(key, store_n, cat, title, price, stock, published);

-- Variantes extra (5 produtos com 2-3 variantes): (produto, sufixo, atributo, preço, stock)
CREATE TEMP TABLE demo_extra_variants AS SELECT * FROM (VALUES
    ('p01', 'b', 'Tamanho', 'Grande',  780, 10),
    ('p08', 'b', 'Peso',    '400 g',   2890, 6),
    ('p22', 'b', 'Cor',     'Preto',   2600, 5),
    ('p22', 'c', 'Cor',     'Castanho', 2600, 3),
    ('p25', 'b', 'Tamanho', 'Casal',   8900, 2),
    ('p29', 'b', 'Formato', 'Magnum',  3190, 8),
    ('p29', 'c', 'Formato', 'Caixa de 3', 4390, 5)
) AS t(key, suf, attr, val, price, stock);

-- Omnibus: preço inicial -> final (UPDATE depois do INSERT; o trigger grava o histórico). 3 descidas, 1 subida.
CREATE TEMP TABLE demo_omni AS SELECT * FROM (VALUES
    ('p01', 'a',  520,  420),
    ('p05', 'a',  890,  690),
    ('p12', 'a', 1100,  850),
    ('p20', 'a', 1590, 1890)
) AS t(key, suf, initial_price, final_price);

GRANT SELECT ON demo_stores, demo_products, demo_extra_variants, demo_omni TO ptmarket_app;

-- 5. Lojas, produtos e variantes pela app (RLS por loja: app.store_id = a loja em causa).
SET LOCAL ROLE ptmarket_app;
SELECT set_config('app.current_tenant_id', (SELECT national::text FROM demo_ctx), true);
DO $$
DECLARE
    s record;
    v_tenant uuid := (SELECT national FROM demo_ctx);
BEGIN
    FOR s IN SELECT * FROM demo_stores ORDER BY n LOOP
        PERFORM set_config('app.store_id', md5('demo-store-' || s.slug)::uuid::text, true);

        INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email, phone, is_vacation_mode,
                                   vacation_message, supports_click_collect, supports_local_courier,
                                   supports_national_shipping, vat_exempt_art53, shipping_scope, is_active,
                                   storefront_dicofre, storefront_address)
        VALUES (md5('demo-store-' || s.slug)::uuid, v_tenant, s.nm, s.slug, s.nm || ' Lda',
                '5099900' || lpad(s.n::text, 2, '0'), 'PT5000000000000000000' || lpad(s.n::text, 4, '0'),
                s.slug || '@demo.invalid', '2100000' || lpad(s.n::text, 2, '0'), s.vacation,
                CASE WHEN s.vacation THEN 'Em férias até ao fim do mês. Voltamos já.' END,
                true, s.scope = 'local_only', s.scope = 'national', s.art53, s.scope, true, s.dicofre,
                jsonb_build_object('street', 'Rua Demo ' || s.n, 'postal_code', '3750-00' || s.n, 'city', 'Águeda'))
        ON CONFLICT DO NOTHING;

        INSERT INTO public.products (id, tenant_id, store_id, category_id, title, vat_rate_bps, is_published, images)
        SELECT md5('demo-product-' || p.key)::uuid, v_tenant, md5('demo-store-' || s.slug)::uuid,
               md5('demo-cat-' || p.cat)::uuid, jsonb_build_object('pt', p.title),
               CASE WHEN s.art53 THEN 0
                    WHEN p.cat IN ('demo-conservas') THEN 1300
                    WHEN p.cat IN ('demo-vinhos', 'demo-bebidas', 'demo-ceramica', 'demo-texteis') THEN 2300
                    ELSE 600 END,
               p.published, '[]'::jsonb
        FROM demo_products p WHERE p.store_n = s.n
        ON CONFLICT DO NOTHING;

        -- Depois de um remove que desativou (o histórico de preços não se apaga): reativar e republicar.
        UPDATE public.stores SET is_active = true WHERE id = md5('demo-store-' || s.slug)::uuid AND NOT is_active;
        -- O remove apaga as categorias demo- e o FK (ON DELETE SET NULL) deixa os produtos guardados
        -- sem categoria: repor também a category_id.
        UPDATE public.products pr SET is_published = p.published, category_id = md5('demo-cat-' || p.cat)::uuid
        FROM demo_products p WHERE p.store_n = s.n AND pr.id = md5('demo-product-' || p.key)::uuid
          AND (pr.is_published IS DISTINCT FROM p.published
               OR pr.category_id IS DISTINCT FROM md5('demo-cat-' || p.cat)::uuid);

        -- Variante base ('a'): para os produtos Omnibus entra com o preço inicial (+ preço de referência).
        INSERT INTO public.product_variants (id, tenant_id, product_id, sku, price_cents, compare_at_price_cents,
                                             stock_qty)
        SELECT md5('demo-variant-' || p.key || '-a')::uuid, v_tenant, md5('demo-product-' || p.key)::uuid,
               'DEMO-' || upper(p.key) || '-A', COALESCE(o.initial_price, p.price),
               CASE WHEN o.initial_price > o.final_price THEN o.initial_price END, p.stock
        FROM demo_products p LEFT JOIN demo_omni o ON o.key = p.key AND o.suf = 'a'
        WHERE p.store_n = s.n
        ON CONFLICT DO NOTHING;

        INSERT INTO public.product_variants (id, tenant_id, product_id, sku, attributes, price_cents, stock_qty)
        SELECT md5('demo-variant-' || e.key || '-' || e.suf)::uuid, v_tenant, md5('demo-product-' || e.key)::uuid,
               'DEMO-' || upper(e.key) || '-' || upper(e.suf), jsonb_build_object(e.attr, e.val), e.price, e.stock
        FROM demo_extra_variants e JOIN demo_products p ON p.key = e.key
        WHERE p.store_n = s.n
        ON CONFLICT DO NOTHING;

        -- Omnibus: só se o preço ainda for o inicial (a 2.ª corrida não repete a mudança).
        UPDATE public.product_variants v SET price_cents = o.final_price
        FROM demo_omni o JOIN demo_products p ON p.key = o.key
        WHERE p.store_n = s.n AND v.id = md5('demo-variant-' || o.key || '-' || o.suf)::uuid
          AND v.price_cents = o.initial_price AND o.initial_price <> o.final_price;

        -- Pedido de patrocínio da loja (nasce pending; a app só pede com o âmbito da própria loja).
        INSERT INTO public.store_sponsorships (id, tenant_id, store_id, sponsor_entity_id)
        SELECT md5('demo-spons-' || s.slug || '-' || x.ent)::uuid, v_tenant, md5('demo-store-' || s.slug)::uuid,
               md5('demo-entity-' || x.ent)::uuid
        FROM (VALUES (1, 'camara'), (2, 'camara'), (3, 'camara'), (3, 'junta'), (4, 'associacao'),
                     (5, 'camara'), (6, 'camara')) AS x(store_n, ent)
        WHERE x.store_n = s.n
        ON CONFLICT DO NOTHING;
    END LOOP;
    PERFORM set_config('app.store_id', '', true);
END
$$;
RESET ROLE;

-- 6. Decisões (migrator, ator system): pending -> active com valid_from = now(); loja 5 com valid_to no passado
--    ("active" fora da vigência: sai do white-label sem job); loja 6 fica pending.
UPDATE store_sponsorships SET status = 'active', valid_from = now(), decided_at = now(),
       decision_reason = 'demo'
WHERE status = 'pending'
  AND id IN (SELECT md5('demo-spons-' || s || '-' || e)::uuid FROM (VALUES
        ('demo-padaria-do-rossio', 'camara'), ('demo-quinta-do-vale', 'camara'),
        ('demo-mercearia-da-ribeira', 'camara'), ('demo-mercearia-da-ribeira', 'junta'),
        ('demo-artesanato-da-serra', 'associacao')) AS v(s, e));
UPDATE store_sponsorships SET status = 'active', valid_from = now() - interval '10 days',
       valid_to = now() - interval '1 day', decided_at = now(), decision_reason = 'demo (expirado)'
WHERE status = 'pending'
  AND id = md5('demo-spons-demo-garrafeira-do-largo-camara')::uuid;

COMMIT;
\endif

-- ===========================================================================
-- Contagens (a app, ator admin só de leitura: o migrator não vê stores/products por RLS)
-- ===========================================================================
BEGIN;
SELECT set_config('app.actor_type', 'admin', true);
SELECT set_config('app.request_id', uuidv7()::text, true);
SELECT set_config('app.current_tenant_id', COALESCE((SELECT id::text FROM tenants
        WHERE tenant_type = 'national_portal' AND country_code = 'PT'), ''), true);
SET LOCAL ROLE ptmarket_app;
SELECT 'lojas demo-'        AS item, count(*) AS n FROM stores WHERE slug LIKE 'demo-%'
UNION ALL SELECT 'lojas ativas', count(*) FROM stores WHERE slug LIKE 'demo-%' AND is_active
UNION ALL SELECT 'produtos', count(*) FROM products p WHERE p.store_id IN (SELECT id FROM stores WHERE slug LIKE 'demo-%')
UNION ALL SELECT 'produtos publicados', count(*) FROM products p
          WHERE is_published AND p.store_id IN (SELECT id FROM stores WHERE slug LIKE 'demo-%')
UNION ALL SELECT 'variantes', count(*) FROM product_variants v
          WHERE v.product_id IN (SELECT id FROM products WHERE store_id IN (SELECT id FROM stores WHERE slug LIKE 'demo-%'))
UNION ALL SELECT 'patrocínios', count(*) FROM store_sponsorships ss
          WHERE ss.store_id IN (SELECT id FROM stores WHERE slug LIKE 'demo-%')
UNION ALL SELECT 'patrocínios ativos', count(*) FROM store_sponsorships ss
          WHERE status = 'active' AND ss.store_id IN (SELECT id FROM stores WHERE slug LIKE 'demo-%')
UNION ALL SELECT 'categorias demo-', count(*) FROM categories WHERE slug LIKE 'demo-%'
UNION ALL SELECT 'entidades demo-', count(*) FROM sponsor_entities WHERE slug LIKE 'demo-%';
COMMIT;
