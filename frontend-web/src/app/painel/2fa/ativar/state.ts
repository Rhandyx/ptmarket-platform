// Estado e regras puras da ativação do TOTP (partilhado entre servidor e cliente).
// O segredo, o otpauth_uri e os códigos de recuperação vivem só no estado do formulário e no HTML
// da resposta (sem cache): nunca em URL, storage, cookies, logs nem no título da página.

export type AtivarState =
  /** Passo 1, antes de pedir a chave. */
  | { step: "start"; message: string | null; attempt: number }
  /** Passo 1 com a chave mostrada e o campo do código. */
  | {
      step: "key";
      secret: string;
      uri: string;
      message: string | null;
      codeError: string | null;
      attempt: number;
    }
  /** Passo 2: códigos de recuperação (só nesta resposta). */
  | { step: "codes"; codes: string[]; attempt: number };

export const ATIVAR_INITIAL: AtivarState = { step: "start", message: null, attempt: 0 };

export const MSG_ATIVAR_CODE = "Código incorreto. Use o código que a aplicação mostra agora.";
export const MSG_ATIVAR_EMPTY = "Indique o código de 6 dígitos.";
export const MSG_ATIVAR_FORMAT = "O código tem 6 dígitos.";
export const MSG_ATIVAR_RESTART = "A ativação expirou. Comece de novo para receber uma chave nova.";

/** Só um URI `otpauth://` vira ligação (nunca javascript:, http:, etc.). */
export function otpauthHref(uri: string | null | undefined): string | null {
  if (typeof uri !== "string" || uri.length > 1024) return null;
  return uri.startsWith("otpauth://") ? uri : null;
}

/** Chave base32 válida (RFC 4648, sem espaços), ou null. */
export function cleanSecret(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const s = raw.replace(/\s+/g, "").toUpperCase();
  return /^[A-Z2-7]{16,128}=*$/.test(s) && s.length <= 136 ? s : null;
}

/** "JBSW Y3DP EHPK 3PXP": grupos de 4 para escrever à mão. */
export function groupSecret(secret: string): string {
  return (secret.match(/.{1,4}/g) ?? []).join(" ");
}

/** Conteúdo do .txt dos códigos de recuperação. */
export function codesText(codes: readonly string[]): string {
  return [
    "Painel PT Market: códigos de recuperação da verificação em dois passos",
    "Cada código serve uma vez. Guarde este ficheiro em local seguro.",
    "",
    ...codes.map((c, i) => `${String(i + 1).padStart(2, " ")}. ${c}`),
    "",
  ].join("\n");
}

export const ids = {
  startTitle: "ativar-titulo",
  keyTitle: "ativar-chave-titulo",
  codesTitle: "ativar-codigos-titulo",
  alert: "ativar-erro-geral",
  input: "ativar-codigo",
  hint: "ativar-codigo-ajuda",
  error: "ativar-codigo-erro",
  secret: "ativar-chave",
} as const;

/** Elemento a focar depois de cada resposta do servidor (nunca no primeiro render). */
export function ativarFocusId(s: AtivarState): string | null {
  if (s.attempt === 0) return null;
  if (s.step === "codes") return ids.codesTitle;
  if (s.step === "key") {
    if (s.codeError) return ids.input;
    if (s.message) return ids.alert;
    return ids.keyTitle;
  }
  return s.message ? ids.alert : null;
}
