"use client";

import { useActionState, useEffect, useState, useSyncExternalStore } from "react";
import { Button } from "../../../../components/ui/Button";
import { ToastProvider, useToast } from "../../../../components/ui/Toast";
import styles from "../../painel.module.css";
import { ativarAction, continuarAction } from "./actions";
import a from "./ativar.module.css";
import { ATIVAR_INITIAL, type AtivarState, ativarFocusId, codesText, groupSecret, ids, otpauthHref } from "./state";

type Act = (fd: FormData) => void;

/** true só depois da hidratação: os botões que precisam de JavaScript não aparecem sem ele. */
const noop = () => () => undefined;
function useEnhanced(): boolean {
  return useSyncExternalStore(
    noop,
    () => true,
    () => false,
  );
}

// ---------------------------------------------------------------- passo 1

function Intro() {
  return (
    <div>
      <p className={styles.eyebrow}>Passo 1 de 2</p>
      <h1 id={ids.startTitle} className={`${styles.title} ${a.title}`}>
        Associe a aplicação de autenticação
      </h1>
      <p className={styles.lead}>
        Para entrar no painel, além da palavra-passe, vai precisar de um código que muda a cada 30 segundos. Use
        qualquer aplicação de autenticação compatível com TOTP, no telemóvel ou no gestor de palavras-passe.
      </p>
    </div>
  );
}

function GeneralAlert({ message }: { message: string | null }) {
  return message ? (
    <p id={ids.alert} role="alert" tabIndex={-1} className={styles.alert}>
      {message}
    </p>
  ) : null;
}

/** Antes da chave: explicação e "Começar". O pedido da chave é um POST (nunca no carregamento da página). */
export function StartFields({ state, action, pending }: { state: AtivarState & { step: "start" }; action: Act; pending: boolean }) {
  return (
    <form action={action} className={styles.form}>
      <GeneralAlert message={state.message} />
      <ol className={a.plan}>
        <li>Recebe uma chave e adiciona-a à aplicação.</li>
        <li>Confirma com o código de 6 dígitos que a aplicação mostra.</li>
        <li>Guarda os códigos de recuperação, para o caso de perder o telemóvel.</li>
      </ol>
      <input type="hidden" name="intent" value="enroll" autoComplete="off" />
      <Button type="submit" className={styles.submit} aria-disabled={pending || undefined}>
        {pending ? "A preparar…" : "Começar a ativação"}
      </Button>
    </form>
  );
}

type KeyProps = {
  state: AtivarState & { step: "key" };
  action: Act;
  pending: boolean;
  enhanced: boolean;
  onCopy?: (text: string) => void;
};

/** Chave em grupos de 4, ligação otpauth:// (só se for mesmo otpauth://) e o campo do código. */
export function KeyFields({ state, action, pending, enhanced, onCopy }: KeyProps) {
  const href = otpauthHref(state.uri);
  return (
    <div className={a.key}>
      <h2 id={ids.keyTitle} tabIndex={-1} className={a.subtitle}>
        A sua chave
      </h2>
      <p className={styles.hint}>
        Na aplicação, escolha adicionar conta e introduzir a chave manualmente. Os espaços são só para facilitar a
        leitura.
      </p>
      <div className={a.secretRow}>
        <code id={ids.secret} className={a.secret} translate="no">
          {groupSecret(state.secret)}
        </code>
        {enhanced && onCopy ? (
          <Button
            variant="secondary"
            className={a.copy}
            aria-label="Copiar a chave"
            onClick={() => onCopy(state.secret)}
          >
            Copiar
          </Button>
        ) : null}
      </div>
      {href ? (
        <p>
          <a className={styles.link} href={href}>
            Abrir na aplicação de autenticação
          </a>
        </p>
      ) : null}

      <form action={action} noValidate className={`${styles.form} ${a.confirm}`}>
        <GeneralAlert message={state.message} />
        <input type="hidden" name="intent" value="confirm" autoComplete="off" />
        <input type="hidden" name="secret" value={state.secret} autoComplete="off" />
        {href ? <input type="hidden" name="uri" value={href} autoComplete="off" /> : null}
        <div className={styles.field}>
          <label className={styles.label} htmlFor={ids.input}>
            Código de 6 dígitos
          </label>
          <input
            id={ids.input}
            className={`${styles.input} ${styles.code}`}
            name="code"
            type="text"
            inputMode="numeric"
            autoComplete="one-time-code"
            autoCapitalize="none"
            spellCheck={false}
            required
            aria-invalid={state.codeError ? true : undefined}
            aria-describedby={[ids.hint, state.codeError ? ids.error : null].filter(Boolean).join(" ")}
          />
          <p id={ids.hint} className={styles.hint}>
            Depois de adicionar a conta, a aplicação mostra um código novo a cada 30 segundos.
          </p>
          {state.codeError ? (
            <p id={ids.error} role="alert" className={styles.fieldError}>
              {state.codeError}
            </p>
          ) : null}
        </div>
        <Button type="submit" className={styles.submit} aria-disabled={pending || undefined}>
          {pending ? "A ativar…" : "Ativar"}
        </Button>
      </form>
    </div>
  );
}

// ---------------------------------------------------------------- passo 2

