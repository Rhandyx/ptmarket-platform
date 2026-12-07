import { headers } from "next/headers";
import { NextResponse } from "next/server";
import { buildSitemapChunkDocument } from "../../../lib/seo/sitemap";

export const dynamic = "force-dynamic";

type RouteContext = { params: Promise<{ id: string }> };

export async function GET(_req: Request, context: RouteContext): Promise<NextResponse> {
  const { id } = await context.params;
  const res = await buildSitemapChunkDocument(await headers(), id);
  if (res.status === 404) {
    return new NextResponse("Not Found", {
      status: 404,
      headers: {
        "Cache-Control": "private, no-store",
        Vary: "Host",
      },
    });
  }
  return new NextResponse(res.xml, {
    status: 200,
    headers: {
      "Content-Type": "application/xml; charset=utf-8",
      "Cache-Control": res.verified ? "public, max-age=3600, s-maxage=3600" : "private, no-store",
      Vary: "Host",
    },
  });
}
