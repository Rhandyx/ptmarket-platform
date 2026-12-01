import { PATROCINIOS_STRINGS as S } from "./strings";
import { parseSponsorshipStatus, type SponsorshipStatus } from "./validation";
import styles from "./patrocinios.module.css";

function StatusIcon({ status }: { status: SponsorshipStatus }) {
  switch (status) {
    case "active":
      return (
        <svg className={styles.statusIcon} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6.5" stroke="currentColor" strokeWidth="1.5" />
          <path d="M5 8.2L7 10.2L11 6" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
        </svg>
      );
    case "rejected":
    case "revoked":
      return (
        <svg className={styles.statusIcon} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6.5" stroke="currentColor" strokeWidth="1.5" />
          <path d="M5.5 5.5L10.5 10.5M10.5 5.5L5.5 10.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
        </svg>
      );
    case "expired":
      return (
        <svg className={styles.statusIcon} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6.5" stroke="currentColor" strokeWidth="1.5" />
          <path d="M5 8H11" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
        </svg>
      );
    default:
      return (
        <svg className={styles.statusIcon} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="6.5" stroke="currentColor" strokeWidth="1.5" />
          <path d="M8 4.5V8.2L10.4 9.6" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
        </svg>
      );
  }
}

const TONE_CLASS: Record<SponsorshipStatus, string> = {
  pending: styles.statusPending ?? "",
  active: styles.statusActive ?? "",
  rejected: styles.statusRejected ?? "",
  revoked: styles.statusRevoked ?? "",
  expired: styles.statusExpired ?? "",
};

/** Estado com texto e ícone (nunca apenas cor). */
export function StatusBadge({ status }: { status: string }) {
  const parsed = parseSponsorshipStatus(status);
  return (
    <span className={`${styles.statusBadge} ${TONE_CLASS[parsed]}`}>
      <StatusIcon status={parsed} />
      <span>{S.statuses[parsed]}</span>
    </span>
  );
}
