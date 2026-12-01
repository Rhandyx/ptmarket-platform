import { formatCents } from "../../lib/format/money";
import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import styles from "./Price.module.css";

type PriceProps = {
  priceCents: number;
  variantsCount?: number;
  previousLowestCents?: number | null;
  vatExemptArt53?: boolean;
  currency?: string;
  showVatNote?: boolean;
  size?: "card" | "detail";
};

/**
 * Apresentação legal de preço (Omnibus DL 70/2007 art. 5.º e Art. 53.º CIVA).
 * Nunca calcula percentagens nem apresenta etiquetas de urgência/promoção.
 */
export function Price({
  priceCents,
  variantsCount = 1,
  previousLowestCents = null,
  vatExemptArt53 = false,
  currency = "EUR",
  showVatNote = true,
  size = "card",
}: PriceProps) {
  const formattedCurrent = formatCents(priceCents, currency);
  const hasFromPrefix = variantsCount > 1;
  const hasOmnibus =
    previousLowestCents != null &&
    Number.isSafeInteger(previousLowestCents) &&
    previousLowestCents > priceCents;
  const formattedPrevious = hasOmnibus ? formatCents(previousLowestCents, currency) : null;

  const srSummary = [
    `Preço atual ${hasFromPrefix ? `${STOREFRONT_STRINGS.fromPricePrefix}${formattedCurrent}` : formattedCurrent}.`,
    formattedPrevious ? `${STOREFRONT_STRINGS.omnibusPrefix}${formattedPrevious}.` : null,
  ]
    .filter(Boolean)
    .join(" ");

  const vatNote = vatExemptArt53
    ? STOREFRONT_STRINGS.vatExemptArt53
    : STOREFRONT_STRINGS.vatIncluded;

  return (
    <div className={`${styles.root} ${size === "detail" ? styles.detail : ""}`}>
      <p className={styles.row}>
        <span aria-hidden="true" className={styles.current}>
          {hasFromPrefix ? (
            <>
              <span className={styles.prefix}>{STOREFRONT_STRINGS.fromPricePrefix}</span>
              {formattedCurrent}
            </>
          ) : (
            formattedCurrent
          )}
        </span>
        <span className={styles.srOnly}>{srSummary}</span>
      </p>

      {formattedPrevious ? (
        <p className={styles.omnibus} aria-hidden="true">
          {STOREFRONT_STRINGS.omnibusPrefix}
          <del className={styles.del}>{formattedPrevious}</del>
        </p>
      ) : null}

      {showVatNote ? <p className={styles.vat}>{vatNote}</p> : null}
    </div>
  );
}
