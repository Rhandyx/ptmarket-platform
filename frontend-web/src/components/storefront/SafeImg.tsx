"use client";

import { useState, type ReactNode } from "react";

type SafeImgProps = {
  src: string;
  alt: string;
  width: number;
  height: number;
  className?: string;
  loading?: "eager" | "lazy";
  fallback?: ReactNode;
};

/**
 * Folha mínima de cliente para imagens: substitui por `fallback` se o carregamento falhar,
 * garantindo que nunca aparece um ícone de imagem partida.
 */
export function SafeImg({
  src,
  alt,
  width,
  height,
  className,
  loading = "lazy",
  fallback = null,
}: SafeImgProps) {
  const [broken, setBroken] = useState(false);

  if (broken) {
    return <>{fallback}</>;
  }

  return (
    // eslint-disable-next-line @next/next/no-img-element -- URLs validados do storage/CDN próprio sem otimizador externo
    <img
      src={src}
      alt={alt}
      width={width}
      height={height}
      className={className}
      loading={loading}
      decoding="async"
      onError={() => setBroken(true)}
    />
  );
}
