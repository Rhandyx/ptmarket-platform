import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound, redirect } from "next/navigation";
import { LogoutForm } from "../LogoutForm";
import { loadStaff } from "../session";
import {
  fetchEntitySponsorships,
  fetchHistorySponsorships,
  fetchMySponsors,
  type EntitySponsorshipPage,
  type SponsorApiResult,
} from "./api";
import styles from "./patrocinios.module.css";
import { SponsorshipsWorkspace } from "./SponsorshipsWorkspace";
import { PATROCINIOS_STRINGS as S } from "./strings";
import {
  buildPatrociniosHref,
  entityKindLabel,
  parseDoneNotice,
  parseHistoryStatus,
  parseTab,
  singleParam,
  type HistoryStatus,
  type TabKey,
} from "./validation";

export const metadata: Metadata = { title: S.title };

const PAGE_LIMIT = 25;

function ServiceUnavailable({ retryHref }: { retryHref: string }) {
  return (
    <section className={styles.page} aria-labelledby="patrocinios-indisponivel">
      <p className={styles.eyebrow}>{S.eyebrow}</p>
      <h1 id="patrocinios-indisponivel" className={styles.title}>
        {S.title}
      </h1>
      <p className={styles.lead}>{S.errors.unavailable}</p>
      <p className={styles.header}>
        <Link className={styles.backLink} href={retryHref}>
          Tentar de novo
        </Link>
      </p>
    </section>
  );
}

