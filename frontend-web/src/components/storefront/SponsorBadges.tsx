import { BADGE_KIND_LABEL, STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import { resolveMediaUrl } from "../../lib/storefront/media";
import type { Badge } from "../../lib/storefront/types";
import { SafeImg } from "./SafeImg";
import styles from "./SponsorBadges.module.css";

type SponsorBadgesProps = {
  badges: readonly Badge[];
  label?: string;
  compact?: boolean;
  cdnBase?: string;
};

/**
 * Selos de entidades patrocinadoras pela ordem exata recebida da API
 * (município → freguesia → associação). Sem `logo_key`: apenas texto.
 */
export function SponsorBadges({
  badges,
  label = STOREFRONT_STRINGS.badgesLabel,
  compact = false,
  cdnBase,
}: SponsorBadgesProps) {
  if (badges.length === 0) return null;
  const imgSize = compact ? 20 : 28;

  return (
    <ul
      aria-label={label}
      className={`${styles.list} ${compact ? styles.compact : ""}`}
    >
      {badges.map((badge) => {
        const logoSrc = resolveMediaUrl(badge.logo_key, cdnBase);
        const kindLabel = BADGE_KIND_LABEL[badge.kind];
        return (
          <li key={badge.slug} className={styles.item}>
            {logoSrc ? (
              <SafeImg
                src={logoSrc}
                alt={badge.name}
                width={imgSize}
                height={imgSize}
                className={styles.logo}
                loading="lazy"
              />
            ) : null}
            <span className={styles.text}>
              <span className={styles.name}>{badge.name}</span>
              <span className={styles.kind}>· {kindLabel}</span>
            </span>
          </li>
        );
      })}
    </ul>
  );
}
