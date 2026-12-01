import type { Metadata } from "next";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { staffMe } from "../../../../lib/api/staff";
import { LogoutForm } from "../../LogoutForm";
import { platformHeaders } from "../../session";
import { Unavailable } from "../../Unavailable";
import { AtivarFlow } from "./AtivarFlow";

// Título fixo: nunca o segredo nem os códigos.
export const metadata: Metadata = { title: "Ativar a verificação em dois passos" };

/**
 * Sessão de staff ainda sem 2FA. Sem sessão → /painel/entrar. Com o 2FA já feito mostra
 * "Os códigos já foram apresentados" (recarregar o passo 2 nunca repete os códigos).
 *
 * Igual ao loadStaff, mas o cookie vem de cookies(): depois do confirm a sessão é rodada e o
 * Next volta a desenhar esta página no mesmo pedido; cookies() já tem a sessão nova, o cabeçalho
 * Cookie original ainda tem a antiga (que deixou de valer).
 */
export default async function AtivarPage() {
  const h = await platformHeaders();
  const jar = await cookies();
  const incoming = { get: (n: string) => (n.toLowerCase() === "cookie" ? jar.toString() || null : h.get(n)) };
  const r = await staffMe({ incoming });
  if (!r.ok) {
    if (r.kind === "unauthorized" || r.kind === "forbidden") redirect("/painel/entrar");
    return <Unavailable retry="/painel/2fa/ativar" />;
  }
  // TOTP já ativo mas sessão sem 2FA: falta só o código (os códigos de recuperação, se acabaram de
  // ser mostrados, vêm com a sessão nova, que já tem mfa_verified).
  if (!r.value.mfa_verified && r.value.totp_enrolled) redirect("/painel/2fa");
  return <AtivarFlow done={r.value.mfa_verified} logout={<LogoutForm label="Cancelar e terminar sessão" variant="ghost" />} />;
}