function ForbiddenView({ fullName }: { fullName: string }) {
  return (
    <>
      <Topbar fullName={fullName} />
      <section className={styles.page} aria-labelledby="patrocinios-sem-permissao">
        <p className={styles.eyebrow}>{S.eyebrow}</p>
        <h1 id="patrocinios-sem-permissao" className={styles.title}>
          {S.forbiddenTitle}
        </h1>
        <p className={styles.lead}>{S.forbiddenBody}</p>
        <p className={styles.header}>
          <Link className={styles.backLink} href="/painel">
            {S.backToPanel}
          </Link>
        </p>
      </section>
    </>
  );
}

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default async function PatrociniosPage({
  searchParams = Promise.resolve({}),
}: {
  searchParams?: SearchParams;
}) {
  const session = await loadStaff({ requireMfa: true });
  if (session.kind === "unavailable") {
    return <ServiceUnavailable retryHref="/painel/patrocinios" />;
  }

  const incoming = await headers();
  const mineResult = await fetchMySponsors({ incoming });
  if (!mineResult.ok) {
    if (mineResult.kind === "unauthorized") redirect("/painel/entrar");
    if (mineResult.kind === "mfa_required") redirect("/painel/2fa");
    if (mineResult.kind === "forbidden") {
      return <ForbiddenView fullName={session.me.full_name} />;
    }
    return <ServiceUnavailable retryHref="/painel/patrocinios" />;
  }

  const params = await searchParams;
  const requestedEntity = singleParam(params.entidade);
  const tab: TabKey = parseTab(params.aba);
  const historyStatus: HistoryStatus = parseHistoryStatus(params.estado);
  const cursor = singleParam(params.cursor);
  const doneNotice = parseDoneNotice(params.feito);
  const entities = mineResult.value;

  if (entities.length === 0) {
    if (requestedEntity !== null) notFound();
    return (
      <>
        <Topbar fullName={session.me.full_name} />
        <section className={styles.page} aria-labelledby="patrocinios-titulo">
          <header className={styles.header}>
            <p className={styles.eyebrow}>{S.eyebrow}</p>
            <h1 id="patrocinios-titulo" className={styles.title}>
              {S.title}
            </h1>
          </header>
          <div className={styles.emptyBox}>
            <h2 className={styles.emptyTitle}>{S.noEntitiesTitle}</h2>
            <p className={styles.emptyBody}>{S.noEntitiesBody}</p>
          </div>
        </section>
      </>
    );
  }

  const selectedEntity =
    requestedEntity !== null
      ? entities.find((e) => e.id === requestedEntity)
      : entities[0];

  if (!selectedEntity) {
    notFound();
  }

  let pageResult: SponsorApiResult<EntitySponsorshipPage>;
  if (tab === "pendentes") {
    pageResult = await fetchEntitySponsorships(
      { incoming },
      { entityId: selectedEntity.id, status: "pending", cursor, limit: PAGE_LIMIT },
    );
  } else if (tab === "ativos") {
    pageResult = await fetchEntitySponsorships(
      { incoming },
      { entityId: selectedEntity.id, status: "active", cursor, limit: PAGE_LIMIT },
    );
  } else {
    pageResult = await fetchHistorySponsorships(
      { incoming },
      { entityId: selectedEntity.id, historyStatus, cursor, limit: PAGE_LIMIT },
    );
  }

  if (!pageResult.ok) {
    if (pageResult.kind === "unauthorized") redirect("/painel/entrar");
    if (pageResult.kind === "mfa_required") redirect("/painel/2fa");
    if (pageResult.kind === "forbidden") {
      return <ForbiddenView fullName={session.me.full_name} />;
    }
    if (pageResult.kind === "not_found") notFound();
    if (pageResult.kind === "bad_request") {
      return (
        <ServiceUnavailable
          retryHref={buildPatrociniosHref({
            entityId: selectedEntity.id,
            tab,
            historyStatus,
          })}
        />
      );
    }
    return (
      <ServiceUnavailable
        retryHref={buildPatrociniosHref({
          entityId: selectedEntity.id,
          tab,
          historyStatus,
        })}
      />
    );
  }

  const page = pageResult.value;
  const tabKeys: readonly TabKey[] = ["pendentes", "ativos", "historico"];
  const historyFilterKeys: readonly HistoryStatus[] = [
    "all",
    "rejected",
    "revoked",
    "expired",
  ];

  return (
    <>
      <Topbar fullName={session.me.full_name} />
      <section className={styles.page} aria-labelledby="patrocinios-titulo">
        <header className={styles.header}>
          <p className={styles.eyebrow}>{S.eyebrow}</p>
          <h1 id="patrocinios-titulo" className={styles.title}>
            {S.title}
          </h1>
          <p className={styles.lead}>{S.lead}</p>
          {entities.length === 1 ? (
            <p className={styles.entityHeading}>
              {selectedEntity.name} · {entityKindLabel(selectedEntity.kind)}
            </p>
          ) : null}
        </header>

        {entities.length >= 2 ? (
          <nav className={styles.selectorGroup} aria-label={S.entitySelectorLabel}>
            <p className={styles.selectorLabel}>{S.entitySelectorLabel}</p>
            <ul className={styles.pillList}>
              {entities.map((entity) => {
                const active = entity.id === selectedEntity.id;
                return (
                  <li key={entity.id}>
                    <Link
                      className={`${styles.pill} ${active ? styles.pillActive : ""}`}
                      href={buildPatrociniosHref({
                        entityId: entity.id,
                        tab,
                        historyStatus,
                      })}
                      aria-current={active ? "page" : undefined}
                    >
                      <span className={styles.pillName}>{entity.name}</span>
                      <span className={styles.pillKind}>{entityKindLabel(entity.kind)}</span>
                    </Link>
                  </li>
                );
              })}
            </ul>
          </nav>
        ) : null}

        <nav className={styles.tabsNav} aria-label={S.tabsLabel}>
          <ul className={styles.tabList}>
            {tabKeys.map((key) => {
              const active = key === tab;
              return (
                <li key={key}>
                  <Link
                    className={`${styles.tabLink} ${active ? styles.tabActive : ""}`}
                    href={buildPatrociniosHref({
                      entityId: selectedEntity.id,
                      tab: key,
                    })}
                    aria-current={active ? "page" : undefined}
                  >
                    {S.tabs[key]}
                  </Link>
                </li>
              );
            })}
          </ul>

          {tab === "historico" ? (
            <div className={styles.subFilters} role="group" aria-label={S.historyFilterLabel}>
              {historyFilterKeys.map((statusKey) => {
                const active = statusKey === historyStatus;
                return (
                  <Link
                    key={statusKey}
                    className={`${styles.subFilterLink} ${active ? styles.subFilterActive : ""}`}
                    href={buildPatrociniosHref({
                      entityId: selectedEntity.id,
                      tab: "historico",
                      historyStatus: statusKey,
                    })}
                    aria-current={active ? "page" : undefined}
                  >
                    {S.historyFilters[statusKey]}
                  </Link>
                );
              })}
            </div>
          ) : null}
        </nav>

        {doneNotice ? (
          <p role="status" className={styles.notice}>
            {S.success[doneNotice]}
          </p>
        ) : null}

        <SponsorshipsWorkspace
          entityId={selectedEntity.id}
          entityName={selectedEntity.name}
          items={page.items}
          tab={tab}
          historyStatus={historyStatus}
        />

        {page.next_cursor ? (
          <div className={styles.loadMoreWrap}>
            <Link
              className={styles.loadMoreLink}
              href={buildPatrociniosHref({
                entityId: selectedEntity.id,
                tab,
                historyStatus,
                cursor: page.next_cursor,
              })}
            >
              {S.loadMore}
            </Link>
          </div>
        ) : null}
      </section>
    </>
  );
}

function Topbar({ fullName }: { fullName: string }) {
  return (
    <header className={styles.topbar}>
      <div className={styles.topbarNav}>
        <Link className={styles.backLink} href="/painel">
          {S.backToPanel}
        </Link>
        <p className={styles.context}>{S.title}</p>
      </div>
      <div className={styles.who}>
        <span>Sessão de {fullName}</span>
        <LogoutForm />
      </div>
    </header>
  );
}
