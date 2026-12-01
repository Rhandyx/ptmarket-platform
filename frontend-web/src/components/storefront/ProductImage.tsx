import { resolveMediaUrl } from "../../lib/storefront/media";
import { SafeImg } from "./SafeImg";
import styles from "./ProductImage.module.css";

type ProductImageProps = {
  src?: string | null;
  alt: string;
  fallbackLabel?: string;
  width?: number;
  height?: number;
  priority?: boolean;
  decorative?: boolean;
  cdnBase?: string;
};

function initialsFrom(label: string): string {
  const words = label
    .trim()
    .split(/\s+/)
    .filter(Boolean);
  if (words.length === 0) return "PT";
  const first = words[0]?.[0] ?? "";
  const second = words.length > 1 ? (words[1]?.[0] ?? "") : (words[0]?.[1] ?? "");
  return `${first}${second}`.toUpperCase();
}

function TypographicMarker({
  label,
  alt,
  decorative,
}: {
  label: string;
  alt: string;
  decorative: boolean;
}) {
  return (
    <div
      className={styles.marker}
      {...(decorative ? { "aria-hidden": true } : { role: "img", "aria-label": alt })}
    >
      <span className={styles.monogram} aria-hidden="true">
        {initialsFrom(label)}
      </span>
      <span className={styles.markerTitle}>{label}</span>
    </div>
  );
}

export function ProductImage({
  src,
  alt,
  fallbackLabel,
  width = 480,
  height = 600,
  priority = false,
  decorative = false,
  cdnBase,
}: ProductImageProps) {
  const resolved = resolveMediaUrl(src, cdnBase);
  const label = fallbackLabel?.trim() || alt;
  const marker = <TypographicMarker label={label} alt={alt} decorative={decorative} />;

  return (
    <div className={styles.frame}>
      {resolved ? (
        <SafeImg
          src={resolved}
          alt={alt}
          width={width}
          height={height}
          loading={priority ? "eager" : "lazy"}
          className={styles.image}
          fallback={marker}
        />
      ) : (
        marker
      )}
    </div>
  );
}
