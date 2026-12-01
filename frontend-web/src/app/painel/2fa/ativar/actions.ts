"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { staffTotpConfirm, staffTotpEnroll } from "../../../../lib/api/staff";
import { MSG_UNAVAILABLE, rateLimitMessage } from "../../messages";
import { platformHeaders } from "../../session";
import {
  type AtivarState,
  cleanSecret,
  MSG_ATIVAR_CODE,
  MSG_ATIVAR_EMPTY,
  MSG_ATIVAR_FORMAT,
  MSG_ATIVAR_RESTART,
  otpauthHref,
} from "./state";

const field = (fd: FormData, name: string): string => {
  const v = fd.get(name);
  return typeof v === "string" ? v : "";
};

const SESSION_ENDED = "/painel/entrar?sessao=terminou";

/**
 * Ativação do TOTP. `intent=enroll` pede uma chave nova; `intent=confirm` confirma com o código.
 * Sem JavaScript a chave volta nos campos ocultos do formulário (só em POST; a página não tem cache),
 * para continuar visível depois de um código errado.
 */
export async function ativarAction(prev: AtivarState, fd: FormData): Promise<AtivarState> {
  const incoming = await platformHeaders();
  const attempt = prev.attempt + 1;
  const deps = { incoming, cookies: await cookies() };

  if (field(fd, "intent") !== "confirm") {
    const r = await staffTotpEnroll(deps);
    if (r.ok) {
      const secret = cleanSecret(r.value.secret_base32);
      if (!secret) return { step: "start", message: MSG_UNAVAILABLE, attempt };
      return { step: "key", secret, uri: otpauthHref(r.value.otpauth_uri) ?? "", message: null, codeError: null, attempt };
    }
    switch (r.kind) {
      case "conflict":
        // O TOTP já está ativo: falta só o código desta sessão.
        return redirect("/painel/2fa");
      case "unauthorized":
      case "forbidden":
        return redirect(SESSION_ENDED);
      case "rate_limited":
        return { step: "start", message: rateLimitMessage(r.retryAfterSeconds), attempt };
      default:
        return { step: "start", message: MSG_UNAVAILABLE, attempt };
    }
  }

  const fromPrev = prev.step === "key" ? prev : null;
  // O estado anterior (com JavaScript) prevalece; o campo oculto só serve o caminho sem JavaScript.
  const secret = fromPrev?.secret ?? cleanSecret(field(fd, "secret"));
  if (!secret) return { step: "start", message: MSG_ATIVAR_RESTART, attempt };
  const uri = fromPrev ? fromPrev.uri : (otpauthHref(field(fd, "uri")) ?? "");
  const key = { step: "key" as const, secret, uri, message: null, codeError: null, attempt };

  const code = field(fd, "code").replace(/\s+/g, "");
  if (!code) return { ...key, codeError: MSG_ATIVAR_EMPTY };
  if (!/^\d{6}$/.test(code)) return { ...key, codeError: MSG_ATIVAR_FORMAT };

  const r = await staffTotpConfirm(deps, code);
  if (r.ok) return { step: "codes", codes: r.value.recovery_codes, attempt };
  switch (r.kind) {
    case "unauthorized":
    case "invalid":
      return { ...key, codeError: MSG_ATIVAR_CODE };
    case "conflict":
      // Ativação não iniciada (ou já concluída noutro separador): recomeçar. Se o TOTP já estiver
      // ativo, a página mostra "Os códigos já foram apresentados".
      return { step: "start", message: MSG_ATIVAR_RESTART, attempt };
    case "forbidden":
      return redirect(SESSION_ENDED);
    case "rate_limited":
      return { ...key, message: rateLimitMessage(r.retryAfterSeconds) };
    default:
      return { ...key, message: MSG_UNAVAILABLE };
  }
}

/** "Continuar" do passo 2: só com a caixa marcada (sem JavaScript, `required` impede o envio). */
export async function continuarAction(fd: FormData): Promise<void> {
  await platformHeaders();
  if (fd.get("guardei") === "sim") redirect("/painel");
}
