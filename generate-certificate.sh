#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [--nginx]

Interaktiv:
  - fragt Domain (z.B. example.ch)
  - fragt Initialen (z.B. ST)
  - erstellt Let's Encrypt Wildcard-Zertifikat via Certbot DNS-01
  - legt Ordner im HOME des aufrufenden Users an:
      wildcard.<domain>-<DD>-<MM>-<YYYY>-<INITIALEN>/
    und kopiert certs dorthin (korrekte Owner/Perms)

Optional:
  --nginx
    - fragt Nginx fullchain-Zielpfad
    - fragt Nginx privkey-Zielpfad
    - kopiert aus Backup-Ordner nach Nginx-Pfaden und setzt Owner/Perms
EOF
}

NGINX_MODE=0
if [[ "${1:-}" == "--help" ]]; then
  usage
  exit 0
elif [[ "${1:-}" == "--nginx" ]]; then
  NGINX_MODE=1
fi

# Echten aufrufenden User ermitteln (auch bei sudo bash)
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
if [[ -z "$REAL_HOME" ]]; then
  echo "Konnte Home-Verzeichnis für User '$REAL_USER' nicht ermitteln." >&2
  exit 1
fi

# 1) Eingaben abfragen
read -rp "Domain (ohne *., z.B. example.ch): " DOMAIN
DOMAIN="${DOMAIN## }"; DOMAIN="${DOMAIN%% }"
if [[ -z "$DOMAIN" ]]; then
  echo "Domain darf nicht leer sein." >&2
  exit 1
fi

read -rp "Initialen (z.B. ST): " INITIALS
INITIALS="${INITIALS## }"; INITIALS="${INITIALS%% }"
if [[ -z "$INITIALS" ]]; then
  echo "Initialen dürfen nicht leer sein." >&2
  exit 1
fi

DATE_DD=$(date +%d)
DATE_MM=$(date +%m)
DATE_YYYY=$(date +%Y)

BACKUP_DIR="${REAL_HOME}/wildcard.${DOMAIN}-${DATE_DD}-${DATE_MM}-${DATE_YYYY}-${INITIALS}"
mkdir -p "$BACKUP_DIR"

echo "Backup-Verzeichnis: $BACKUP_DIR (User: $REAL_USER)"

# 2) Certbot Wildcard via DNS-01
echo "Starte Certbot für *.${DOMAIN} (DNS-01, manual)..."
certbot certonly \
  --manual \
  --preferred-challenges dns \
  -d "${DOMAIN}" \
  -d "*.${DOMAIN}"

echo "Certbot abgeschlossen. Hole Dateien aus /etc/letsencrypt/live/${DOMAIN}"

LIVE_DIR="/etc/letsencrypt/live/${DOMAIN}"

# 3) Cert-Dateien ins Backup-Verzeichnis kopieren
cp -L "${LIVE_DIR}/fullchain.pem" "${BACKUP_DIR}/fullchain.pem"
cp -L "${LIVE_DIR}/chain.pem"     "${BACKUP_DIR}/chain.pem"
cp -L "${LIVE_DIR}/cert.pem"      "${BACKUP_DIR}/cert.pem"
cp -L "${LIVE_DIR}/privkey.pem"   "${BACKUP_DIR}/privkey.pem"

# Owner = aufrufender User, Perms: privkey nur für Owner, rest world-readable
chown "${REAL_USER}:" \
  "${BACKUP_DIR}/fullchain.pem" \
  "${BACKUP_DIR}/chain.pem" \
  "${BACKUP_DIR}/cert.pem" \
  "${BACKUP_DIR}/privkey.pem"
chown "${REAL_USER}:" "${BACKUP_DIR}"

chmod 700 "${BACKUP_DIR}"
chmod 600 "${BACKUP_DIR}/privkey.pem"
chmod 644 "${BACKUP_DIR}/fullchain.pem" "${BACKUP_DIR}/chain.pem" "${BACKUP_DIR}/cert.pem"

# 4) Konsistenzcheck (Public Key Fingerprint, RSA- und EC-kompatibel)
echo "Prüfe, ob fullchain und privkey zusammengehören..."
FC_MD5=$(openssl x509 -noout -pubkey -in "${BACKUP_DIR}/fullchain.pem" | openssl md5 | awk '{print $2}')
PK_MD5=$(openssl pkey -noout -pubout  -in "${BACKUP_DIR}/privkey.pem"  | openssl md5 | awk '{print $2}' || true)

if [[ -z "${PK_MD5}" ]] || [[ "${FC_MD5}" != "${PK_MD5}" ]]; then
  echo "FEHLER: fullchain.pem und privkey.pem passen nicht zusammen!" >&2
  echo "FC_MD5=${FC_MD5}, PK_MD5=${PK_MD5}" >&2
  exit 1
fi

echo "OK: Zertifikat und Key passen zusammen."
echo "Zertifikate liegen in: ${BACKUP_DIR}"

# 5) Optional: Nginx-Deployment
if [[ "${NGINX_MODE}" -eq 1 ]]; then
  echo "Nginx-Deployment aktiviert (--nginx)."

  read -rp "Nginx fullchain Zielpfad (z.B. /etc/nginx/ssl/certs/wildcardexample-fullchain.pem): " NGINX_FULLCHAIN
  read -rp "Nginx privkey Zielpfad (z.B. /etc/nginx/ssl/keys/wildcardexample-privkey.pem): " NGINX_PRIVKEY

  if [[ -z "${NGINX_FULLCHAIN}" || -z "${NGINX_PRIVKEY}" ]]; then
    echo "Nginx-Pfade dürfen nicht leer sein." >&2
    exit 1
  fi

  mkdir -p "$(dirname "${NGINX_FULLCHAIN}")" "$(dirname "${NGINX_PRIVKEY}")"

  cp "${BACKUP_DIR}/fullchain.pem" "${NGINX_FULLCHAIN}"
  cp "${BACKUP_DIR}/privkey.pem"   "${NGINX_PRIVKEY}"

  chown root:root "${NGINX_FULLCHAIN}" "${NGINX_PRIVKEY}"
  chmod 644 "${NGINX_FULLCHAIN}"
  chmod 600 "${NGINX_PRIVKEY}"

  echo "Nginx Files geschrieben:"
  echo "  ssl_certificate     ${NGINX_FULLCHAIN};"
  echo "  ssl_certificate_key ${NGINX_PRIVKEY};"

  echo "Teste nginx-Konfiguration..."
  if nginx -t; then
    read -rp "nginx neu laden? [y/N]: " RELOAD
    if [[ "${RELOAD}" =~ ^[Yy]$ ]]; then
      systemctl reload nginx
      echo "nginx reload ausgeführt."
    else
      echo "nginx reload übersprungen."
    fi
  else
    echo "nginx -t fehlgeschlagen, reload NICHT ausgeführt." >&2
    exit 1
  fi
fi

echo "Fertig."
