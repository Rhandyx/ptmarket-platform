"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition, type FormEvent, type MouseEvent } from "react";
import { Modal, ToastProvider, useToast } from "../../../components/ui";
import { decideSponsorshipAction } from "./actions";
import { DECISION_INITIAL_STATE, type DecisionActionState } from "./state";
import type { EntitySponsorshipItem } from "./api";
import { DecisionFields } from "./DecisionFields";
import styles from "./patrocinios.module.css";
import { StatusBadge } from "./StatusBadge";
import { PATROCINIOS_STRINGS as S } from "./strings";
import {
  buildDecidirHref,
  formatDateTimePt,
  formatValidity,
  validateApproveDates,
  validateReason,
  type DecisionAction,
  type HistoryStatus,
  type TabKey,
} from "./validation";

type SponsorshipsWorkspaceProps = {
  entityId: string;
  entityName: string;
  items: readonly EntitySponsorshipItem[];
  tab: TabKey;
  historyStatus: HistoryStatus;
};

type ActiveModal = {
  item: EntitySponsorshipItem;
  action: DecisionAction;
};

function modalTitleFor(action: DecisionAction): string {
  switch (action) {
    case "aprovar":
      return S.modals.approveTitle;
    case "rejeitar":
      return S.modals.rejectTitle;
    case "revogar":
      return S.modals.revokeTitle;
  }
}

function fieldValue(fd: FormData, key: string): string {
  const v = fd.get(key);
  return typeof v === "string" ? v : "";
}

