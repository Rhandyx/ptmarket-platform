"use client";

import { useEffect, useId, useRef, useState } from "react";
import { Button } from "../../../components/ui";
import type { DecisionActionState } from "./state";
import styles from "./patrocinios.module.css";
import { PATROCINIOS_STRINGS as S } from "./strings";
import {
  countChars,
  REASON_MAX_LENGTH,
  type DecisionAction,
  type HistoryStatus,
  type TabKey,
} from "./validation";

type DecisionFieldsProps = {
  action: DecisionAction;
  entityId: string;
  sponsorshipId: string;
  storeName: string;
  mode: "modal" | "page";
  tab: TabKey;
  historyStatus: HistoryStatus;
  state: DecisionActionState;
  pending: boolean;
  onCancel?: () => void;
  cancelHref?: string;
};

function submitLabelFor(action: DecisionAction, pending: boolean): string {
  if (pending) return S.modals.submitting;
  switch (action) {
    case "aprovar":
      return S.modals.approveSubmit;
    case "rejeitar":
      return S.modals.rejectSubmit;
    case "revogar":
      return S.modals.revokeSubmit;
  }
}

export function DecisionFields({
  action,
  entityId,
  sponsorshipId,
  storeName,
  mode,
  tab,
  historyStatus,
  state,
  pending,
  onCancel,
  cancelHref,
}: DecisionFieldsProps) {
  const idBase = useId();
  const [reason, setReason] = useState("");
  const alertRef = useRef<HTMLParagraphElement>(null);

  useEffect(() => {
    if (state.status === "error" && state.message) {
      alertRef.current?.focus();
    }
  }, [state.status, state.message, state.attempt]);

  const reasonChars = countChars(reason);
  const startId = `${idBase}-inicio`;
  const endId = `${idBase}-fim`;
  const dateHintId = `${idBase}-datas-ajuda`;
  const reasonId = `${idBase}-motivo`;
  const reasonHintId = `${idBase}-motivo-ajuda`;
  const reasonCountId = `${idBase}-motivo-contador`;
  const fieldErrId = `${idBase}-campo-erro`;
  const alertId = `${idBase}-erro`;

  const startError = state.fieldError?.field === "valid_from" ? state.fieldError.message : null;
  const endError = state.fieldError?.field === "valid_to" ? state.fieldError.message : null;
  const reasonError = state.fieldError?.field === "reason" ? state.fieldError.message : null;

  return (
    <>
      <input type="hidden" name="action" value={action} />
      <input type="hidden" name="entity_id" value={entityId} />
      <input type="hidden" name="sponsorship_id" value={sponsorshipId} />
      <input type="hidden" name="store_name" value={storeName} />
      <input type="hidden" name="mode" value={mode} />
      <input type="hidden" name="tab" value={tab} />
      <input type="hidden" name="history_status" value={historyStatus} />

      <div className={styles.storeBanner}>
        <p className={styles.storeBannerLabel}>{S.columns.store}</p>
        <p className={styles.storeBannerName}>{storeName}</p>
      </div>

      {action === "aprovar" ? (
        <>
          <p className={styles.infoBox}>{S.modals.approveInfo}</p>
          <div className={styles.dateGrid}>
            <div className={styles.field}>
              <label className={styles.label} htmlFor={startId}>
                {S.modals.approveStartLabel}
              </label>
              <input
                id={startId}
                name="valid_from"
                type="date"
                className={styles.input}
                aria-invalid={startError ? true : undefined}
                aria-describedby={[dateHintId, startError ? fieldErrId : ""].filter(Boolean).join(" ")}
              />
              {startError ? (
                <p id={fieldErrId} role="alert" className={styles.fieldError}>
                  {startError}
                </p>
              ) : null}
            </div>

            <div className={styles.field}>
              <label className={styles.label} htmlFor={endId}>
                {S.modals.approveEndLabel}
              </label>
              <input
                id={endId}
                name="valid_to"
                type="date"
                className={styles.input}
                aria-invalid={endError ? true : undefined}
                aria-describedby={[dateHintId, endError ? fieldErrId : ""].filter(Boolean).join(" ")}
              />
              {endError ? (
                <p id={fieldErrId} role="alert" className={styles.fieldError}>
                  {endError}
                </p>
              ) : null}
            </div>
          </div>
          <p id={dateHintId} className={styles.hint}>
            {S.modals.approveDateHint}
          </p>
        </>
      ) : (
        <>
          {action === "revogar" ? <p className={styles.warningBox}>{S.modals.revokeWarning}</p> : null}
          <div className={styles.field}>
            <label className={styles.label} htmlFor={reasonId}>
              {action === "rejeitar" ? S.modals.rejectReasonLabel : S.modals.revokeReasonLabel}
            </label>
            <textarea
              id={reasonId}
              name="reason"
              required
              rows={4}
              value={reason}
              onChange={(e) => setReason(e.target.value)}
              className={styles.textarea}
              aria-invalid={reasonError ? true : undefined}
              aria-describedby={[reasonHintId, reasonCountId, reasonError ? fieldErrId : ""].filter(Boolean).join(" ")}
            />
            <div className={styles.counterRow}>
              <span id={reasonHintId}>{S.modals.reasonHint}</span>
              <span
                id={reasonCountId}
                className={reasonChars > REASON_MAX_LENGTH ? styles.counterOver : undefined}
              >
                {reasonChars} / {REASON_MAX_LENGTH}
              </span>
            </div>
            {reasonError ? (
              <p id={fieldErrId} role="alert" className={styles.fieldError}>
                {reasonError}
              </p>
            ) : null}
          </div>
        </>
      )}

      {state.status === "error" && state.message && !state.fieldError ? (
        <p ref={alertRef} id={alertId} role="alert" tabIndex={-1} className={styles.alert}>
          {state.message}
        </p>
      ) : null}

      <div className={styles.formFooter}>
        {onCancel ? (
          <Button variant="secondary" type="button" onClick={onCancel} disabled={pending}>
            {S.modals.cancel}
          </Button>
        ) : cancelHref ? (
          <a className={styles.cancelLink} href={cancelHref}>
            {S.modals.cancel}
          </a>
        ) : null}
        <Button
          type="submit"
          variant={action === "aprovar" ? "primary" : "danger"}
          disabled={pending}
          aria-busy={pending}
        >
          {submitLabelFor(action, pending)}
        </Button>
      </div>
    </>
  );
}
