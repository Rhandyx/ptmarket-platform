import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import styles from "./Availability.module.css";

type AvailabilityProps = {
  inStock: boolean;
};

/** Estado simples sem contagens nem mensagens de urgência (DSA art. 25.º). */
export function Availability({ inStock }: AvailabilityProps) {
  return (
    <p className={`${styles.badge} ${inStock ? styles.inStock : styles.outOfStock}`}>
      <span className={styles.dot} aria-hidden="true" />
      <span>{inStock ? STOREFRONT_STRINGS.inStock : STOREFRONT_STRINGS.outOfStock}</span>
    </p>
  );
}
