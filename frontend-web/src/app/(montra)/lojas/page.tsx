import type { Metadata } from "next";
import { headers } from "next/headers";
import {
  buildCursorHref,
  EmptyState,
  LoadMore,
  StoreChip,
} from "../../../components/storefront";
import { getChannel } from "../../../lib/storefront/channel";
import {
  buildCanonicalUrl,
  CATALOG_PAGE_LIMIT,
  fetchStoresPage,
  sanitizeCursor,
  singleQueryParam,
} from "../catalog";
import styles from "../page.module.css";

export const dynamic = "force-dynamic";

export async function generateMetadata(): Promise<Metadata> {
  const [incoming, channel] = await Promise.all([headers(), getChannel()]);
  const canonical = buildCanonicalUrl(incoming, "/lojas");
  return {
    title: `Lojas · ${channel.name}`,
    description: `Todas as lojas disponíveis em ${channel.name}.`,
    ...(canonical ? { alternates: { canonical } } : {}),
  };
}

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default async function LojasPage({
  searchParams = Promise.resolve({}),
}: {
  searchParams?: SearchParams;
}) {
  const [incoming, channel, params] = await Promise.all([
    headers(),
    getChannel(),
    searchParams,
  ]);
  const cursor = sanitizeCursor(singleQueryParam(params.cursor));
  const storesRes = await fetchStoresPage(incoming, {
    cursor,
    limit: CATALOG_PAGE_LIMIT,
  });
  const cdnBase = process.env.NEXT_PUBLIC_CDN_URL;
  const stores = storesRes.kind === "ok" ? storesRes.data.items : [];
  const nextCursor = storesRes.kind === "ok" ? storesRes.data.next_cursor : null;

  return (
    <div className={styles.stack}>
      <header className={styles.hero}>
        <p className={styles.eyebrow}>{channel.name}</p>
        <h1 className={styles.title}>Lojas</h1>
        <p className={styles.lead}>Comerciantes e produtores locais presentes neste canal.</p>
      </header>

      <section className={styles.section} aria-labelledby="lojas-lista">
        <h2 id="lojas-lista" className={styles.sectionTitle}>
          Diretório de lojas
        </h2>

        {storesRes.kind !== "ok" ? (
          <EmptyState
            headingLevel="h3"
            title="Lista de lojas indisponível"
            description="Não foi possível carregar as lojas neste momento."
            actionHref="/lojas"
            actionLabel="Tentar de novo"
          />
        ) : stores.length === 0 ? (
          <EmptyState
            headingLevel="h3"
            title="Ainda sem lojas ativas"
            description="Volte em breve para conhecer as lojas deste canal."
            actionHref="/"
            actionLabel="Voltar ao início"
          />
        ) : (
          <>
            <ul className={styles.storeGrid}>
              {stores.map((store) => (
                <li key={store.slug} className={styles.storeCard}>
                  <StoreChip store={store} linked showBadges cdnBase={cdnBase} />
                </li>
              ))}
            </ul>
            {nextCursor ? (
              <LoadMore href={buildCursorHref("/lojas", params, nextCursor)} />
            ) : null}
          </>
        )}
      </section>
    </div>
  );
}
