import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  output: "standalone",
  poweredByHeader: false,
  reactStrictMode: true,
  // A CSP com nonce bloqueia os estilos do indicador de dev: fica uma caixa sem estilo (falsos positivos nas provas).
  devIndicators: false,
};

export default nextConfig;
