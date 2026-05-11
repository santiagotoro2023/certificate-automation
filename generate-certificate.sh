#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [--nginx]

  - Fragt Domain und Initialen
  - Erstellt Let's Encrypt Wildcard-Zertifikat via Certbot DNS-01
  - Backup in ~/wildcard.<domain>-<DD>-<MM>-<YYYY>-<INITIALEN>/
  --nginx  Zusätzlich in Nginx-Pfade deployen + reload
EOF
}

NGINX_MODE=0
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
[[ "${1:-}" == "--nginx" ]] && NGINX_MODE=1

# ---------------------------------------------------------------------------
# Echten User ermitteln (funktioniert auch bei sudo bash)
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
[[ -z "$REAL_HOME" ]] && { echo "ERROR: Home für '$REAL_USER' nicht gefunden." >&2; exit 1; }

# ---------------------------------------------------------------------------
# Eingaben
read -rp "Domain (ohne *., z.B. example.ch): " DOMAIN
DOMAIN="${DOMAIN// /}"
[[ -z "$DOMAIN" ]] && { echo "ERROR: Domain leer." >&2; exit 1; }

read -rp "Initialen (z.B. ST): " INITIALS
INITIALS="${INITIALS// /}"
[[ -z "$INITIALS" ]] && { echo "ERROR: Initialen leer." >&2; exit 1; }

BACKUP_DIR="${REAL_HOME}/wildcard.${DOMAIN}-$(date +%d-%m-%Y)-${INITIALS}"
mkdir -p "$BACKUP_DIR"
echo "Backup-Verzeichnis: $BACKUP_DIR (User: $REAL_USER)"

# ---------------------------------------------------------------------------
# Certbot — stdin explizit ans Terminal binden damit --nginx Flag nicht reinläuft
echo "Starte Certbot für *.${DOMAIN} (DNS-01, manual)..."
certbot certonly \
  --manual \
  --preferred-challenges dns \
  -d "${DOMAIN}" \
  -d "*.${DOMAIN}" \
  < /dev/tty

LIVE_DIR="/etc/letsencrypt/live/${DOMAIN}"
echo "Certbot OK. Kopiere Dateien aus ${LIVE_DIR} ..."

# ---------------------------------------------------------------------------
# cp -L: Symlinks dereferenzieren → echte Dateien kopieren
cp -L "${LIVE_DIR}/fullchain.pem" "${BACKUP_DIR}/fullchain.pem"
cp -L "${LIVE_DIR}/chain.pem"     "${BACKUP_DIR}/chain.pem"
cp -L "${LIVE_DIR}/cert.pem"      "${BACKUP_DIR}/cert.pem"
cp -L "${LIVE_DIR}/privkey.pem"   "${BACKUP_DIR}/privkey.pem"

# Owner + Perms
chown "${REAL_USER}:" "${BACKUP_DIR}" \
  "${BACKUP_DIR}/fullchain.pem" \
  "${BACKUP_DIR}/chain.pem" \
  "${BACKUP_DIR}/cert.pem" \
  "${BACKUP_DIR}/privkey.pem"
chmod 700 "${BACKUP_DIR}"
chmod 644 "${BACKUP_DIR}/fullchain.pem" "${BACKUP_DIR}/chain.pem" "${BACKUP_DIR}/cert.pem"
chmod 600 "${BACKUP_DIR}/privkey.pem"

# ---------------------------------------------------------------------------
# Konsistenzcheck — Key-Typ-agnostisch via pubkey_extract()
pubkey_extract() {
  local file="$1" outfile="$2" type="$3"
  local header
  header=$(head -1 "$file")

  if [[ "$type" == "cert" ]]; then
    openssl x509 -noout -pubkey -in "$file" > "$outfile" 2>/dev/null
  else
    # PKCS#8 EC ("BEGIN PRIVATE KEY") → openssl ec -pubout
    # Legacy EC  ("BEGIN EC PRIVATE KEY") → openssl ec -pubout
    # RSA        ("BEGIN RSA PRIVATE KEY" / "BEGIN PRIVATE KEY") → openssl rsa -pubout
    if [[ "$header" == *"EC PRIVATE KEY"* ]]; then
      openssl ec -pubout -in "$file" > "$outfile" 2>/dev/null
    elif [[ "$header" == *"PRIVATE KEY"* ]]; then
      # Versuche ec zuerst (PKCS#8 EC), dann rsa
      if ! openssl ec -pubout -in "$file" > "$outfile" 2>/dev/null || [[ ! -s "$outfile" ]]; then
        openssl rsa -pubout -in "$file" > "$outfile" 2>/dev/null
      fi
    fi
  fi
}

echo "Prüfe ob fullchain und privkey zusammengehören..."
TMP_FC=$(mktemp)
TMP_PK=$(mktemp)
trap 'rm -f "$TMP_FC" "$TMP_PK"' EXIT

pubkey_extract "${BACKUP_DIR}/fullchain.pem" "$TMP_FC" "cert"
pubkey_extract "${BACKUP_DIR}/privkey.pem"   "$TMP_PK" "key"

[[ ! -s "$TMP_FC" ]] && { echo "ERROR: Konnte Public Key aus fullchain.pem nicht lesen." >&2; exit 1; }
[[ ! -s "$TMP_PK" ]] && { echo "ERROR: Konnte Public Key aus privkey.pem nicht lesen." >&2; exit 1; }

if ! diff -q "$TMP_FC" "$TMP_PK" > /dev/null 2>&1; then
  echo "FEHLER: fullchain.pem und privkey.pem passen NICHT zusammen!" >&2
  exit 1
fi

echo "OK: Zertifikat und Key passen zusammen."
echo "Zertifikate liegen in: ${BACKUP_DIR}"

# ---------------------------------------------------------------------------
# Nginx-Deployment (optional)
if [[ "$NGINX_MODE" -eq 1 ]]; then
  echo "Nginx-Deployment aktiviert."

  read -rp "Nginx fullchain Zielpfad: " NGINX_FULLCHAIN < /dev/tty
  read -rp "Nginx privkey  Zielpfad: " NGINX_PRIVKEY < /dev/tty
  [[ -z "$NGINX_FULLCHAIN" || -z "$NGINX_PRIVKEY" ]] && { echo "ERROR: Pfade leer." >&2; exit 1; }

  mkdir -p "$(dirname "$NGINX_FULLCHAIN")" "$(dirname "$NGINX_PRIVKEY")"
  cp "${BACKUP_DIR}/fullchain.pem" "$NGINX_FULLCHAIN"
  cp "${BACKUP_DIR}/privkey.pem"   "$NGINX_PRIVKEY"
  chown root:root "$NGINX_FULLCHAIN" "$NGINX_PRIVKEY"
  chmod 644 "$NGINX_FULLCHAIN"
  chmod 600 "$NGINX_PRIVKEY"

  echo "Nginx Files:"
  echo "  ssl_certificate     ${NGINX_FULLCHAIN};"
  echo "  ssl_certificate_key ${NGINX_PRIVKEY};"

  echo "Teste nginx-Konfiguration..."
  if nginx -t; then
    read -rp "nginx neu laden? [y/N]: " RELOAD < /dev/tty
    [[ "${RELOAD}" =~ ^[Yy]$ ]] && systemctl reload nginx && echo "nginx reload OK." || echo "nginx reload übersprungen."
  else
    echo "ERROR: nginx -t fehlgeschlagen, reload abgebrochen." >&2
    exit 1
  fi
fi

echo "Fertig."
