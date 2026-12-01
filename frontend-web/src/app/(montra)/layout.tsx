import type { ReactNode } from "react";
import { headers } from "next/headers";
import { StorefrontShell } from "../../components/storefront";
import { getChannel, getChannelCategories } from "../../lib/storefront/channel";

export const dynamic = "force-dynamic";

/**
 * Fundações partilhadas pelas rotas públicas da montra.
 * Resolve o canal pelo `Host` (404 no Host do painel ou em canal desconhecido).
 */
export default async function MontraLayout({ children }: { children: ReactNode }) {
  const [incoming, channel, categories] = await Promise.all([
    headers(),
    getChannel(),
    getChannelCategories(),
  ]);
  const nonce = incoming.get("x-nonce");

  return (
    <StorefrontShell
      channel={channel}
      categories={categories}
      nonce={nonce}
      cdnBase={process.env.NEXT_PUBLIC_CDN_URL}
      showSkipLink
    >
      {children}
    </StorefrontShell>
  );
}
