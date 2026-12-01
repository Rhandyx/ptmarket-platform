import type { Metadata } from "next";
import { headers } from "next/headers";
import {
  Availability,
  EmptyState,
  LoadMore,
  Price,
  ProductGrid,
  SponsorBadges,
  StoreChip,
  StorefrontShell,
} from "../../../components/storefront";
import type { Badge, Category, ProductCard, TemplateLayout, TenantInfo } from "../../../lib/storefront/types";
import styles from "./montra.module.css";

export const metadata: Metadata = {
  title: "Montra · Design system",
  robots: { index: false, follow: false },
};

const DEMO_CATEGORIES: Category[] = [
  { id: "cat-1", name: "Mercearia e Azeites", slug: "mercearia-azeites", has_products: true },
  { id: "cat-2", name: "Cerâmica e Olaria", slug: "ceramica-olaria", has_products: true },
  { id: "cat-3", name: "Têxteis da Casa", slug: "texteis-casa", has_products: true },
  { id: "cat-4", name: "Padaria e Doçaria", slug: "padaria-docaria", has_products: true },
];

const DEMO_BADGES: Badge[] = [
  { kind: "municipality", name: "Câmara Municipal de Barcelos", slug: "cm-barcelos", logo_key: null },
  { kind: "parish", name: "Junta de Freguesia de Barcelinhos", slug: "jf-barcelinhos", logo_key: null },
  { kind: "association", name: "Associação Comercial do Cávado", slug: "ac-cavado", logo_key: null },
];

const DEMO_PRODUCTS: ProductCard[] = [
  {
    id: "0194b1a0-0001-7000-8000-000000000001",
    title: "Azeite Virgem Extra DOP Serra da Estrela 750 ml",
    image: null,
    in_stock: true,
    price_from_cents: 1290,
    previous_lowest_cents: 1590,
    variants_count: 1,
    vat_exempt_art53: false,
    vat_rate_bps: 600,
    store: {
      name: "Quinta da Ribeira",
      slug: "quinta-da-ribeira",
      badges: [DEMO_BADGES[0]!],
    },
  },
  {
    id: "0194b1a0-0002-7000-8000-000000000002",
    title: "Manta de Burell Tecida em Tear Manual",
    image: null,
    in_stock: true,
    price_from_cents: 6400,
    previous_lowest_cents: null,
    variants_count: 3,
    vat_exempt_art53: false,
    vat_rate_bps: 2300,
    store: {
      name: "Oficina do Fio",
      slug: "oficina-do-fio",
      badges: [DEMO_BADGES[0]!, DEMO_BADGES[1]!],
    },
  },
  {
    id: "0194b1a0-0003-7000-8000-000000000003",
    title: "Mel de Urze Biológico — Frasco 500 g",
    image: null,
    in_stock: true,
    price_from_cents: 850,
    previous_lowest_cents: null,
    variants_count: 1,
    vat_exempt_art53: true,
    vat_rate_bps: 0,
    store: {
      name: "Apiário do Vale",
      slug: "apiario-do-vale",
      badges: [DEMO_BADGES[2]!],
    },
  },
  {
    id: "0194b1a0-0004-7000-8000-000000000004",
    title: "Tigela de Barro Vidrado Feita à Mão",
    image: null,
    in_stock: false,
    price_from_cents: 1800,
    previous_lowest_cents: null,
    variants_count: 1,
    vat_exempt_art53: false,
    vat_rate_bps: 2300,
    store: {
      name: "Olaria do Prado",
      slug: "olaria-do-prado",
      badges: [],
    },
  },
];

type TemplatePreset = {
  layout: TemplateLayout;
  title: string;
  description: string;
  channel: TenantInfo;
};

const TEMPLATE_PRESETS: TemplatePreset[] = [
  {
    layout: "bairro",
    title: "Template Bairro",
    description: "Caloroso e próximo, pensado para comércio municipal e de freguesia.",
    channel: {
      slug: "mercado-barcelos",
      name: "Mercado de Barcelos",
      tenant_type: "municipal",
      country_code: "PT",
      currency: "EUR",
      template_layout: "bairro",
      theme_config: { primary_color: "#A33B12", logo_url: null } as unknown as TenantInfo["theme_config"],
      legal_config: {
        entity_name: "Município de Barcelos",
        nif: "505584760",
        ral_entity: "CIAB — Centro de Informação, Mediação e Arbitragem de Consumo",
        livro_reclamacoes_url: "https://www.livroreclamacoes.pt/Inicio/",
      } as unknown as TenantInfo["legal_config"],
    },
  },
  {
    layout: "editorial",
    title: "Template Editorial",
    description: "Ritmo amplo e tipografia serifada para ofícios, gastronomia e autor.",
    channel: {
      slug: "oficios-portugal",
      name: "Ofícios de Portugal",
      tenant_type: "niche",
      country_code: "PT",
      currency: "EUR",
      template_layout: "editorial",
      theme_config: { primary_color: "#14532D", logo_url: null } as unknown as TenantInfo["theme_config"],
      legal_config: {
        entity_name: "Segjar Soluções, Lda.",
        nif: "510000000",
        ral_entity: "CNIACC — Centro Nacional de Informação e Arbitragem de Conflitos de Consumo",
        livro_reclamacoes_url: "https://www.livroreclamacoes.pt/Inicio/",
      } as unknown as TenantInfo["legal_config"],
    },
  },
  {
    layout: "catalogo",
    title: "Template Catálogo",
    description: "Neutro e funcional até 4 colunas em desktop para o portal nacional.",
    channel: {
      slug: "loja-portugal",
      name: "Loja Portugal",
      tenant_type: "national_portal",
      country_code: "PT",
      currency: "EUR",
      template_layout: "catalogo",
      theme_config: { primary_color: "#0F4C81", logo_url: null } as unknown as TenantInfo["theme_config"],
      legal_config: {
        entity_name: "Segjar Soluções, Lda.",
        nif: "510000000",
        ral_entity: "CNIACC — Centro Nacional de Informação e Arbitragem de Conflitos de Consumo",
        livro_reclamacoes_url: "https://www.livroreclamacoes.pt/Inicio/",
      } as unknown as TenantInfo["legal_config"],
    },
  },
];

