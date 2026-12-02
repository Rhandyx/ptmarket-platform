import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound } from "next/navigation";
import {
  buildCursorHref,
  EmptyState,
  LoadMore,
  ProductGrid,
} from "../../../../components/storefront";
import { getChannel, getChannelCategories } from "../../../../lib/storefront/channel";
import {
  buildCanonicalUrl,
  CATALOG_PAGE_LIMIT,
  categoryBreadcrumb,
  childCategoriesWithProducts,
  fetchProductsPage,
  isValidSlug,
  sanitizeCursor,
  singleQueryParam,
} from "../../catalog";
import styles from "../../page.module.css";

export const dynamic = "force-dynamic";

type RouteParams = Promise<{ slug: string }>;
type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export async function generateMetadata({
  params,
}: {
  params: RouteParams;
}): Promise<Metadata> {
  const { slug } = await params;
  if (!isValidSlug(slug)) return { title: "Categoria" };
  const [incoming, channel, categories] = await Promise.all([
    headers(),
    getChannel(),
    getChannelCategories(),
  ]);
  const category = categories.find((c) => c.slug === slug);
  if (!category) return { title: "Categoria" };
  const canonical = buildCanonicalUrl(incoming, `/categoria/${encodeURIComponent(slug)}`);
  return {
    title: `${category.name} · ${channel.name}`,
    description: `Produtos de ${category.name} em ${channel.name}.`,
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

export default async function CategoriaPage({
  params,
  searchParams = Promise.resolve({}),
}: {
  params: RouteParams;
  searchParams?: SearchParams;
}) {
  const { slug } = await params;
  if (!isValidSlug(slug)) notFound();

  const [incoming, channel, categories, query] = await Promise.all([
    headers(),
    getChannel(),
    getChannelCategories(),
    searchParams,
  ]);
  const category = categories.find((c) => c.slug === slug);
  if (!category) notFound();

  const cursor = sanitizeCursor(singleQueryParam(query.cursor));
  const productsRes = await fetchProductsPage(incoming, {
    category: slug,
    cursor,
    limit: CATALOG_PAGE_LIMIT,
  });

  const breadcrumb = categoryBreadcrumb(categories, category);
  const subcategories = childCategoriesWithProducts(categories, category.id);
  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const products = productsRes.kind === "ok" ? productsRes.data.items : [];
  const nextCursor = productsRes.kind === "ok" ? productsRes.data.next_cursor : null;
  const basePath = `/categoria/${encodeURIComponent(slug)}`;

  return (
    <div className={styles.stack}>
      <header className={styles.hero}>
        <nav aria-label="Migalhas">
          <ol className={styles.breadcrumbList}>
            <li className={styles.breadcrumbItem}>
              <Link className={styles.breadcrumbLink} href="/">
                Início
              </Link>
              <span aria-hidden="true">/</span>
            </li>
            {breadcrumb.map((crumb, idx) => {
              const isLast = idx === breadcrumb.length - 1;
              return (
                <li key={crumb.id} className={styles.breadcrumbItem}>
                  {isLast ? (
                    <span aria-current="page">{crumb.name}</span>
                  ) : (
                    <>
                      <Link
                        className={styles.breadcrumbLink}
                        href={`/categoria/${encodeURIComponent(crumb.slug)}`}
                      >
                        {crumb.name}
                      </Link>
                      <span aria-hidden="true">/</span>
                    </>
                  )}
                </li>
              );
            })}
          </ol>
        </nav>

        <h1 className={styles.title}>{category.name}</h1>
        <p className={styles.orderNote}>Ordenado por mais recentes primeiro.</p>
      </header>

      {subcategories.length > 0 ? (
        <section className={styles.section} aria-labelledby="cat-subcategorias">
          <h2 id="cat-subcategorias" className={styles.sectionTitle}>
            Subcategorias
          </h2>
          <ul className={styles.categoryList}>
            {subcategories.map((sub) => (
              <li key={sub.id}>
                <Link
                  className={styles.categoryLink}
                  href={`/categoria/${encodeURIComponent(sub.slug)}`}
                >
                  {sub.name}
                </Link>
              </li>
            ))}
          </ul>
        </section>
      ) : null}

      <section className={styles.section} aria-labelledby="cat-produtos">
        <h2 id="cat-produtos" className={styles.sectionTitle}>
          Produtos
        </h2>

        {productsRes.kind !== "ok" ? (
          <EmptyState
            headingLevel="h3"
            title="Categoria temporariamente indisponível"
            description="Não foi possível carregar os produtos desta categoria neste momento."
            actionHref={basePath}
            actionLabel="Tentar de novo"
          />
        ) : products.length === 0 ? (
          <EmptyState
            headingLevel="h3"
            title="Sem produtos nesta categoria"
            description="Explore outras categorias disponíveis na montra."
            actionHref="/"
            actionLabel="Voltar ao início"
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
              <LoadMore href={buildCursorHref(basePath, query, nextCursor)} />
            ) : null}
          </>
        )}
      </section>
    </div>
  );
}
