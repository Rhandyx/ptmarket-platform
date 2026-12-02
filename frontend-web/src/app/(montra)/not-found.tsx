import Link from "next/link";
import styles from "./page.module.css";

export default function MontraNotFound() {
  return (
    <section className={styles.hero} aria-labelledby="montra-404-titulo">
      <p className={styles.eyebrow}>404</p>
      <h1 id="montra-404-titulo" className={styles.title}>
        Página não encontrada
      </h1>
      <p className={styles.lead}>
        O endereço pedido não existe ou não está disponível neste canal.
      </p>
      <div className={styles.heroActions}>
        <Link className={styles.actionLink} href="/">
          Voltar ao início
        </Link>
      </div>
    </section>
  );
}
