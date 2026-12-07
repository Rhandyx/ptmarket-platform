import { headers } from "next/headers";
import { NextResponse } from "next/server";
import { buildSitemapDocument } from "../../lib/seo/sitemap";

export const dynamic = "force-dynamic";

export async function GET(): Promise<NextResponse> {
  const doc = await buildSitemapDocument(await headers());
  return new NextResponse(doc.xml, {
    status: 200,
    headers: {
      "Content-Type": "application/xml; charset=utf-8",
      "Cache-Control": doc.verified ? "public, max-age=3600, s-maxage=3600" : "private, no-store",
      Vary: "Host",
    },
  });
}
