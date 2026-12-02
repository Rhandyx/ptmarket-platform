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
} from "../../../../components/storefront";
import { getChannel } from "../../../../lib/storefront/channel";
import { SHIPPING_SCOPE_LABEL } from "../../../../lib/storefront/strings";
import { buildCanonicalUrl, fetchProductsFiltered, fetchStoreProfile } from "../../produto/[id]/api";
import styles from "../../produto/[id]/ficha.module.css";
import {
  isValidSlug,
  parseBusinessHours,
  parseStoreAddress,
  safeMailtoHref,
  safeTelHref,
  singleQueryParam,
} from "../../produto/[id]/helpers";
import { FICHA_STRINGS as S } from "../../produto/[id]/strings";

export const dynamic = "force-dynamic";

type RouteParams = Promise<{ slug: string }>;
type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export async function generateMetadata({
  params,
}: {
  params: RouteParams;
}): Promise<Metadata> {
  const { slug } = await params;
  if (!isValidSlug(slug)) return { title: "Loja" };
  const [incoming, channel] = await Promise.all([headers(), getChannel()]);
  const store = await fetchStoreProfile(incoming, slug);
  const canonical = buildCanonicalUrl(incoming, `/loja/${encodeURIComponent(store.slug)}`);
  return {
    title: `${store.name} · ${channel.name}`,
    description: `Produtos e contacto legal de ${store.name} (${store.legal_name}).`,
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

export default async function LojaPage({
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
  const cursor = singleQueryParam(query.cursor);
  const [store, productsRes] = await Promise.all([
    fetchStoreProfile(incoming, slug),
    fetchProductsFiltered(incoming, { store: slug, cursor }),
  ]);

  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const addressText = parseStoreAddress(store.address);
  const hoursRows = parseBusinessHours(store.business_hours);
  const mailto = safeMailtoHref(store.email);
  const tel = safeTelHref(store.phone);

  const deliveryModes: string[] = [SHIPPING_SCOPE_LABEL[store.shipping_scope]];
  if (store.supports_national_shipping) deliveryModes.push(S.deliveryMethods.nationalShipping);
  if (store.supports_local_courier) deliveryModes.push(S.deliveryMethods.localCourier);
  if (store.supports_click_collect) deliveryModes.push(S.deliveryMethods.clickCollect);

  const products = productsRes.kind === "ok" ? productsRes.data.items : [];
  const nextCursor = productsRes.kind === "ok" ? productsRes.data.next_cursor : null;
  const basePath = `/loja/${encodeURIComponent(store.slug)}`;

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
            <span aria-current="page">{store.name}</span>
          </li>
        </ol>
      </nav>

      <header className={styles.hero}>
        <p className={styles.eyebrow}>{channel.name}</p>
        <h1 className={styles.title}>{store.name}</h1>
        {store.badges.length > 0 ? (
          <SponsorBadges
            badges={store.badges}
            label={`Entidades que apoiam ${store.name}`}
            cdnBase={cdnBase}
          />
        ) : null}

        {store.is_vacation_mode ? (
          <div className={styles.vacationBanner} role="status">
            <p className={styles.vacationTitle}>{S.vacationHeading}</p>
            <p>{store.vacation_message?.trim() || S.vacationFallback}</p>
          </div>
        ) : null}
      </header>

      <div className={styles.infoGrid}>
        <section id="contacto-loja" className={styles.infoPanel} aria-labelledby="loja-legal">
          <h2 id="loja-legal" className={styles.sectionTitle}>
            {S.legalHeading}
          </h2>
          <dl className={styles.dl}>
            <div className={styles.dlRow}>
              <dt>{S.legalNameLabel}</dt>
              <dd>{store.legal_name}</dd>
            </div>
            <div className={styles.dlRow}>
              <dt>{S.nifLabel}</dt>
              <dd>{store.nif}</dd>
            </div>
            <div className={styles.dlRow}>
              <dt>{S.addressLabel}</dt>
              <dd>{addressText ?? S.addressUnavailable}</dd>
            </div>
            <div className={styles.dlRow}>
              <dt>{S.emailLabel}</dt>
              <dd>
                {mailto ? (
                  <a className={styles.legalLink} href={mailto}>
                    {store.email}
                  </a>
                ) : (
                  store.email
                )}
              </dd>
            </div>
            <div className={styles.dlRow}>
              <dt>{S.phoneLabel}</dt>
              <dd>
                {tel && store.phone ? (
                  <a className={styles.legalLink} href={tel}>
                    {store.phone}
                  </a>
                ) : (
                  store.phone ?? S.phoneUnavailable
                )}
              </dd>
            </div>
          </dl>
          {store.vat_exempt_art53 ? (
            <p className={styles.orderNote}>{S.vatExemptSeller}</p>
          ) : null}
        </section>

        <section className={styles.infoPanel} aria-labelledby="loja-entrega">
          <h2 id="loja-entrega" className={styles.sectionTitle}>
            {S.deliveryHeading}
          </h2>
          <ul className={styles.plainList}>
            {deliveryModes.map((mode) => (
              <li key={mode}>{mode}</li>
            ))}
          </ul>

          {hoursRows.length > 0 ? (
            <>
              <h3 className={styles.sectionTitle}>{S.hoursHeading}</h3>
              <dl className={styles.dl}>
                {hoursRows.map((row) => (
                  <div key={row.label} className={styles.dlRow}>
                    <dt>{row.label}</dt>
                    <dd>{row.value}</dd>
                  </div>
                ))}
              </dl>
            </>
          ) : null}
        </section>
      </div>

      <section className={styles.section} aria-labelledby="loja-produtos">
        <div className={styles.sectionHead}>
          <h2 id="loja-produtos" className={styles.sectionTitle}>
            {S.storeProductsHeading}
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
            title={S.storeNoProductsTitle}
            description={S.storeNoProductsDesc}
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
