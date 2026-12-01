"use client";

import { useActionState } from "react";
import { decideSponsorshipAction } from "./actions";
import { DECISION_INITIAL_STATE } from "./state";
import { DecisionFields } from "./DecisionFields";
import styles from "./patrocinios.module.css";
import type { DecisionAction, HistoryStatus, TabKey } from "./validation";

type DecidirFormProps = {
  action: DecisionAction;
  entityId: string;
  sponsorshipId: string;
  storeName: string;
  tab: TabKey;
  historyStatus: HistoryStatus;
  cancelHref: string;
};

/** Confirmação em página própria para funcionar integralmente sem JavaScript. */
export function DecidirForm({
  action,
  entityId,
  sponsorshipId,
  storeName,
  tab,
  historyStatus,
  cancelHref,
}: DecidirFormProps) {
  const [state, formAction, pending] = useActionState(
    decideSponsorshipAction,
    DECISION_INITIAL_STATE,
  );

  return (
    <form action={formAction} className={styles.decisionForm}>
      <DecisionFields
        action={action}
        entityId={entityId}
        sponsorshipId={sponsorshipId}
        storeName={storeName}
        mode="page"
        tab={tab}
        historyStatus={historyStatus}
        state={state}
        pending={pending}
        cancelHref={cancelHref}
      />
    </form>
  );
}
