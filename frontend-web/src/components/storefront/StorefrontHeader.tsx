import Link from "next/link";
import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import type { Category } from "../../lib/storefront/types";
import { CategoryNavDrawer } from "./CategoryNavDrawer";
import { SafeImg } from "./SafeImg";
import styles from "./StorefrontHeader.module.css";

type StorefrontHeaderProps = {
  channelName: string;
  logoUrl?: string | null;
  categories: readonly Category[];
  showSkipLink?: boolean;
  contentId?: string;
  navLabel?: string;
  searchLabel?: string;
  searchId?: string;
  initialQuery?: string;
};

export function StorefrontHeader({
  channelName,
  logoUrl = null,
  categories,
  showSkipLink = false,
  contentId = "montra-conteudo",
  navLabel = STOREFRONT_STRINGS.navCategoriesLabel,
  searchLabel = STOREFRONT_STRINGS.searchLabel,
  searchId = "montra-pesquisa",
  initialQuery = "",
}: StorefrontHeaderProps) {
  const visibleCategories = categories.some((c) => c.has_products)
    ? categories.filter((c) => c.has_products)
    : categories;

  return (
    <header className={styles.header}>
      {showSkipLink ? (
        <a className="skip-link" href={`#${contentId}`}>
          {STOREFRONT_STRINGS.skipToContent}
        </a>
      ) : null}

      <div className={styles.inner}>
        <div className={styles.topRow}>
          <Link className={styles.brand} href="/">
            {logoUrl ? (
              <SafeImg
                src={logoUrl}
                alt=""
                width={36}
                height={36}
                loading="eager"
                className={styles.brandLogo}
              />
            ) : null}
            <span>{channelName}</span>
          </Link>

          <div className={styles.controls}>
            <form
              className={styles.searchForm}
              role="search"
              method="get"
              action="/pesquisa"
              aria-label={searchLabel}
            >
              <label className={styles.srOnly} htmlFor={searchId}>
                {searchLabel}
              </label>
              <input
                id={searchId}
                name="q"
                type="search"
                defaultValue={initialQuery}
                placeholder={STOREFRONT_STRINGS.searchPlaceholder}
                className={styles.searchInput}
                maxLength={200}
              />
              <button type="submit" className={styles.searchButton}>
                {STOREFRONT_STRINGS.searchSubmit}
              </button>
            </form>

            {visibleCategories.length > 0 ? (
              <div className={styles.mobileNav}>
                <CategoryNavDrawer categories={visibleCategories} />
              </div>
            ) : null}
          </div>
        </div>

        {visibleCategories.length > 0 ? (
          <>
            <noscript>
              <ul className={styles.noscriptList}>
                {visibleCategories.map((category) => (
                  <li key={category.id}>
                    <Link
                      className={styles.navLink}
                      href={`/categoria/${encodeURIComponent(category.slug)}`}
                    >
                      {category.name}
                    </Link>
                  </li>
                ))}
              </ul>
            </noscript>

            <nav aria-label={navLabel} className={styles.desktopNav}>
              <ul className={styles.navList}>
                {visibleCategories.map((category) => (
                  <li key={category.id}>
                    <Link
                      className={styles.navLink}
                      href={`/categoria/${encodeURIComponent(category.slug)}`}
                    >
                      {category.name}
                    </Link>
                  </li>
                ))}
              </ul>
            </nav>
          </>
        ) : null}
      </div>
    </header>
  );
}
