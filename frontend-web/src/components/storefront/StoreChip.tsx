import Link from "next/link";
import { SHIPPING_SCOPE_LABEL, STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import type { StoreCard } from "../../lib/storefront/types";
import { SponsorBadges } from "./SponsorBadges";
import styles from "./StoreChip.module.css";

type StoreChipProps = {
  store: Pick<StoreCard, "name" | "slug" | "badges"> &
    Partial<Pick<StoreCard, "is_vacation_mode" | "shipping_scope">>;
  linked?: boolean;
  showBadges?: boolean;
  cdnBase?: string;
};

export function StoreChip({
  store,
  linked = true,
  showBadges = true,
  cdnBase,
}: StoreChipProps) {
  return (
    <div className={styles.root}>
      <div className={styles.row}>
        {linked ? (
          <Link className={styles.link} href={`/loja/${encodeURIComponent(store.slug)}`}>
            {store.name}
          </Link>
        ) : (
          <span className={styles.name}>{store.name}</span>
        )}
        {store.shipping_scope ? (
          <span className={styles.meta}>{SHIPPING_SCOPE_LABEL[store.shipping_scope]}</span>
        ) : null}
        {store.is_vacation_mode ? (
          <span className={styles.meta}>{STOREFRONT_STRINGS.vacationLabel}</span>
        ) : null}
      </div>
      {showBadges && store.badges.length > 0 ? (
        <SponsorBadges
          badges={store.badges}
          compact
          label={`Entidades que apoiam ${store.name}`}
          cdnBase={cdnBase}
        />
      ) : null}
    </div>
  );
}
