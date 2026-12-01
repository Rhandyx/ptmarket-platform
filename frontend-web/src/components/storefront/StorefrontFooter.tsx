import Link from "next/link";
import type { ParsedLegalConfig } from "../../lib/storefront/config";
import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import styles from "./StorefrontFooter.module.css";

type StorefrontFooterProps = {
  channelName: string;
  legal: ParsedLegalConfig;
};

/**
 * Rodapé legal obrigatório (DL 74/2017, Lei 144/2015, DL 83/2018).
 * Termos e Privacidade ficam como referências inativas até textos finais do owner.
 */
export function StorefrontFooter({ channelName, legal }: StorefrontFooterProps) {
  const entityLabel = legal.entityName ?? channelName;

  return (
    <footer className={styles.footer}>
      <div className={styles.inner}>
        <div className={styles.meta}>
          <p className={styles.heading}>{STOREFRONT_STRINGS.footerLegalHeading}</p>
          <p className={styles.entity}>
            {entityLabel}
            {legal.nif ? ` · ${STOREFRONT_STRINGS.footerNifPrefix}${legal.nif}` : ""}
          </p>
          <p>{STOREFRONT_STRINGS.footerVatNote}</p>
          {legal.ralEntity ? (
            <p>
              {STOREFRONT_STRINGS.footerRalPrefix}
              {legal.ralEntity}
            </p>
          ) : null}
        </div>

        <ul className={styles.links}>
          {legal.livroReclamacoesUrl ? (
            <li>
              <a
                className={styles.link}
                href={legal.livroReclamacoesUrl}
                target="_blank"
                rel="noopener noreferrer"
              >
                {STOREFRONT_STRINGS.footerComplaintsBook}
              </a>
            </li>
          ) : null}
          {legal.accessibilityStatementUrl ? (
            <li>
              <Link className={styles.link} href={legal.accessibilityStatementUrl}>
                {STOREFRONT_STRINGS.footerAccessibility}
              </Link>
            </li>
          ) : null}
          <li>
            <span className={styles.inactive} aria-disabled="true">
              {STOREFRONT_STRINGS.footerTerms}
            </span>
          </li>
          <li>
            <span className={styles.inactive} aria-disabled="true">
              {STOREFRONT_STRINGS.footerPrivacy}
            </span>
          </li>
        </ul>
      </div>
    </footer>
  );
}
