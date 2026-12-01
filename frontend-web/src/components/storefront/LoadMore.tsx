import Link from "next/link";
import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import styles from "./LoadMore.module.css";

type LoadMoreProps = {
  href: string;
  label?: string;
};

/** Constrói uma ligação `?cursor=` preservando os parâmetros existentes (funciona sem JS). */
export function buildCursorHref(
  pathname: string,
  currentParams: Record<string, string | string[] | undefined>,
  nextCursor: string,
): string {
  const sp = new URLSearchParams();
  for (const [key, value] of Object.entries(currentParams)) {
    if (key === "cursor" || value === undefined) continue;
    if (Array.isArray(value)) {
      for (const item of value) sp.append(key, item);
    } else {
      sp.set(key, value);
    }
  }
  sp.set("cursor", nextCursor);
  return `${pathname}?${sp.toString()}`;
}

export function LoadMore({ href, label = STOREFRONT_STRINGS.loadMore }: LoadMoreProps) {
  return (
    <div className={styles.wrap}>
      <Link className={styles.link} href={href}>
        {label}
      </Link>
    </div>
  );
}
