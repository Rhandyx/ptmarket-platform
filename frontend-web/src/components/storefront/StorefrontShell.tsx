import type { ReactNode } from "react";
import "../../styles/templates.css";
import { parseLegalConfig, parseThemeConfig } from "../../lib/storefront/config";
import type { Category, TenantInfo } from "../../lib/storefront/types";
import { StorefrontFooter } from "./StorefrontFooter";
import { StorefrontHeader } from "./StorefrontHeader";
import styles from "./StorefrontShell.module.css";

type StorefrontShellProps = {
  channel: TenantInfo;
  categories: readonly Category[];
  nonce?: string | null;
  children?: ReactNode;
  cdnBase?: string;
  showSkipLink?: boolean;
  accentScope?: string;
  navLabel?: string;
  searchLabel?: string;
  searchId?: string;
  contentId?: string;
};

function sanitizeScope(raw: string): string {
  const cleaned = raw.toLowerCase().replace(/[^a-z0-9-]/g, "");
  return cleaned || "canal";
}

export function StorefrontShell({
  channel,
  categories,
  nonce = null,
  children,
  cdnBase,
  showSkipLink = false,
  accentScope = "canal",
  navLabel,
  searchLabel,
  searchId,
  contentId = "montra-conteudo",
}: StorefrontShellProps) {
  const theme = parseThemeConfig(channel.theme_config, cdnBase);
  const legal = parseLegalConfig(channel.legal_config);
  const scope = sanitizeScope(accentScope);

  return (
    <div
      className={styles.shell}
      data-template={channel.template_layout}
      data-accent-scope={scope}
    >
      {theme.primaryColor ? (
        <style nonce={nonce || undefined}>
          {`[data-accent-scope="${scope}"] { --brand-accent: ${theme.primaryColor}; }`}
        </style>
      ) : null}

      <StorefrontHeader
        channelName={channel.name}
        logoUrl={theme.logoUrl}
        categories={categories}
        showSkipLink={showSkipLink}
        contentId={contentId}
        navLabel={navLabel}
        searchLabel={searchLabel}
        searchId={searchId}
      />

      <div id={contentId} className={styles.content}>
        {children}
      </div>

      <StorefrontFooter channelName={channel.name} legal={legal} />
    </div>
  );
}
