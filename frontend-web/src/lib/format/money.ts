// Formatação monetária pt-PT com inteiros (sem contas em float).
// Reutiliza formatBps de registar-loja; formatCents aqui mantém sempre 2 casas decimais (ex.: 1,00 €) para preços de catálogo e Omnibus.

export { formatBps } from "../../app/registar-loja/format";

const formatters = new Map<string, Intl.NumberFormat>();

function getCurrencyFormatter(currency: string): Intl.NumberFormat {
  const code = /^[A-Z]{3}$/.test(currency) ? currency : "EUR";
  let fmt = formatters.get(code);
  if (!fmt) {
    fmt = new Intl.NumberFormat("pt-PT", {
      style: "currency",
      currency: code,
      minimumFractionDigits: 2,
      maximumFractionDigits: 2,
    });
    formatters.set(code, fmt);
  }
  return fmt;
}

/** Cêntimos (inteiro >= 0) → moeda formatada em pt-PT (ex.: 100 → "1,00 €"). Nunca converte para float. */
export function formatCents(cents: number, currency = "EUR"): string {
  if (!Number.isSafeInteger(cents) || cents < 0) {
    throw new RangeError("Valor inteiro não negativo esperado.");
  }
  const whole = Math.trunc(cents / 100);
  const rest = cents % 100;
  const decimalText = `${whole}.${String(rest).padStart(2, "0")}`;
  // ECMA-402 Intl.NumberFormat.format aceita strings decimais exatas sem conversão para float; o cast satisfaz o tipo DOM do TS.
  return getCurrencyFormatter(currency).format(decimalText as unknown as number);
}