export default async function MontraDesignSystemPage() {
  const nonce = (await headers()).get("x-nonce");

  return (
    <div className={styles.page}>
      <header className={styles.intro}>
        <p className={styles.eyebrow}>Design system · Montra</p>
        <h1 className={styles.title}>Fundações da montra pública</h1>
        <p className={styles.lead}>
          Mostruário com dados fixos de todos os componentes partilhados e dos três templates
          (Bairro, Editorial e Catálogo), sem dependência de armazenamento nem chamadas à API.
        </p>
        <ul className={styles.anchors}>
          {TEMPLATE_PRESETS.map((preset) => (
            <li key={preset.layout}>
              <a className={styles.anchorLink} href={`#template-${preset.layout}`}>
                {preset.title}
              </a>
            </li>
          ))}
        </ul>
      </header>

      <section className={styles.section} aria-labelledby="pecas-titulo">
        <h2 id="pecas-titulo" className={styles.sectionTitle}>
          Componentes isolados
        </h2>

        <div className={styles.partsGrid}>
          <div className={styles.partCard}>
            <h3 className={styles.partTitle}>Preços (4 casos legais)</h3>
            <Price priceCents={1290} />
            <Price priceCents={6400} variantsCount={3} />
            <Price priceCents={1290} previousLowestCents={1590} />
            <Price priceCents={850} vatExemptArt53 />
          </div>

          <div className={styles.partCard}>
            <h3 className={styles.partTitle}>Disponibilidade e selos</h3>
            <Availability inStock />
            <Availability inStock={false} />
            <SponsorBadges badges={DEMO_BADGES} label="Exemplo de co-patrocínio" />
          </div>

          <div className={styles.partCard}>
            <h3 className={styles.partTitle}>Cartão de loja</h3>
            <StoreChip
              store={{
                name: "Quinta da Ribeira",
                slug: "quinta-da-ribeira",
                shipping_scope: "national",
                is_vacation_mode: false,
                badges: [DEMO_BADGES[0]!, DEMO_BADGES[1]!],
              }}
            />
          </div>

          <div className={styles.partCard}>
            <h3 className={styles.partTitle}>Estado vazio</h3>
            <EmptyState
              headingLevel="h3"
              title="Sem produtos nesta seleção"
              description="Experimente outro termo de pesquisa ou explore todas as categorias do canal."
              actionHref="/design-system/montra#template-catalogo"
              actionLabel="Explorar catálogo"
            />
          </div>
        </div>
      </section>

      {TEMPLATE_PRESETS.map((preset) => (
        <section
          key={preset.layout}
          id={`template-${preset.layout}`}
          className={styles.templateSection}
          aria-labelledby={`heading-${preset.layout}`}
        >
          <h2 id={`heading-${preset.layout}`} className={styles.sectionTitle}>
            {preset.title}
          </h2>
          <p className={styles.templateMeta}>{preset.description}</p>

          <div className={styles.frame}>
            <StorefrontShell
              channel={preset.channel}
              categories={DEMO_CATEGORIES}
              nonce={nonce}
              accentScope={`demo-${preset.layout}`}
              navLabel={`Categorias · ${preset.title}`}
              searchLabel={`Pesquisar em ${preset.channel.name}`}
              searchId={`pesquisa-${preset.layout}`}
              contentId={`conteudo-${preset.layout}`}
            >
              <section aria-labelledby={`grid-title-${preset.layout}`}>
                <h3 id={`grid-title-${preset.layout}`} className={styles.bandTitle}>
                  Destaques da montra
                </h3>
                <ProductGrid products={DEMO_PRODUCTS} headingLevel="h4" priorityCount={2} />
                <div className={styles.extraRow}>
                  <LoadMore href={`#template-${preset.layout}?cursor=demo-next`} />
                </div>
              </section>
            </StorefrontShell>
          </div>
        </section>
      ))}
    </div>
  );
}
