import type { Metadata } from "next";
import Link from "next/link";
import styles from "./not-found.module.css";

export const metadata: Metadata = {
  title: "Página não encontrada",
  robots: { index: false, follow: false },
};

export default function RootNotFound() {
  return (
    <section className={styles.page} aria-labelledby="root-404-titulo">
      <div className={styles.inner}>
        <p className={styles.eyebrow}>404</p>
        <h1 id="root-404-titulo" className={styles.title}>
          Página não encontrada
        </h1>
        <p className={styles.lead}>O endereço pedido não existe ou não está disponível.</p>
        <div className={styles.actions}>
          <Link className={styles.actionLink} href="/">
            Voltar ao início
          </Link>
        </div>
      </div>
    </section>
  );
}
