import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import {
  buildCursorHref,
  EmptyState,
  LoadMore,
  ProductGrid,
} from "../../../components/storefront";
import { getChannel, getChannelCategories } from "../../../lib/storefront/channel";
import {
  buildCanonicalUrl,
  CATALOG_PAGE_LIMIT,
  fetchProductsPage,
  sanitizeCursor,
  singleQueryParam,
  visibleRootCategories,
} from "../catalog";
import styles from "../page.module.css";

export const dynamic = "force-dynamic";

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

function normalizeQuery(raw: string | null): string {
  const cleaned = (raw ?? "").replace(/[\u0000-\u001f\u007f]/g, "").trim();
  return Array.from(cleaned).slice(0, 200).join("");
}

export async function generateMetadata({
  searchParams = Promise.resolve({}),
}: {
  searchParams?: SearchParams;
}): Promise<Metadata> {
  const [incoming, channel, params] = await Promise.all([
    headers(),
    getChannel(),
    searchParams,
  ]);
  const q = normalizeQuery(singleQueryParam(params.q));
  const canonical = buildCanonicalUrl(incoming, "/pesquisa");
  return {
    title: q ? `Resultados para «${q}» · ${channel.name}` : `Pesquisar · ${channel.name}`,
    robots: { index: false, follow: false },
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

export default async function PesquisaPage({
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

  const q = normalizeQuery(singleQueryParam(params.q));
  const cursor = sanitizeCursor(singleQueryParam(params.cursor));
  const rootCategories = visibleRootCategories(categories);
  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;

  const productsRes = q
    ? await fetchProductsPage(incoming, { q, cursor, limit: CATALOG_PAGE_LIMIT })
    : null;

  return (
    <div className={styles.stack}>
      <header className={styles.hero}>
        <p className={styles.eyebrow}>Pesquisa</p>
        <h1 className={styles.title}>
          {q ? `Resultados para «${q}»` : "Pesquisar na montra"}
        </h1>
        <form
          className={styles.searchForm}
          role="search"
          method="get"
          action="/pesquisa"
          aria-label="Pesquisar no catálogo"
        >
          <label className={styles.srOnly} htmlFor="pesquisa-catalogo-q">
            Termo de pesquisa
          </label>
          <input
            id="pesquisa-catalogo-q"
            name="q"
            type="search"
            defaultValue={q}
            placeholder="O que procura?"
            className={styles.searchInput}
            maxLength={200}
          />
          <button type="submit" className={styles.searchSubmit}>
            Pesquisar
          </button>
        </form>
        {q ? <p className={styles.orderNote}>Ordenado por mais recentes primeiro.</p> : null}
      </header>

      {!q ? (
        rootCategories.length > 0 ? (
          <section className={styles.section} aria-labelledby="pesquisa-sugestoes">
            <h2 id="pesquisa-sugestoes" className={styles.sectionTitle}>
              Explorar por categoria
            </h2>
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
        ) : null
      ) : (
        <section className={styles.section} aria-labelledby="pesquisa-resultados">
          <h2 id="pesquisa-resultados" className={styles.sectionTitle}>
            Produtos encontrados
          </h2>

          {productsRes?.kind === "rate_limited" ? (
            <p role="alert" className={styles.notice}>
              Demasiadas pesquisas seguidas. Aguarde alguns segundos e tente de novo.
            </p>
          ) : productsRes?.kind !== "ok" ? (
            <EmptyState
              headingLevel="h3"
              title="Pesquisa temporariamente indisponível"
              description="Não foi possível concluir a pesquisa neste momento."
              actionHref="/pesquisa"
              actionLabel="Limpar pesquisa"
            />
          ) : productsRes.data.items.length === 0 ? (
            <div className={styles.stack}>
              <EmptyState
                headingLevel="h3"
                title="Sem resultados para a sua pesquisa"
                description="Experimente outro termo ou explore uma das categorias disponíveis."
                actionHref="/"
                actionLabel="Voltar ao início"
              />
              {rootCategories.length > 0 ? (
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
              ) : null}
            </div>
          ) : (
            <>
              <ProductGrid
                products={productsRes.data.items}
                currency={channel.currency}
                cdnBase={cdnBase}
                headingLevel="h3"
                priorityCount={2}
              />
              {productsRes.data.next_cursor ? (
                <LoadMore
                  href={buildCursorHref(
                    "/pesquisa",
                    { q },
                    productsRes.data.next_cursor,
                  )}
                />
              ) : null}
            </>
          )}
        </section>
      )}
    </div>
  );
}
