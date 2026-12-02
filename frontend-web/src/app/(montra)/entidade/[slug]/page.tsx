import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound } from "next/navigation";
import {
  buildCursorHref,
  EmptyState,
  LoadMore,
  ProductGrid,
  SponsorBadges,
  StoreChip,
} from "../../../../components/storefront";
import { getChannel } from "../../../../lib/storefront/channel";
import { BADGE_KIND_LABEL } from "../../../../lib/storefront/strings";
import type { Badge, StoreCard } from "../../../../lib/storefront/types";
import {
  buildCanonicalUrl,
  fetchEntityStores,
  fetchProductsFiltered,
} from "../../produto/[id]/api";
import styles from "../../produto/[id]/ficha.module.css";
import { isValidSlug, singleQueryParam } from "../../produto/[id]/helpers";
import { FICHA_STRINGS as S } from "../../produto/[id]/strings";

export const dynamic = "force-dynamic";

type RouteParams = Promise<{ slug: string }>;
type SearchParams = Promise<Record<string, string | string[] | undefined>>;

function extractEntityBadge(stores: readonly StoreCard[], slug: string): Badge | null {
  for (const store of stores) {
    const found = store.badges.find((b) => b.slug === slug);
    if (found) return found;
  }
  return null;
}

export async function generateMetadata({
  params,
}: {
  params: RouteParams;
}): Promise<Metadata> {
  const { slug } = await params;
  if (!isValidSlug(slug)) return { title: "Entidade" };
  const [incoming, channel] = await Promise.all([headers(), getChannel()]);
  const storesRes = await fetchEntityStores(incoming, slug);
  if (storesRes.kind !== "ok" || storesRes.data.items.length === 0) {
    return { title: "Entidade" };
  }
  const badge = extractEntityBadge(storesRes.data.items, slug);
  if (!badge) return { title: "Entidade" };
  const canonical = buildCanonicalUrl(incoming, `/entidade/${encodeURIComponent(slug)}`);
  const kindLabel = badge ? (BADGE_KIND_LABEL[badge.kind] ?? "") : "";
  return {
    title: `${badge.name} · ${channel.name}`,
    description: `Lojas apoiadas por ${badge.name}${kindLabel ? ` (${kindLabel})` : ""} em ${channel.name}.`,
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

export default async function EntidadePage({
  params,
  searchParams = Promise.resolve({}),
}: {
  params: RouteParams;
  searchParams?: SearchParams;
}) {
  const { slug } = await params;
  if (!isValidSlug(slug)) notFound();

  const [incoming, channel, query] = await Promise.all([
    headers(),
    getChannel(),
    searchParams,
  ]);
  const storesCursor = singleQueryParam(query.lojas_cursor);
  const productsCursor = singleQueryParam(query.cursor);

  const [storesRes, productsRes] = await Promise.all([
    fetchEntityStores(incoming, slug, storesCursor),
    fetchProductsFiltered(incoming, { entity: slug, cursor: productsCursor }),
  ]);

  if (storesRes.kind === "ok" && storesRes.data.items.length === 0) {
    notFound();
  }
  const stores = storesRes.kind === "ok" ? storesRes.data.items : [];
  const badge = extractEntityBadge(stores, slug);
  if (!badge && storesRes.kind === "ok") {
    notFound();
  }

  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const products = productsRes.kind === "ok" ? productsRes.data.items : [];
  const nextProductsCursor = productsRes.kind === "ok" ? productsRes.data.next_cursor : null;
  const nextStoresCursor = storesRes.kind === "ok" ? storesRes.data.next_cursor : null;
  const basePath = `/entidade/${encodeURIComponent(slug)}`;

  const nextStoresHref = nextStoresCursor
    ? (() => {
        const sp = new URLSearchParams();
        if (productsCursor) sp.set("cursor", productsCursor);
        sp.set("lojas_cursor", nextStoresCursor);
        return `${basePath}?${sp.toString()}`;
      })()
    : null;

  return (
    <div className={styles.stack}>
      <nav aria-label={S.breadcrumbLabel}>
        <ol className={styles.breadcrumbList}>
          <li className={styles.breadcrumbItem}>
            <Link className={styles.breadcrumbLink} href="/">
              {S.home}
            </Link>
            <span aria-hidden="true">/</span>
          </li>
          <li className={styles.breadcrumbItem}>
            <Link className={styles.breadcrumbLink} href="/lojas">
              Lojas
            </Link>
            <span aria-hidden="true">/</span>
          </li>
          <li className={styles.breadcrumbItem}>
            <span aria-current="page">{badge ? badge.name : slug}</span>
          </li>
        </ol>
      </nav>

      <header className={styles.hero}>
        <p className={styles.eyebrow}>
          {(badge ? BADGE_KIND_LABEL[badge.kind] : "") || channel.name}
        </p>
        <h1 className={styles.title}>{badge ? badge.name : slug}</h1>
        {badge ? (
          <SponsorBadges badges={[badge]} label={badge.name} cdnBase={cdnBase} />
        ) : null}
      </header>

      <section className={styles.section} aria-labelledby="entidade-lojas">
        <h2 id="entidade-lojas" className={styles.sectionTitle}>
          {S.entitySupportedStores}
        </h2>

        {storesRes.kind !== "ok" ? (
          <EmptyState
            headingLevel="h3"
            title={S.unavailableTitle}
            description={S.unavailableDesc}
            actionHref={basePath}
            actionLabel="Tentar de novo"
          />
        ) : (
          <>
            <ul className={styles.storeGrid}>
              {stores.map((store) => (
                <li key={store.slug} className={styles.storeCard}>
                  <StoreChip store={store} linked showBadges cdnBase={cdnBase} />
                </li>
              ))}
            </ul>
            {nextStoresHref ? <LoadMore href={nextStoresHref} /> : null}
          </>
        )}
      </section>

      <section className={styles.section} aria-labelledby="entidade-produtos">
        <div className={styles.sectionHead}>
          <h2 id="entidade-produtos" className={styles.sectionTitle}>
            {S.entityProducts}
          </h2>
          <p className={styles.orderNote}>{S.orderNote}</p>
        </div>

        {productsRes.kind !== "ok" ? (
          <EmptyState
            headingLevel="h3"
            title={S.unavailableTitle}
            description={S.unavailableDesc}
            actionHref={basePath}
            actionLabel="Tentar de novo"
          />
        ) : products.length === 0 ? (
          <EmptyState
            headingLevel="h3"
            title={S.entityNoProductsTitle}
            description={S.entityNoProductsDesc}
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
            {nextProductsCursor ? (
              <LoadMore
                href={buildCursorHref(
                  basePath,
                  storesCursor ? { lojas_cursor: storesCursor } : {},
                  nextProductsCursor,
                )}
              />
            ) : null}
          </>
        )}
      </section>
    </div>
  );
}
