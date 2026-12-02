import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import {
  buildCursorHref,
  EmptyState,
  LoadMore,
  ProductGrid,
  StoreChip,
} from "../../components/storefront";
import { getChannel, getChannelCategories } from "../../lib/storefront/channel";
import {
  buildCanonicalUrl,
  CATALOG_PAGE_LIMIT,
  fetchProductsPage,
  fetchStoresPage,
  sanitizeCursor,
  singleQueryParam,
  visibleRootCategories,
} from "./catalog";
import styles from "./page.module.css";

export const dynamic = "force-dynamic";

const CHANNEL_DESCRIPTION: Record<string, string> = {
  national_portal: "Produtos portugueses diretamente das lojas locais de todo o país.",
  municipal: "Comércio local e produtores do concelho reunidos numa só montra.",
  niche: "Seleção curada de produtores e lojas especializadas.",
};

export async function generateMetadata(): Promise<Metadata> {
  const [incoming, channel] = await Promise.all([headers(), getChannel()]);
  const canonical = buildCanonicalUrl(incoming, "/");
  return {
    title: channel.name,
    description: CHANNEL_DESCRIPTION[channel.tenant_type] ?? "Comércio local português, com transparência.",
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default async function HomePage({
  searchParams = Promise.resolve({}),
}: {
  searchParams?: SearchParams;
}) {
  const [incoming, channel, categories, params] = await Promise.all([
    headers(),
    getChannel(),
    getChannelCategories(),
    searchParams,
  ]);
  const cursor = sanitizeCursor(singleQueryParam(params.cursor));
  const [productsRes, storesRes] = await Promise.all([
    fetchProductsPage(incoming, { cursor, limit: CATALOG_PAGE_LIMIT }),
    fetchStoresPage(incoming, { limit: 6 }),
  ]);

  const rootCategories = visibleRootCategories(categories);
  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const products = productsRes.kind === "ok" ? productsRes.data.items : [];
  const nextCursor = productsRes.kind === "ok" ? productsRes.data.next_cursor : null;
  const stores = storesRes.kind === "ok" ? storesRes.data.items : [];

  return (
    <div className={styles.stack}>
      <section className={styles.hero} aria-labelledby="montra-titulo">
        <p className={styles.eyebrow}>Montra local</p>
        <h1 id="montra-titulo" className={styles.title}>
          {channel.name}
        </h1>
        <p className={styles.lead}>
          {CHANNEL_DESCRIPTION[channel.tenant_type] ?? "O comércio local, claro e direto ao produtor."}
        </p>
        <div className={styles.heroActions}>
          <Link className={styles.actionLink} href="/lojas">
            Explorar lojas
          </Link>
          <Link className={styles.actionLink} href="/registar-loja">
            Abrir uma loja
          </Link>
        </div>
      </section>

      {rootCategories.length > 0 ? (
        <section className={styles.section} aria-labelledby="home-categorias">
          <div className={styles.sectionHead}>
            <h2 id="home-categorias" className={styles.sectionTitle}>
              Categorias
            </h2>
          </div>
          <ul className={styles.categoryList}>
            {rootCategories.map((category) => (
              <li key={category.id}>
                <Link
                  className={styles.categoryLink}
                  href={`/categoria/${encodeURIComponent(category.slug)}`}
                >
                  {category.name}
                </Link>
              </li>
            ))}
          </ul>
        </section>
      ) : null}

      <section className={styles.section} aria-labelledby="home-novidades">
        <div className={styles.sectionHead}>
          <h2 id="home-novidades" className={styles.sectionTitle}>
            Novidades
          </h2>
          <p className={styles.orderNote}>Ordenado por mais recentes primeiro.</p>
        </div>

        {productsRes.kind !== "ok" ? (
          <EmptyState
            headingLevel="h3"
            title="Catálogo temporariamente indisponível"
            description="Não foi possível carregar os produtos neste momento. Tente novamente dentro de instantes."
            actionHref="/"
            actionLabel="Tentar de novo"
          />
        ) : products.length === 0 ? (
          <EmptyState
            headingLevel="h3"
            title="Ainda sem produtos publicados"
            description="As lojas deste canal estão a preparar os primeiros artigos."
            actionHref="/lojas"
            actionLabel="Ver lojas"
          />
        ) : (
          <>
            <ProductGrid
              products={products}
              currency={channel.currency}
              cdnBase={cdnBase}
              headingLevel="h3"
              priorityCount={2}
            />
            {nextCursor ? (
              <LoadMore href={buildCursorHref("/", params, nextCursor)} />
            ) : null}
          </>
        )}
      </section>

      {stores.length > 0 ? (
        <section className={styles.section} aria-labelledby="home-lojas">
          <div className={styles.sectionHead}>
            <h2 id="home-lojas" className={styles.sectionTitle}>
              Lojas neste canal
            </h2>
            <Link className={styles.actionLink} href="/lojas">
              Ver todas as lojas
            </Link>
          </div>
          <ul className={styles.storeGrid}>
            {stores.map((store) => (
              <li key={store.slug} className={styles.storeCard}>
                <StoreChip store={store} linked showBadges cdnBase={cdnBase} />
              </li>
            ))}
          </ul>
        </section>
      ) : null}
    </div>
  );
}
