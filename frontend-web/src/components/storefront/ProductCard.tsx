import Link from "next/link";
import type { ProductCard as ProductCardData } from "../../lib/storefront/types";
import { Availability } from "./Availability";
import { Price } from "./Price";
import { ProductImage } from "./ProductImage";
import { StoreChip } from "./StoreChip";
import styles from "./ProductCard.module.css";

type ProductCardProps = {
  product: ProductCardData;
  priority?: boolean;
  currency?: string;
  cdnBase?: string;
  headingLevel?: "h2" | "h3" | "h4";
};

/**
 * Cartão de produto editorial: um `<article>` com uma única ligação principal
 * (`/produto/<uuid>`), sem contadores nem urgências artificiais.
 */
export function ProductCard({
  product,
  priority = false,
  currency = "EUR",
  cdnBase,
  headingLevel = "h3",
}: ProductCardProps) {
  const Heading = headingLevel;
  const href = `/produto/${encodeURIComponent(product.id)}`;

  return (
    <article className={styles.card}>
      <ProductImage
        src={product.image?.card}
        alt={product.title}
        fallbackLabel={product.title}
        priority={priority}
        decorative
        cdnBase={cdnBase}
      />

      <div className={styles.body}>
        <Heading className={styles.title}>
          <Link className={styles.link} href={href}>
            {product.title}
          </Link>
        </Heading>

        <StoreChip store={product.store} linked={false} cdnBase={cdnBase} />

        <div className={styles.footer}>
          <Price
            priceCents={product.price_from_cents}
            variantsCount={product.variants_count}
            previousLowestCents={product.previous_lowest_cents}
            vatExemptArt53={product.vat_exempt_art53}
            currency={currency}
          />
          <Availability inStock={product.in_stock} />
        </div>
      </div>
    </article>
  );
}
