"use client";

import { useState } from "react";
import Link from "next/link";
import { STOREFRONT_STRINGS } from "../../lib/storefront/strings";
import type { Category } from "../../lib/storefront/types";
import { Button, Drawer } from "../ui";
import styles from "./CategoryNavDrawer.module.css";

type CategoryNavDrawerProps = {
  categories: readonly Category[];
};

export function CategoryNavDrawer({ categories }: CategoryNavDrawerProps) {
  const [open, setOpen] = useState(false);

  return (
    <div className={styles.triggerWrap}>
      <Button
        variant="secondary"
        aria-expanded={open}
        aria-haspopup="dialog"
        onClick={() => setOpen(true)}
      >
        {STOREFRONT_STRINGS.categoriesButton}
      </Button>
      <Drawer
        open={open}
        onClose={() => setOpen(false)}
        title={STOREFRONT_STRINGS.categoriesTitle}
        dismissible
      >
        {categories.length === 0 ? (
          <p className={styles.empty}>Sem categorias disponíveis neste momento.</p>
        ) : (
          <ul className={styles.list}>
            {categories.map((category) => (
              <li key={category.id}>
                <Link
                  className={styles.link}
                  href={`/categoria/${encodeURIComponent(category.slug)}`}
                  onClick={() => setOpen(false)}
                >
                  {category.name}
                </Link>
              </li>
            ))}
          </ul>
        )}
      </Drawer>
    </div>
  );
}
