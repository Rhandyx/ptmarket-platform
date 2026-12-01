import type { BadgeKind, StoreShippingScope } from "./types";

export const STOREFRONT_STRINGS = {
  skipToContent: "Saltar para o conteúdo",
  searchLabel: "Pesquisar produtos",
  searchPlaceholder: "Pesquisar produtos na montra",
  searchSubmit: "Pesquisar",
  categoriesButton: "Categorias",
  categoriesTitle: "Categorias",
  navCategoriesLabel: "Categorias da montra",
  fromPricePrefix: "desde ",
  omnibusPrefix: "Preço mais baixo dos últimos 30 dias: ",
  vatIncluded: "IVA incluído",
  vatExemptArt53: "IVA: regime de isenção (art. 53.º do CIVA)",
  inStock: "Disponível",
  outOfStock: "Esgotado",
  vacationLabel: "Em pausa",
  loadMore: "Carregar mais",
  footerLegalHeading: "Informação legal",
  footerVatNote: "Preços com IVA incluído.",
  footerComplaintsBook: "Livro de Reclamações",
  footerRalPrefix: "Resolução Alternativa de Litígios (RAL): ",
  footerAccessibility: "Declaração de acessibilidade",
  footerTerms: "Termos e Condições (em breve)",
  footerPrivacy: "Política de Privacidade (em breve)",
  footerNifPrefix: "NIF ",
  badgesLabel: "Entidades patrocinadoras",
} as const;

export const BADGE_KIND_LABEL: Record<BadgeKind, string> = {
  municipality: "Câmara Municipal",
  parish: "Junta de Freguesia",
  association: "Associação",
};

export const SHIPPING_SCOPE_LABEL: Record<StoreShippingScope, string> = {
  national: "Envio nacional",
  local_only: "Entrega local",
  pickup_only: "Recolha na loja",
};
