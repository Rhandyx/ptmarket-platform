import type { ProductCard as ProductCardData } from "../../lib/storefront/types";
import { ProductCard } from "./ProductCard";
import styles from "./ProductGrid.module.css";

type ProductGridProps = {
  products: readonly ProductCardData[];
  currency?: string;
  cdnBase?: string;
  headingLevel?: "h2" | "h3" | "h4";
  priorityCount?: number;
};

export function ProductGrid({
  products,
  currency = "EUR",
  cdnBase,
  headingLevel = "h3",
  priorityCount = 2,
}: ProductGridProps) {
  return (
    <ul className={styles.grid}>
      {products.map((product, index) => (
        <li key={product.id} className={styles.item}>
          <ProductCard
            product={product}
            priority={index < priorityCount}
            currency={currency}
            cdnBase={cdnBase}
            headingLevel={headingLevel}
          />
        </li>
      ))}
    </ul>
  );
}
