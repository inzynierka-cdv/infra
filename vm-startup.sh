#!/bin/bash
# Startup script VM-ki - szablon renderowany przez Terraform (templatefile).
# Wartosci w postaci dolar+klamra wstawia Terraform; zmienne basha zapisujemy jako $NAZWA (bez klamer).
# Uruchamia sie przy KAZDYM starcie VM-ki, wiec kazdy krok musi byc idempotentny.
set -euo pipefail

VM_NAME="${vm_name}"
REGISTRY_HOST="${registry_host}"
DEPLOY_REPO_URL="${deploy_repo_url}"
DEPLOY_DIR="/opt/deploy"
CONFIG_DIR="/etc/app"

log() { echo "[startup] $*"; }

# --- 1. Docker + plugin compose (tylko jesli jeszcze nie ma) -----------------
if ! command -v docker >/dev/null 2>&1; then
  log "Instaluje Dockera"
  apt-get update
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
fi

if ! command -v git >/dev/null 2>&1; then
  log "Instaluje gita"
  apt-get update
  apt-get install -y git
fi

# --- 2. Docker -> Artifact Registry ------------------------------------------
# gcloud jako credential helper; tozsamosc = service account VM-ki (bez kluczy)
gcloud auth configure-docker "$REGISTRY_HOST" --quiet

# --- 3. Konfiguracja aplikacji (wlasciciel: Terraform) ------------------------
# Nadpisywana przy kazdym starcie - zrodlem prawdy sa wartosci z Terraforma.
mkdir -p "$CONFIG_DIR"
cat > "$CONFIG_DIR/config.env" <<EOF
VM_NAME=${vm_name}
PROJECT_ID=${project_id}
BUCKET_NAME=${bucket_name}
SUBSCRIPTION=${subscription}
COMMANDS_SUBSCRIPTION=${commands_subscription}
INGEST_COMMANDS_SUBSCRIPTION=${ingest_commands_subscription}
REGISTRY=${registry_url}
PUBLIC_HOST=${public_host}
GOOGLE_CLIENT_ID=${google_client_id}
EOF

# --- 3a. Sekrety (kazdy generowany raz) ---------------------------------------
# Istniejacych nie nadpisujemy - zmiana hasla po starcie Postgresa odcielaby aplikacje od bazy.
# Brakujace (np. nowy klucz dopisany tutaj) sa dopisywane przy kolejnym starcie.
# Uwaga: znikaja razem z dyskiem przy odtworzeniu VM-ki (MVP; docelowo Secret Manager).
umask 077
touch "$CONFIG_DIR/secrets.env"
for key in POSTGRES_PASSWORD INGEST_API_TOKEN JWT_SECRET; do
  if ! grep -q "^$key=" "$CONFIG_DIR/secrets.env"; then
    log "Generuje sekret $key"
    echo "$key=$(openssl rand -hex 32)" >> "$CONFIG_DIR/secrets.env"
  fi
done
umask 022

# --- 3b. Sekrety wspolne z Secret Managera (wlasciciel: Terraform) ------------
# Haslo roli tylko do odczytu musi byc takie samo na vm-api (pgAdmin) i vm-loader (Postgres), wiec pochodzi
# z Secret Managera, a nie z openssl. Nadpisujemy je przy kazdym starcie. Nazwa sekretu to klucz w secrets.env
# malymi literami z myslnikami: pg-reader-password -> PG_READER_PASSWORD. Lista sekretow tej VM-ki jest z Terraforma.
umask 077
for secret in ${shared_secrets}; do
  key="$(echo "$secret" | tr 'a-z-' 'A-Z_')"
  if value="$(gcloud secrets versions access latest --secret="$secret" 2>/dev/null)" && [ -n "$value" ]; then
    sed -i "/^$key=/d" "$CONFIG_DIR/secrets.env"
    echo "$key=$value" >> "$CONFIG_DIR/secrets.env"
    log "Pobralem $key z Secret Managera"
  else
    # np. API Secret Managera jeszcze nie wlaczone albo brak roli: reszta startu idzie dalej
    log "Nie udalo sie pobrac sekretu $secret - $key bez zmian"
  fi
done
umask 022

# --- 4. Tagi obrazow (wlasciciel: CI przez deploy.sh) -------------------------
# Tylko tworzymy pusty plik, jesli go nie ma - NIGDY nie nadpisujemy tagow z CI.
touch "$CONFIG_DIR/tags.env"

# --- 5. Repo deploy (compose, nginx, deploy.sh) -------------------------------
if [ -z "$DEPLOY_REPO_URL" ]; then
  log "Brak deploy_repo_url - pomijam repo deploy i start kontenerow"
  exit 0
fi

if [ -d "$DEPLOY_DIR/.git" ]; then
  git -C "$DEPLOY_DIR" pull --ff-only || log "git pull nie powiodl sie - zostaje obecna wersja"
else
  git clone "$DEPLOY_REPO_URL" "$DEPLOY_DIR"
fi

# --- 6. Start kontenerow ------------------------------------------------------
# deploy.sh bez argumentow przywraca serwisy z tagami z tags.env (logika startu w jednym miejscu).
# Przy pierwszym starcie tagow nie ma - kontenery uruchomi pierwszy deploy z CI.
if [ -f "$DEPLOY_DIR/$VM_NAME/compose.yaml" ]; then
  log "Przywracam kontenery przez deploy.sh"
  "$DEPLOY_DIR/deploy.sh" || log "deploy.sh zakonczyl sie bledem"
else
  log "Brak $DEPLOY_DIR/$VM_NAME/compose.yaml - na tej VM-ce nic nie wdrazamy"
fi