type CodesProps = {
  codes: readonly string[];
  enhanced: boolean;
  acknowledged: boolean;
  onAcknowledge?: (v: boolean) => void;
  onCopy?: (text: string) => void;
  onDownload?: () => void;
};

/** Códigos de recuperação. Com JavaScript, "Continuar" fica desligado até marcar a caixa. */
export function CodesStep({ codes, enhanced, acknowledged, onAcknowledge, onCopy, onDownload }: CodesProps) {
  return (
    <section className={styles.page} aria-labelledby={ids.codesTitle}>
      <p className={styles.eyebrow}>Passo 2 de 2</p>
      <h1 id={ids.codesTitle} tabIndex={-1} className={`${styles.title} ${a.title}`}>
        Guarde os códigos de recuperação
      </h1>
      <p className={styles.lead}>
        A verificação em dois passos está ativa. Se perder o acesso à aplicação, cada código abaixo permite entrar
        uma vez.
      </p>
      <div className={`${styles.card} ${a.codesCard}`}>
        <p className={a.warning}>
          <strong>Só os verá esta vez.</strong> Cada código serve uma vez.
        </p>
        <ol className={a.codes} aria-label="Códigos de recuperação" translate="no">
          {codes.map((c) => (
            <li key={c}>
              <code>{c}</code>
            </li>
          ))}
        </ol>
        {enhanced && onCopy && onDownload ? (
          <div className={a.tools}>
            <Button variant="secondary" onClick={() => onCopy(codes.join("\n"))}>
              Copiar todos
            </Button>
            <Button variant="secondary" onClick={onDownload}>
              Descarregar .txt
            </Button>
          </div>
        ) : (
          <p className={styles.hint}>Selecione os códigos e guarde-os num gestor de palavras-passe ou em papel.</p>
        )}
        <form action={continuarAction} className={`${styles.form} ${a.ack}`}>
          <div className={a.check}>
            <input
              id="ativar-guardei"
              type="checkbox"
              name="guardei"
              value="sim"
              required
              onChange={(e) => onAcknowledge?.(e.currentTarget.checked)}
            />
            <label htmlFor="ativar-guardei">Guardei os códigos em local seguro</label>
          </div>
          <Button type="submit" className={styles.submit} disabled={enhanced && !acknowledged}>
            Continuar
          </Button>
        </form>
      </div>
    </section>
  );
}

/** Recarregar depois da ativação (ou voltar aqui com o 2FA feito): os códigos nunca se repetem. */
export function DoneView() {
  return (
    <section className={styles.page} aria-labelledby="ativar-feito">
      <p className={styles.eyebrow}>Verificação em dois passos</p>
      <h1 id="ativar-feito" className={`${styles.title} ${a.title}`}>
        A verificação já está ativa
      </h1>
      <p className={styles.lead}>
        Os códigos já foram apresentados. Por segurança, não voltam a ser mostrados.
      </p>
      <p className={styles.aside}>
        <a className={styles.link} href="/painel">
          Ir para o painel
        </a>
      </p>
    </section>
  );
}

// ---------------------------------------------------------------- fluxo

function Flow({ done, logout }: { done: boolean; logout: React.ReactNode }) {
  const [state, action, pending] = useActionState(ativarAction, ATIVAR_INITIAL);
  const [acknowledged, setAcknowledged] = useState(false);
  const enhanced = useEnhanced();
  const toast = useToast();

  useEffect(() => {
    const id = ativarFocusId(state);
    if (id) document.getElementById(id)?.focus();
  }, [state]);

  const copy = (text: string) => {
    navigator.clipboard.writeText(text).then(
      () => toast.show({ title: "Copiado", tone: "success" }),
      () => toast.show({ title: "Não foi possível copiar", description: "Selecione o texto e copie-o.", tone: "error" }),
    );
  };

  // Os códigos (no estado desta página) têm prioridade; depois, o 2FA já feito.
  if (state.step === "codes") {
    const download = () => {
      const url = URL.createObjectURL(new Blob([codesText(state.codes)], { type: "text/plain;charset=utf-8" }));
      const link = document.createElement("a");
      link.href = url;
      link.download = "ptmarket-codigos-de-recuperacao.txt";
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 0);
      toast.show({ title: "Ficheiro descarregado", tone: "success" });
    };
    return (
      <CodesStep
        codes={state.codes}
        enhanced={enhanced}
        acknowledged={acknowledged}
        onAcknowledge={setAcknowledged}
        onCopy={copy}
        onDownload={download}
      />
    );
  }
  if (done) return <DoneView />;

  return (
    <div className={`${styles.page} ${styles.auth}`}>
      <section aria-labelledby={ids.startTitle}>
        <Intro />
        <div className={styles.aside}>{logout}</div>
      </section>
      <div className={styles.card}>
        {state.step === "key" ? (
          <KeyFields state={state} action={action} pending={pending} enhanced={enhanced} onCopy={copy} />
        ) : (
          <StartFields state={state} action={action} pending={pending} />
        )}
      </div>
    </div>
  );
}

/** `done`: a sessão já tem o 2FA. `logout`: formulário de servidor para terminar sessão. */
export function AtivarFlow({ done, logout }: { done: boolean; logout: React.ReactNode }) {
  return (
    <ToastProvider>
      <Flow done={done} logout={logout} />
    </ToastProvider>
  );
}
