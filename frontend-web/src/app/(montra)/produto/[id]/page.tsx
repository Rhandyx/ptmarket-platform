import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound } from "next/navigation";
import {
  Availability,
  Price,
  ProductImage,
  StoreChip,
} from "../../../../components/storefront";
import {
  buildBreadcrumbJsonLd,
  buildProductJsonLd,
  JsonLd,
} from "../../../../components/storefront/JsonLd";
import { formatCents } from "../../../../lib/format/money";
import { getChannel } from "../../../../lib/storefront/channel";
import { resolveMediaUrl } from "../../../../lib/storefront/media";
import { buildCanonicalUrl, fetchProduct } from "./api";
import styles from "./ficha.module.css";
import {
  formatVariantLabel,
  isUuid,
  parseSafeAttributes,
  singleQueryParam,
  splitPlainTextParagraphs,
} from "./helpers";
import { FICHA_STRINGS as S } from "./strings";

export const dynamic = "force-dynamic";

type RouteParams = Promise<{ id: string }>;
type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export async function generateMetadata({
  params,
}: {
  params: RouteParams;
}): Promise<Metadata> {
  const { id } = await params;
  if (!isUuid(id)) return { title: "Produto" };
  const [incoming, channel] = await Promise.all([headers(), getChannel()]);
  const product = await fetchProduct(incoming, id);
  const canonical = buildCanonicalUrl(incoming, `/produto/${encodeURIComponent(product.id)}`);
  const plainDesc = splitPlainTextParagraphs(product.description)[0]?.slice(0, 160);
  return {
    title: `${product.title} · ${channel.name}`,
    ...(plainDesc ? { description: plainDesc } : {}),
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

export default async function ProdutoPage({
  params,
  searchParams = Promise.resolve({}),
}: {
  params: RouteParams;
  searchParams?: SearchParams;
}) {
  const { id } = await params;
  if (!isUuid(id)) notFound();

  const [incoming, channel, query] = await Promise.all([
    headers(),
    getChannel(),
    searchParams,
  ]);
  const product = await fetchProduct(incoming, id);

  const requestedVariant = singleQueryParam(query.v);
  const selectedVariant =
    (requestedVariant
      ? product.variants.find((v) => v.id === requestedVariant)
      : undefined) ??
    product.variants[0] ??
    null;

  const currentPriceCents = selectedVariant ? selectedVariant.price_cents : product.price_from_cents;
  const previousLowestCents = selectedVariant
    ? (selectedVariant.previous_lowest_cents ?? null)
    : (product.previous_lowest_cents ?? null);
  const inStock = selectedVariant ? selectedVariant.in_stock : product.in_stock;

  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const nonce = incoming.get("x-nonce");
  const canonical = buildCanonicalUrl(incoming, `/produto/${encodeURIComponent(product.id)}`);
  const storeHref = `/loja/${encodeURIComponent(product.store.slug)}`;

  const resolvedImages = product.images
    .map((img) => resolveMediaUrl(img.full, cdnBase))
    .filter((u): u is string => Boolean(u));

  const productJsonLd = buildProductJsonLd({
    name: product.title,
    description: splitPlainTextParagraphs(product.description).join(" ") || product.title,
    images: resolvedImages,
    priceCents: currentPriceCents,
    currency: channel.currency,
    inStock,
    ean: selectedVariant?.ean ?? null,
    url: canonical,
    sellerName: product.store.name,
  });

  const breadcrumbJsonLd = buildBreadcrumbJsonLd([
    { name: S.home, url: buildCanonicalUrl(incoming, "/") },
    ...product.breadcrumb.map((cat) => ({
      name: cat.name,
      url: buildCanonicalUrl(incoming, `/categoria/${encodeURIComponent(cat.slug)}`),
    })),
    { name: product.title, url: canonical },
  ]);

  const descriptionParagraphs = splitPlainTextParagraphs(product.description);
  const attributes = [
    ...parseSafeAttributes(product.attributes),
    ...parseSafeAttributes(selectedVariant?.attributes),
  ];
  const mainImageSrc = product.images[0]?.full ?? product.image?.card ?? null;
  const extraImages = product.images.slice(1);

  return (
    <div className={styles.stack}>
      <JsonLd data={productJsonLd} nonce={nonce} />
      <JsonLd data={breadcrumbJsonLd} nonce={nonce} />

      <nav aria-label={S.breadcrumbLabel}>
        <ol className={styles.breadcrumbList}>
          <li className={styles.breadcrumbItem}>
            <Link className={styles.breadcrumbLink} href="/">
              {S.home}
            </Link>
            <span aria-hidden="true">/</span>
          </li>
          {product.breadcrumb.map((cat) => (
            <li key={cat.slug} className={styles.breadcrumbItem}>
              <Link
                className={styles.breadcrumbLink}
                href={`/categoria/${encodeURIComponent(cat.slug)}`}
              >
                {cat.name}
              </Link>
              <span aria-hidden="true">/</span>
            </li>
          ))}
          <li className={styles.breadcrumbItem}>
            <span aria-current="page">{product.title}</span>
          </li>
        </ol>
      </nav>

      <div className={styles.productLayout}>
        <div className={styles.gallery}>
          <ProductImage
            src={mainImageSrc}
            alt={product.title}
            fallbackLabel={product.title}
            width={800}
            height={1000}
            priority
            cdnBase={cdnBase}
          />
          {extraImages.length > 0 ? (
            <ul className={styles.thumbGrid}>
              {extraImages.map((img, idx) => (
                <li key={`${img.card}-${idx}`}>
                  <ProductImage
                    src={img.card}
                    alt={`${product.title} — imagem ${idx + 2}`}
                    fallbackLabel={product.title}
                    width={400}
                    height={500}
                    priority={false}
                    cdnBase={cdnBase}
                  />
                </li>
              ))}
            </ul>
          ) : null}
        </div>

        <div className={styles.summary}>
          <h1 className={styles.title}>{product.title}</h1>

          <div className={styles.priceBox}>
            <Price
              priceCents={currentPriceCents}
              variantsCount={selectedVariant ? 1 : product.variants_count}
              previousLowestCents={previousLowestCents}
              vatExemptArt53={product.vat_exempt_art53}
              currency={channel.currency}
              size="detail"
            />
            <Availability inStock={inStock} />
          </div>

          {product.variants.length > 1 ? (
            <form
              className={styles.variantForm}
              method="get"
              action={`/produto/${encodeURIComponent(product.id)}`}
            >
              <fieldset className={styles.variantFieldset}>
                <legend className={styles.variantLegend}>{S.chooseVariant}</legend>
                {product.variants.map((variant, idx) => (
                  <label key={variant.id} className={styles.variantOption}>
                    <input
                      className={styles.variantRadio}
                      type="radio"
                      name="v"
                      value={variant.id}
                      defaultChecked={variant.id === selectedVariant?.id}
                    />
                    <span>
                      {formatVariantLabel(variant, idx, S.variantOptionPrefix)} —{" "}
                      {formatCents(variant.price_cents, channel.currency)}
                    </span>
                  </label>
                ))}
              </fieldset>
              <button className={styles.variantSubmit} type="submit">
                {S.applyVariant}
              </button>
            </form>
          ) : null}

          <div className={styles.noticeBox}>
            <p>{S.checkoutSoon}</p>
            <Link className={styles.contactLink} href={`${storeHref}#contacto-loja`}>
              {S.contactStore}
            </Link>
          </div>

          {product.is_perishable ? (
            <p className={styles.orderNote}>{S.perishableNote}</p>
          ) : null}

          <section className={styles.sellerCard} aria-labelledby="produto-vendedor">
            <h2 id="produto-vendedor" className={styles.sectionTitle}>
              {S.soldByHeading}
            </h2>
            <StoreChip store={product.store} linked showBadges cdnBase={cdnBase} />
          </section>
        </div>
      </div>

      {descriptionParagraphs.length > 0 ? (
        <section className={styles.section} aria-labelledby="produto-descricao">
          <h2 id="produto-descricao" className={styles.sectionTitle}>
            {S.descriptionHeading}
          </h2>
          <div className={styles.prose}>
            {descriptionParagraphs.map((paragraph, idx) => (
              <p key={idx}>{paragraph}</p>
            ))}
          </div>
        </section>
      ) : null}

      {attributes.length > 0 ? (
        <section className={styles.section} aria-labelledby="produto-atributos">
          <h2 id="produto-atributos" className={styles.sectionTitle}>
            {S.attributesHeading}
          </h2>
          <dl className={styles.dl}>
            {attributes.map((attr, idx) => (
              <div key={`${attr.key}-${idx}`} className={styles.dlRow}>
                <dt>{attr.key}</dt>
                <dd>{attr.value}</dd>
              </div>
            ))}
          </dl>
        </section>
      ) : null}
    </div>
  );
}