function WorkspaceInner({
  entityId,
  entityName,
  items,
  tab,
  historyStatus,
}: SponsorshipsWorkspaceProps) {
  const router = useRouter();
  const toast = useToast();
  const [modal, setModal] = useState<ActiveModal | null>(null);
  const [actionState, setActionState] = useState<DecisionActionState>(DECISION_INITIAL_STATE);
  const [pending, startTransition] = useTransition();

  const openModal = (
    item: EntitySponsorshipItem,
    action: DecisionAction,
    e: MouseEvent<HTMLAnchorElement>,
  ) => {
    e.preventDefault();
    setActionState(DECISION_INITIAL_STATE);
    setModal({ item, action });
  };

  const closeModal = () => {
    if (pending) return;
    setModal(null);
    setActionState(DECISION_INITIAL_STATE);
  };

  const handleSubmit = (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (!modal || pending) return;
    const fd = new FormData(e.currentTarget);
    const attempt = actionState.attempt + 1;

    if (modal.action === "aprovar") {
      const check = validateApproveDates(
        fieldValue(fd, "valid_from"),
        fieldValue(fd, "valid_to"),
      );
      if (!check.ok) {
        setActionState({
          status: "error",
          message: check.message,
          fieldError: { field: check.field, message: check.message },
          reload: false,
          doneAction: null,
          storeName: modal.item.store.name,
          attempt,
        });
        return;
      }
    } else {
      const check = validateReason(fieldValue(fd, "reason"));
      if (!check.ok) {
        setActionState({
          status: "error",
          message: check.message,
          fieldError: { field: "reason", message: check.message },
          reload: false,
          doneAction: null,
          storeName: modal.item.store.name,
          attempt,
        });
        return;
      }
    }

    startTransition(async () => {
      const result = await decideSponsorshipAction(actionState, fd);
      if (result.status === "done") {
        setModal(null);
        setActionState(DECISION_INITIAL_STATE);
        toast.show({
          title: result.message ?? S.success.aprovado,
          description: modal.item.store.name,
          tone: "success",
        });
        router.refresh();
        return;
      }
      setActionState(result);
      if (result.reload) {
        router.refresh();
      }
    });
  };

  if (items.length === 0) {
    return (
      <section className={styles.emptyBox} aria-label={S.tabs[tab]}>
        <h2 className={styles.emptyTitle}>{S.tabs[tab]}</h2>
        <p className={styles.emptyBody}>{S.emptyTab[tab]}</p>
      </section>
    );
  }

  return (
    <>
      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <caption className={styles.caption}>
            {S.tableCaptionPrefix} {entityName} ({S.tabs[tab]})
          </caption>
          <thead>
            <tr>
              <th scope="col">{S.columns.store}</th>
              <th scope="col">{S.columns.legalName}</th>
              <th scope="col">{S.columns.nif}</th>
              <th scope="col">{S.columns.dicofre}</th>
              <th scope="col">{S.columns.requestedAt}</th>
              <th scope="col">{S.columns.status}</th>
              <th scope="col">{S.columns.validity}</th>
              <th scope="col">{S.columns.actions}</th>
            </tr>
          </thead>
          <tbody>
            {items.map((item) => (
              <tr key={item.id}>
                <th scope="row" className={styles.storeCell}>
                  {item.store.name}
                </th>
                <td>{item.store.legal_name}</td>
                <td className={styles.mono}>{item.store.nif}</td>
                <td className={styles.mono}>
                  {item.store.storefront_dicofre ?? S.noDicofre}
                </td>
                <td>{formatDateTimePt(item.requested_at)}</td>
                <td>
                  <StatusBadge status={item.status} />
                </td>
                <td>{formatValidity(item.valid_from, item.valid_to)}</td>
                <td>
                  <RowActions
                    entityId={entityId}
                    item={item}
                    tab={tab}
                    historyStatus={historyStatus}
                    onAction={openModal}
                  />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <ul className={styles.cardList} aria-label={`${S.tableCaptionPrefix} ${entityName}`}>
        {items.map((item) => (
          <li key={item.id} className={styles.card}>
            <div className={styles.cardHead}>
              <h2 className={styles.cardTitle}>{item.store.name}</h2>
              <StatusBadge status={item.status} />
            </div>
            <dl className={styles.metaList}>
              <div className={styles.metaRow}>
                <dt>{S.columns.legalName}</dt>
                <dd>{item.store.legal_name}</dd>
              </div>
              <div className={styles.metaRow}>
                <dt>{S.columns.nif}</dt>
                <dd className={styles.mono}>{item.store.nif}</dd>
              </div>
              <div className={styles.metaRow}>
                <dt>{S.columns.dicofre}</dt>
                <dd className={styles.mono}>
                  {item.store.storefront_dicofre ?? S.noDicofre}
                </dd>
              </div>
              <div className={styles.metaRow}>
                <dt>{S.columns.requestedAt}</dt>
                <dd>{formatDateTimePt(item.requested_at)}</dd>
              </div>
              <div className={styles.metaRow}>
                <dt>{S.columns.validity}</dt>
                <dd>{formatValidity(item.valid_from, item.valid_to)}</dd>
              </div>
            </dl>
            <RowActions
              entityId={entityId}
              item={item}
              tab={tab}
              historyStatus={historyStatus}
              onAction={openModal}
            />
          </li>
        ))}
      </ul>

      <Modal
        open={modal !== null}
        onClose={closeModal}
        title={modal ? modalTitleFor(modal.action) : ""}
      >
        {modal ? (
          <form
            key={`${modal.item.id}-${modal.action}`}
            className={styles.decisionForm}
            onSubmit={handleSubmit}
            noValidate
          >
            <DecisionFields
              action={modal.action}
              entityId={entityId}
              sponsorshipId={modal.item.id}
              storeName={modal.item.store.name}
              mode="modal"
              tab={tab}
              historyStatus={historyStatus}
              state={actionState}
              pending={pending}
              onCancel={closeModal}
            />
          </form>
        ) : null}
      </Modal>
    </>
  );
}

function RowActions({
  entityId,
  item,
  tab,
  historyStatus,
  onAction,
}: {
  entityId: string;
  item: EntitySponsorshipItem;
  tab: TabKey;
  historyStatus: HistoryStatus;
  onAction: (
    item: EntitySponsorshipItem,
    action: DecisionAction,
    e: MouseEvent<HTMLAnchorElement>,
  ) => void;
}) {
  if (item.status === "pending") {
    return (
      <div className={styles.actionsRow}>
        <a
          className={styles.actionBtn}
          href={buildDecidirHref({
            entityId,
            sponsorshipId: item.id,
            action: "aprovar",
            tab,
            historyStatus,
          })}
          onClick={(e) => onAction(item, "aprovar", e)}
        >
          {S.actions.approve}
        </a>
        <a
          className={styles.actionDanger}
          href={buildDecidirHref({
            entityId,
            sponsorshipId: item.id,
            action: "rejeitar",
            tab,
            historyStatus,
          })}
          onClick={(e) => onAction(item, "rejeitar", e)}
        >
          {S.actions.reject}
        </a>
      </div>
    );
  }

  if (item.status === "active") {
    return (
      <div className={styles.actionsRow}>
        <a
          className={styles.actionDanger}
          href={buildDecidirHref({
            entityId,
            sponsorshipId: item.id,
            action: "revogar",
            tab,
            historyStatus,
          })}
          onClick={(e) => onAction(item, "revogar", e)}
        >
          {S.actions.revoke}
        </a>
      </div>
    );
  }

  return <span>{S.validityNone}</span>;
}

export function SponsorshipsWorkspace(props: SponsorshipsWorkspaceProps) {
  return (
    <ToastProvider>
      <WorkspaceInner {...props} />
    </ToastProvider>
  );
}
