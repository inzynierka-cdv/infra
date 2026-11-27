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
PROJECT_ID=${project_id}
BUCKET_NAME=${bucket_name}
SUBSCRIPTION=${subscription}
EOF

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
# Tylko gdy sa juz tagi od CI; przy pierwszym starcie kontenery uruchomi pierwszy deploy.
COMPOSE_FILE="$DEPLOY_DIR/$VM_NAME/compose.yml"
if [ -f "$COMPOSE_FILE" ] && [ -s "$CONFIG_DIR/tags.env" ]; then
  log "Uruchamiam kontenery z $COMPOSE_FILE"
  docker compose -f "$COMPOSE_FILE" --env-file "$CONFIG_DIR/tags.env" up -d
else
  log "Brak $COMPOSE_FILE lub tagow - kontenery wystartuje pierwszy deploy z CI"
fi
