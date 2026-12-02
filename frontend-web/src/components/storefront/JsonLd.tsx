/**
 * Converte cêntimos inteiros para string decimal JSON-LD (`1290` → `"12.90"`, `5` → `"0.05"`).
 * Usa exclusivamente divisão inteira e resto, sem floats. Devolve `null` se inválido.
 */
export function centsToJsonLdPrice(cents: number): string | null {
  if (!Number.isSafeInteger(cents) || cents < 0) {
    return null;
  }
  const whole = Math.trunc(cents / 100);
  const rest = cents % 100;
  return `${whole}.${String(rest).padStart(2, "0")}`;
}

/**
 * Serializa JSON-LD escapando `<`, `>`, `&` e separadores Unicode para que nenhum título
 * ou texto de lojista possa fechar a tag `<script>` (`</script>`).
 */
export function serializeJsonLd(data: Record<string, unknown>): string {
  return JSON.stringify(data)
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/&/g, "\\u0026")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

export type ProductJsonLdInput = {
  name: string;
  description: string;
  images: readonly string[];
  priceCents: number;
  currency: string;
  inStock: boolean;
  ean?: string | null;
  url?: string;
  sellerName: string;
};

export function buildProductJsonLd(input: ProductJsonLdInput): Record<string, unknown> {
  const formattedPrice = centsToJsonLdPrice(input.priceCents);
  const offer: Record<string, unknown> | null = formattedPrice
    ? {
        "@type": "Offer",
        price: formattedPrice,
        priceCurrency: /^[A-Z]{3}$/.test(input.currency) ? input.currency : "EUR",
        availability: input.inStock
          ? "https://schema.org/InStock"
          : "https://schema.org/OutOfStock",
        seller: {
          "@type": "Organization",
          name: input.sellerName,
        },
        ...(input.url ? { url: input.url } : {}),
      }
    : null;

  return {
    "@context": "https://schema.org",
    "@type": "Product",
    name: input.name,
    description: input.description.slice(0, 5000),
    ...(input.images.length > 0 ? { image: input.images } : {}),
    ...(input.ean && input.ean.trim() ? { gtin: input.ean.trim() } : {}),
    ...(offer ? { offers: offer } : {}),
  };
}

export type BreadcrumbJsonLdItem = {
  name: string;
  url?: string;
};

export function buildBreadcrumbJsonLd(items: readonly BreadcrumbJsonLdItem[]): Record<string, unknown> {
  return {
    "@context": "https://schema.org",
    "@type": "BreadcrumbList",
    itemListElement: items.map((item, idx) => ({
      "@type": "ListItem",
      position: idx + 1,
      name: item.name,
      ...(item.url ? { item: item.url } : {}),
    })),
  };
}

export function JsonLd({
  data,
  nonce,
}: {
  data: Record<string, unknown>;
  nonce?: string | null;
}) {
  return (
    <script
      type="application/ld+json"
      nonce={nonce || undefined}
      // eslint-disable-next-line react/no-danger -- JSON-LD serializado com escape de '<', '>' e '&' (cartão 12).
      dangerouslySetInnerHTML={{ __html: serializeJsonLd(data) }}
    />
  );
}
