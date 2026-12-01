import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound, redirect } from "next/navigation";
import { LogoutForm } from "../../LogoutForm";
import { loadStaff } from "../../session";
import { fetchEntitySponsorships, fetchMySponsors, type EntitySponsorshipItem } from "../api";
import { DecidirForm } from "../DecidirForm";
import styles from "../patrocinios.module.css";
import { PATROCINIOS_STRINGS as S } from "../strings";
import {
  buildPatrociniosHref,
  entityKindLabel,
  isUuid,
  parseDecisionAction,
  parseHistoryStatus,
  parseTab,
  singleParam,
  type DecisionAction,
} from "../validation";

export const metadata: Metadata = { title: S.modals.confirmPageEyebrow };

function titleForAction(action: DecisionAction): string {
  switch (action) {
    case "aprovar":
      return S.modals.approveTitle;
    case "rejeitar":
      return S.modals.rejectTitle;
    case "revogar":
      return S.modals.revokeTitle;
  }
}

async function findSponsorshipItem(
  incoming: Headers,
  entityId: string,
  sponsorshipId: string,
  expectedStatus: "pending" | "active",
): Promise<
  | { kind: "ok"; item: EntitySponsorshipItem }
  | { kind: "unauthorized" | "mfa_required" | "forbidden" | "not_found" | "unavailable" }
> {
  let cursor: string | null = null;
  for (let i = 0; i < 5; i += 1) {
    const res = await fetchEntitySponsorships(
      { incoming },
      { entityId, status: expectedStatus, cursor, limit: 100 },
    );
    if (!res.ok) {
      if (res.kind === "unauthorized") return { kind: "unauthorized" };
      if (res.kind === "mfa_required") return { kind: "mfa_required" };
      if (res.kind === "forbidden") return { kind: "forbidden" };
      if (res.kind === "not_found" || res.kind === "bad_request") return { kind: "not_found" };
      return { kind: "unavailable" };
    }
    const found = res.value.items.find((item) => item.id === sponsorshipId);
    if (found) return { kind: "ok", item: found };
    if (!res.value.next_cursor) break;
    cursor = res.value.next_cursor;
  }
  return { kind: "not_found" };
}

function ForbiddenDecidir({ fullName }: { fullName: string }) {
  return (
    <>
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
      <section className={styles.page} aria-labelledby="decidir-sem-permissao">
        <p className={styles.eyebrow}>{S.eyebrow}</p>
        <h1 id="decidir-sem-permissao" className={styles.title}>
          {S.forbiddenTitle}
        </h1>
        <p className={styles.lead}>{S.forbiddenBody}</p>
      </section>
    </>
  );
}

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default async function DecidirPage({
  searchParams = Promise.resolve({}),
}: {
  searchParams?: SearchParams;
}) {
  const session = await loadStaff({ requireMfa: true });
  if (session.kind === "unavailable") {
    return (
      <section className={styles.page} aria-labelledby="decidir-indisponivel">
        <p className={styles.eyebrow}>{S.eyebrow}</p>
        <h1 id="decidir-indisponivel" className={styles.title}>
          {S.errors.unavailable}
        </h1>
        <p className={styles.lead}>
          <Link className={styles.backLink} href="/painel/patrocinios">
            {S.modals.backToList}
          </Link>
        </p>
      </section>
    );
  }

  const params = await searchParams;
  const entityId = singleParam(params.entidade) ?? "";
  const sponsorshipId = singleParam(params.id) ?? "";
  const action = parseDecisionAction(params.acao);
  const tab = parseTab(params.aba);
  const historyStatus = parseHistoryStatus(params.estado);

  if (!action || !isUuid(entityId) || !isUuid(sponsorshipId)) {
    notFound();
  }

  const incoming = await headers();
  const mineResult = await fetchMySponsors({ incoming });
  if (!mineResult.ok) {
    if (mineResult.kind === "unauthorized") redirect("/painel/entrar");
    if (mineResult.kind === "mfa_required") redirect("/painel/2fa");
    if (mineResult.kind === "forbidden") {
      return <ForbiddenDecidir fullName={session.me.full_name} />;
    }
    return (
      <section className={styles.page}>
        <p className={styles.lead}>{S.errors.unavailable}</p>
      </section>
    );
  }

  const entity = mineResult.value.find((e) => e.id === entityId);
  if (!entity) {
    notFound();
  }

  const expectedStatus = action === "revogar" ? "active" : "pending";
  const lookup = await findSponsorshipItem(incoming, entity.id, sponsorshipId, expectedStatus);
  if (lookup.kind !== "ok") {
    if (lookup.kind === "unauthorized") redirect("/painel/entrar");
    if (lookup.kind === "mfa_required") redirect("/painel/2fa");
    if (lookup.kind === "forbidden") {
      return <ForbiddenDecidir fullName={session.me.full_name} />;
    }
    if (lookup.kind === "not_found") notFound();
    return (
      <section className={styles.page}>
        <p className={styles.lead}>{S.errors.unavailable}</p>
      </section>
    );
  }

  const backHref = buildPatrociniosHref({
    entityId: entity.id,
    tab,
    historyStatus,
  });

  return (
    <>
      <header className={styles.topbar}>
        <div className={styles.topbarNav}>
          <Link className={styles.backLink} href={backHref}>
            {S.modals.backToList}
          </Link>
          <p className={styles.context}>{S.title}</p>
        </div>
        <div className={styles.who}>
          <span>Sessão de {session.me.full_name}</span>
          <LogoutForm />
        </div>
      </header>

      <section className={styles.page} aria-labelledby="decidir-titulo">
        <header className={styles.header}>
          <p className={styles.eyebrow}>{S.modals.confirmPageEyebrow}</p>
          <h1 id="decidir-titulo" className={styles.title}>
            {titleForAction(action)}
          </h1>
          <p className={styles.entityHeading}>
            {entity.name} · {entityKindLabel(entity.kind)}
          </p>
        </header>

        <div className={styles.confirmCard}>
          <DecidirForm
            action={action}
            entityId={entity.id}
            sponsorshipId={lookup.item.id}
            storeName={lookup.item.store.name}
            tab={tab}
            historyStatus={historyStatus}
            cancelHref={backHref}
          />
        </div>
      </section>
    </>
  );
}
