# backup-shipper (épico 05/11): envia a fila local de backups (já cifrada e assinada pelo contentor do Postgres) para
# a Storage Box por sftp. Imagem mínima: Debian 13 slim (a mesma base da imagem oficial do Postgres) + cliente OpenSSH
# (sftp; ssh-keygen -Y verify para as assinaturas). Nada do Postgres, nem wal-g nem gpg. Sem dependências fora do
# Debian; openssh-client sem versão fixada de propósito (segue as atualizações de segurança do Debian, como no
# infra/postgres/Dockerfile). --no-install-recommends: sem xauth nem agentes.
# Os scripts vêm de infra/backup (montado só de leitura em /opt/ptm-backup pelo compose).
# Utilizador 10001 (não root); o compose junta o grupo 999 (postgres) para ler e apagar a fila.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-client \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd -g 10001 ptmship \
 && useradd -u 10001 -g 10001 -M -d /nonexistent -s /usr/sbin/nologin ptmship
USER 10001:10001
ENV HOME=/tmp
ENTRYPOINT ["/bin/bash", "/opt/ptm-backup/ship.sh"]
