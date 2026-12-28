terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
  
  backend "gcs" {
    bucket = "inzynierka-cdv-tfstate"
    prefix = "inzynierka-cdv/prod"
  }
}

# ---------------------------------------------------------------------------
# Zmienne
# ---------------------------------------------------------------------------

variable "project_id" {
  description = "ID projektu GCP"
  type        = string
}

variable "repository_id" {
  description = "ID Artifact Repository"
  type        = string
}

variable "deploy_repo_url" {
  description = "URL publicznego repo deploy (compose, nginx, deploy.sh); pusty = startup script pomija klonowanie"
  type        = string
  default     = ""
}

variable "region" {
  description = "Domyslny region dla zasobow regionalnych"
  type        = string
  default     = "europe-central2"
}

variable "zone" {
  description = "Domyslna strefa dla zasobow strefowych (VM)"
  type        = string
  default     = "europe-central2-a"
}

variable "ingest_schedule_enabled" {
  description = "Tworz zadania Cloud Scheduler dla ingesta. Przy pierwszym wdrozeniu ustaw false do usuniecia crona."
  type        = bool
  default     = true
}

variable "google_client_id" {
  description = "Client ID OAuth (Google Cloud Console) dla logowania Google w backendzie; jawny, nie sekret. Pusty = logowanie Google wylaczone"
  type        = string
  default     = ""
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# ---------------------------------------------------------------------------
# Konfiguracja VM-ek (locals, bo to nie jest wejscie z zewnatrz)
# ---------------------------------------------------------------------------

locals {
  vms = {
    ingest = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = true
    }
    loader = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = true # MVP: otwarty jak reszta; docelowo tylko prywatne IP (wyjscie przez Cloud NAT / PGA)
    }
    api = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = true
    }
  }

  # Zakres, z ktorego przychodzi ruch IAP TCP forwarding (SSH przez IAP).
  # Zrodlo: dokumentacja Google Cloud IAP, "Using IAP for TCP forwarding".
  iap_tcp_forwarding_range = "35.235.240.0/20"

  # API, ktore musza byc wlaczone w projekcie
  apis = toset([
    "compute.googleapis.com",          # VM-ki, siec, firewall
    "iam.googleapis.com",              # service accounty
    "iamcredentials.googleapis.com",   # podpisywanie signed URL przez IAM (signBlob)
    "storage.googleapis.com",          # bucket
    "pubsub.googleapis.com",           # topic + subskrypcja
    "iap.googleapis.com",              # SSH przez IAP
    "artifactregistry.googleapis.com", # Artifact registry
    "sts.googleapis.com",              # Workload Identity Federation (GitHub Actions -> GCP)
    "aiplatform.googleapis.com",       # Vertex AI (ekstrakcja faktow z naborow przez Gemini)
    "cloudscheduler.googleapis.com",   # Cloud Scheduler (komendy ingesta i loadera)
    "logging.googleapis.com",          # Cloud Logging (logi kontenerow przez sterownik gcplogs)
    "secretmanager.googleapis.com",    # Secret Manager (haslo pgAdmina i roli tylko do odczytu)
  ])

  # Wspolny cykl co 6 h (UTC). Dwa przebiegi stron rozdziela odswiezenie listy adresow.
  ingest_commands = {
    xlsx          = { source = "xlsx", schedule = "0 */6 * * *" }
    portal        = { source = "portal", schedule = "20 */6 * * *" }
    feng          = { source = "feng", schedule = "40 */6 * * *" }
    call_page     = { source = "call_page", schedule = "10 1,7,13,19 * * *" }
    call_page_2   = { source = "call_page", schedule = "10 2,8,14,20 * * *" }
    call_document = { source = "call_document", schedule = "10 3,9,15,21 * * *" }
  }

  # Po listach i obu przebiegach stron
  # loader aktualizuje listy adresow. Ostatnie odswiezenie publikuje wyniki ekstrakcji.
  loader_commands = {
    refresh_marts     = { cmd = "refresh_marts", schedule = "55 */6 * * *" }
    refresh_pages     = { cmd = "refresh_marts", schedule = "55 1,2,7,8,13,14,19,20 * * *" }
    refresh_documents = { cmd = "refresh_marts", schedule = "15 4,10,16,22 * * *" }
    extract_calls     = { cmd = "extract_calls", schedule = "35 4,10,16,22 * * *" }
    refresh_facts     = { cmd = "refresh_marts", schedule = "45 5,11,17,23 * * *" }
  }

  # Organizacja GitHub, z ktorej pipeline'y moga wdrazac (Workload Identity Federation)
  github_owner = "inzynierka-cdv"
}

# Wartosci liczone z zasobow, uzywane w startup scripcie i outputach
locals {
  registry_url = "${google_artifact_registry_repository.apps.location}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.apps.repository_id}"

  nip_io_hosts = {
    for k, ip in google_compute_address.public :
    k => "${replace(ip.address, ".", "-")}.nip.io"
  }
}

# ---------------------------------------------------------------------------
# API projektu
# ---------------------------------------------------------------------------

resource "google_project_service" "apis" {
  for_each = local.apis
  service  = each.value

  # nie wylaczaj API przy terraform destroy (moglby to zepsuc inne rzeczy w projekcie)
  disable_on_destroy = false
}

# ---------------------------------------------------------------------------
# Siec
# ---------------------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = "inz-vpc"
  auto_create_subnetworks = false

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "main" {
  name                     = "inz-subnet"
  ip_cidr_range            = "10.0.1.0/24"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  private_ip_google_access = true # PGA: dostep do *.googleapis.com bez publicznego IP
}

# Cloud Router jest tu tylko "nosnikiem" konfiguracji Cloud NAT
resource "google_compute_router" "router" {
  name    = "inz-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name   = "inz-nat"
  router = google_compute_router.router.name
  region = google_compute_router.router.region

  # Google sam przydziela publiczne IP dla NAT-a
  nat_ip_allocate_option = "AUTO_ONLY"

  # NAT dla wszystkich subnetow; VM-ki z wlasnym publicznym IP i tak go nie uzywaja
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ---------------------------------------------------------------------------
# Firewall (ingress domyslnie zablokowany - ponizej tylko wyjatki)
# MVP: jedna szeroka regula dla wszystkich VM-ek; zawezamy w kolejnych iteracjach (zob. TODO.md)
# ---------------------------------------------------------------------------

# 22: SSH (OS Login; IAP tez dziala, bo jego zakres miesci sie w 0.0.0.0/0)
# 80/443: nginx + certbot na ingest/api; 8080: loader (compose mapuje 8080 -> 8000 w kontenerze)
resource "google_compute_firewall" "allow_mvp" {
  name          = "allow-mvp"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"]

  allow {
    protocol = "tcp"
    ports    = ["22", "80", "443", "8080"]
  }
}

# Postgres loadera dla pgAdmina z vm-api. source_tags dziala tylko dla ruchu z wewnetrznych adresow VPC,
# wiec port 5432 nadal nie jest dostepny z internetu (allow-mvp go nie otwiera).
resource "google_compute_firewall" "allow_pg_api_to_loader" {
  name        = "allow-pg-api-to-loader"
  network     = google_compute_network.vpc.id
  direction   = "INGRESS"
  source_tags = ["api"]
  target_tags = ["loader"]

  allow {
    protocol = "tcp"
    ports    = ["5432"]
  }
}

# ---------------------------------------------------------------------------
# Statyczne publiczne IP (tylko VM-ki z public_ip = true)
# Nie zmienia sie przy odtworzeniu VM-ki - wazne dla DNS (nip.io) i certyfikatu.
# ---------------------------------------------------------------------------

resource "google_compute_address" "public" {
  for_each = { for k, v in local.vms : k => v if v.public_ip }

  name   = "ip-${each.key}"
  region = var.region

  depends_on = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# Service accounty (osobne konto dla kazdej VM-ki)
# ---------------------------------------------------------------------------

resource "google_service_account" "vm" {
  for_each = local.vms

  account_id   = "sa-${each.key}"
  display_name = "Service account dla vm-${each.key}"

  depends_on = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "landing" {
  name     = "${var.project_id}-landing" # nazwa bucketa musi byc unikalna globalnie
  location = var.region

  uniform_bucket_level_access = true       # tylko IAM, bez ACL na obiektach
  public_access_prevention    = "enforced" # bucket nigdy nie bedzie publiczny

  # pozwala na terraform destroy nawet gdy w buckecie sa pliki (wygodne na etapie testow)
  force_destroy = true

  # CORS: przegladarka wysyla plik prosto do GCS (signed URL), z innej domeny niz bucket
  cors {
    origin          = ["*"] # TODO: zawezic do domeny frontendu
    method          = ["PUT"]
    response_header = ["Content-Type"]
    max_age_seconds = 3600
  }

  depends_on = [google_project_service.apis]
}

# Service agent Cloud Storage - konto Google'a, ktore publikuje notyfikacje bucketa
data "google_storage_project_service_account" "gcs" {
  depends_on = [google_project_service.apis]
}

# Bucket -> Pub/Sub: event przy kazdym nowym pliku
resource "google_storage_notification" "landing" {
  bucket         = google_storage_bucket.landing.name
  topic          = google_pubsub_topic.landing.id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]

  # service agent musi miec prawo publikowania ZANIM powstanie notyfikacja
  depends_on = [google_pubsub_topic_iam_member.gcs_publisher]
}

# ---------------------------------------------------------------------------
# Pub/Sub
# ---------------------------------------------------------------------------

resource "google_pubsub_topic" "landing" {
  name = "landing"

  depends_on = [google_project_service.apis]
}

resource "google_pubsub_subscription" "loader" {
  name  = "landing-loader"
  topic = google_pubsub_topic.landing.id

  ack_deadline_seconds = 60 # loader ma 60 s na potwierdzenie, inaczej wiadomosc wroci
}

# Osobna kolejka, zeby ingest i loader nie odbieraly sobie nawzajem komend.
resource "google_pubsub_topic" "ingest_commands" {
  name = "ingest-commands"

  depends_on = [google_project_service.apis]
}

resource "google_pubsub_subscription" "ingest_commands" {
  name  = "ingest-commands"
  topic = google_pubsub_topic.ingest_commands.id

  ack_deadline_seconds       = 600
  message_retention_duration = "21600s" # jeden cykl

  retry_policy {
    minimum_backoff = "60s"
    maximum_backoff = "600s"
  }

  expiration_policy {
    ttl = ""
  }
}

resource "google_cloud_scheduler_job" "ingest_commands" {
  for_each = var.ingest_schedule_enabled ? local.ingest_commands : {}

  name      = "ingest-${replace(each.key, "_", "-")}"
  region    = var.region
  schedule  = each.value.schedule
  time_zone = "Etc/UTC"

  pubsub_target {
    topic_name = google_pubsub_topic.ingest_commands.id
    data       = base64encode(jsonencode({ cmd = "pull", source = each.value.source }))
  }

  # Przed pierwsza publikacja subskrypcja i dostep musza juz istniec.
  depends_on = [google_project_service.apis, google_pubsub_subscription_iam_member.ingest_commands_subscriber]
}

# Komendy dla loadera ({"cmd": "refresh_marts"}, {"cmd": "extract_calls"}), publikuje je Cloud Scheduler
resource "google_pubsub_topic" "loader_commands" {
  name = "loader-commands"

  depends_on = [google_project_service.apis]
}

resource "google_pubsub_subscription" "loader_commands" {
  name  = "loader-commands"
  topic = google_pubsub_topic.loader_commands.id

  # extract_calls trwa minuty; biblioteka i tak przedluza lease, ale krotki deadline oznaczalby czeste przedluzanie
  ack_deadline_seconds = 600

  # Nieudana komenda (np. 429 z Vertex AI) wraca z backoffem, a nie natychmiast - kazda proba ekstrakcji kosztuje
  retry_policy {
    minimum_backoff = "60s"
    maximum_backoff = "600s"
  }

  # Komenda starsza niz cykl harmonogramu jest bez sensu - kolejna i tak przyjdzie za 6 h
  message_retention_duration = "21600s"

  # Domyslnie subskrypcja bez odbiorcy wygasa po 31 dniach; ta ma zyc zawsze
  expiration_policy {
    ttl = ""
  }
}

resource "google_cloud_scheduler_job" "loader_commands" {
  for_each = local.loader_commands

  name      = "loader-${replace(each.key, "_", "-")}"
  region    = var.region
  schedule  = each.value.schedule
  time_zone = "Etc/UTC"

  pubsub_target {
    topic_name = google_pubsub_topic.loader_commands.id
    data       = base64encode(jsonencode({ cmd = each.value.cmd }))
  }

  depends_on = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# IAM (uprawnienia na poziomie zasobow, zawsze wariant _member)
# ---------------------------------------------------------------------------

# ingest: wgrywanie plikow do bucketa
resource "google_storage_bucket_iam_member" "ingest_creator" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.vm["ingest"].member
}

# loader: czytanie plikow z bucketa
resource "google_storage_bucket_iam_member" "loader_viewer" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.vm["loader"].member
}

# loader: zapis kopii zlych plikow do quarantine/ (+ raport .error.json)
resource "google_storage_bucket_iam_member" "loader_creator" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.vm["loader"].member
}

# Petla zwrotna loader -> ingest: loader po kazdym refresh_marts nadpisuje control/call_page_targets.json
# (URL-e stron otwartych naborow), a ingest go czyta. objectCreator nie wystarcza do nadpisania (nadpisanie
# obiektu wymaga tez storage.objects.delete), a ingest nie ma prawa odczytu. Oba uprawnienia tylko na prefiks
# control/, zeby landing/ zostal niezmienny (warunki IAM wymagaja uniform_bucket_level_access).
locals {
  control_prefix = "projects/_/buckets/${google_storage_bucket.landing.name}/objects/control/"
}

# loader: zapis i nadpisywanie plikow w control/
resource "google_storage_bucket_iam_member" "loader_control_writer" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectUser"
  member = google_service_account.vm["loader"].member

  condition {
    title      = "tylko-control"
    expression = "resource.name.startsWith(\"${local.control_prefix}\")"
  }
}

# ingest: odczyt listy stron naborow z control/
resource "google_storage_bucket_iam_member" "ingest_control_reader" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.vm["ingest"].member

  condition {
    title      = "tylko-control"
    expression = "resource.name.startsWith(\"${local.control_prefix}\")"
  }
}

# loader: odbieranie wiadomosci z subskrypcji
resource "google_pubsub_subscription_iam_member" "loader_subscriber" {
  subscription = google_pubsub_subscription.loader.name
  role         = "roles/pubsub.subscriber"
  member       = google_service_account.vm["loader"].member
}

resource "google_pubsub_subscription_iam_member" "ingest_commands_subscriber" {
  subscription = google_pubsub_subscription.ingest_commands.name
  role         = "roles/pubsub.subscriber"
  member       = google_service_account.vm["ingest"].member
}

# loader: odbieranie komend z Cloud Scheduler
resource "google_pubsub_subscription_iam_member" "loader_commands_subscriber" {
  subscription = google_pubsub_subscription.loader_commands.name
  role         = "roles/pubsub.subscriber"
  member       = google_service_account.vm["loader"].member
}

# loader: wywolania modeli Gemini na Vertex AI. Rola na projekcie, bo modele wydawcy (Gemini) nie sa
# zasobem projektu, na ktorym daloby sie nadac IAM
resource "google_project_iam_member" "ai_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = google_service_account.vm["loader"].member
}

# api: signed URL dziedziczy uprawnienia podpisujacego, wiec api musi moc tworzyc obiekty
resource "google_storage_bucket_iam_member" "api_creator" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.vm["api"].member
}

# api: podpisywanie signed URL przez IAM (signBlob) w imieniu samego siebie - bez pliku z kluczem
resource "google_service_account_iam_member" "api_token_creator" {
  service_account_id = google_service_account.vm["api"].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = google_service_account.vm["api"].member
}

# service agent GCS: publikowanie notyfikacji na topic
resource "google_pubsub_topic_iam_member" "gcs_publisher" {
  topic  = google_pubsub_topic.landing.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs.email_address}"
}

# ---------------------------------------------------------------------------
# Secret Manager: hasla wspolne dla kilku VM-ek (pgAdmin, rola tylko do odczytu w Postgresach)
# Hasla losuje Terraform (zapisane w state), VM-ki pobieraja je w startup scripcie.
# Zespol odczyta je przez: gcloud secrets versions access latest --secret=<nazwa>
# ---------------------------------------------------------------------------

locals {
  # nazwa sekretu => VM-ki, ktore go czytaja
  shared_secrets = {
    "pgadmin-password"   = ["api"]
    "pg-reader-password" = ["api", "loader"]
  }

  secret_readers = merge([
    for name, vms in local.shared_secrets : {
      for vm in vms : "${name}/${vm}" => { secret = name, vm = vm }
    }
  ]...)
}

resource "random_password" "shared" {
  for_each = local.shared_secrets

  length  = 32
  special = false # bez znakow specjalnych: haslo trafia do plikow env i URL-i bez cytowania
}

resource "google_secret_manager_secret" "shared" {
  for_each = local.shared_secrets

  secret_id = each.key

  replication {
    auto {}
  }

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "shared" {
  for_each = local.shared_secrets

  secret      = google_secret_manager_secret.shared[each.key].id
  secret_data = random_password.shared[each.key].result
}

resource "google_secret_manager_secret_iam_member" "readers" {
  for_each = local.secret_readers

  secret_id = google_secret_manager_secret.shared[each.value.secret].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.vm[each.value.vm].member
}

# Logi kontenerow: sterownik gcplogs pisze do Cloud Logging jako konto serwisowe VM-ki.
# Rola na projekcie, bo logging.logWriter nie ma wariantu na poziomie zasobu.
resource "google_project_iam_member" "log_writer" {
  for_each = google_service_account.vm

  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = each.value.member

  depends_on = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# VM-ki
# ---------------------------------------------------------------------------

resource "google_compute_instance" "vm" {
  for_each = local.vms

  name         = "vm-${each.key}"
  machine_type = each.value.machine_type
  tags         = [each.key] # tag = klucz mapy, uzywany przez reguly firewalla

  # zmiana service accounta wymaga zatrzymania VM - pozwalamy Terraformowi to zrobic
  allow_stopping_for_update = true

  metadata = {
    # SSH przez konta IAM (OS Login) zamiast kluczy SSH w metadanych
    enable-oslogin = "TRUE"

    # startup script w metadanych aktualizuje sie w miejscu (metadata_startup_script wymusza odtworzenie VM)
    startup-script = templatefile("${path.module}/vm-startup.sh", {
      vm_name               = each.key
      registry_host         = "${google_artifact_registry_repository.apps.location}-docker.pkg.dev"
      registry_url          = local.registry_url
      public_host           = lookup(local.nip_io_hosts, each.key, "") # pusty dla VM-ek bez publicznego IP
      deploy_repo_url       = var.deploy_repo_url
      project_id            = var.project_id
      bucket_name           = google_storage_bucket.landing.name
      subscription          = google_pubsub_subscription.loader.name
      commands_subscription = google_pubsub_subscription.loader_commands.name
      google_client_id      = var.google_client_id

      ingest_commands_subscription = each.key == "ingest" ? google_pubsub_subscription.ingest_commands.name : ""
      # sekrety z Secret Managera czytane przez ta VM-ke (nazwy oddzielone spacja)
      shared_secrets = join(" ", [for name, vms in local.shared_secrets : name if contains(vms, each.key)])
    })
  }

  # VM-ka musi miec role (logWriter, secretAccessor) i sekrety, zanim wystartuje: sterownik gcplogs
  # i pobranie hasel dzialaja juz przy pierwszym starcie kontenerow
  depends_on = [
    google_project_iam_member.log_writer,
    google_pubsub_subscription_iam_member.ingest_commands_subscriber,
    google_secret_manager_secret_iam_member.readers,
    google_secret_manager_secret_version.shared,
  ]

  service_account {
    email  = google_service_account.vm[each.key].email
    scopes = ["cloud-platform"] # scopes to stary mechanizm - faktyczne uprawnienia daje IAM
  }

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = each.value.disk_size
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.main.id

    # publiczne IP tylko dla VM-ek z public_ip = true
    dynamic "access_config" {
      for_each = each.value.public_ip ? [1] : []
      content {
        nat_ip = google_compute_address.public[each.key].address
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Artifact Registry
# ---------------------------------------------------------------------------

resource "google_artifact_registry_repository" "apps" {
  location      = var.region
  repository_id = var.repository_id
  description   = "Obrazy aplikacji: ingest, loader, api, frontend"
  format        = "DOCKER"

  depends_on = [google_project_service.apis]
}

# VM-ki: pobieranie obrazow z repozytorium (docker pull)
resource "google_artifact_registry_repository_iam_member" "vm_reader" {
  for_each = local.vms

  location   = google_artifact_registry_repository.apps.location
  repository = google_artifact_registry_repository.apps.name
  role       = "roles/artifactregistry.reader"
  member     = google_service_account.vm[each.key].member
}

# ---------------------------------------------------------------------------
# CI/CD: GitHub Actions -> GCP bez kluczy (Workload Identity Federation)
# Pipeline dostaje od GitHuba token OIDC, wymienia go na krotkotrwaly token sa-github.
# ---------------------------------------------------------------------------

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"

  depends_on = [google_project_service.apis]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-oidc"
  display_name                       = "GitHub OIDC"

  attribute_mapping = {
    "google.subject"             = "assertion.sub"
    "attribute.repository"       = "assertion.repository"
    "attribute.repository_owner" = "assertion.repository_owner"
  }

  # tokeny tylko z repozytoriow naszej organizacji
  attribute_condition = "assertion.repository_owner == \"${local.github_owner}\""

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account" "ci" {
  account_id   = "sa-github"
  display_name = "Service account dla GitHub Actions (build + deploy)"

  depends_on = [google_project_service.apis]
}

# repozytoria organizacji moga dzialac jako sa-github
resource "google_service_account_iam_member" "ci_wif" {
  service_account_id = google_service_account.ci.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository_owner/${local.github_owner}"
}

# push obrazow
resource "google_artifact_registry_repository_iam_member" "ci_writer" {
  location   = google_artifact_registry_repository.apps.location
  repository = google_artifact_registry_repository.apps.name
  role       = "roles/artifactregistry.writer"
  member     = google_service_account.ci.member
}

# SSH przez IAP z sudo (deploy.sh pisze do /etc/app i steruje dockerem)
resource "google_project_iam_member" "ci" {
  for_each = toset([
    "roles/iap.tunnelResourceAccessor", # tunel IAP do portu 22
    "roles/compute.osAdminLogin",       # OS Login z sudo
    "roles/compute.viewer",             # gcloud compute ssh odczytuje dane VM-ki
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.ci.member
}

# OS Login na VM-ce z przypisanym SA wymaga prawa "uzycia" tego SA
resource "google_service_account_iam_member" "ci_vm_user" {
  for_each = google_service_account.vm

  service_account_id = each.value.name
  role               = "roles/iam.serviceAccountUser"
  member             = google_service_account.ci.member
}

# ---------------------------------------------------------------------------
# Outputy
# ---------------------------------------------------------------------------

output "private_ips" {
  value = {
    for k, vm in google_compute_instance.vm :
    k => vm.network_interface[0].network_ip
  }
}

output "public_ips" {
  value = {
    for k, vm in google_compute_instance.vm :
    k => vm.network_interface[0].access_config[0].nat_ip
    if length(vm.network_interface[0].access_config) > 0
  }
}

output "bucket_name" {
  value = google_storage_bucket.landing.name
}

output "pubsub_subscription" {
  value = google_pubsub_subscription.loader.name
}

output "commands_subscription" {
  value = google_pubsub_subscription.loader_commands.name
}

output "ingest_commands_subscription" {
  value = google_pubsub_subscription.ingest_commands.name
}

output "service_accounts" {
  value = {
    for k, sa in google_service_account.vm :
    k => sa.email
  }
}

# Prefiks obrazow, np. <registry_url>/api:<git-sha>
output "registry_url" {
  value = local.registry_url
}

# Adresy nip.io do konfiguracji nginx / certbota
output "nip_io_hosts" {
  value = local.nip_io_hosts
}

# Do zmiennych organizacji GitHub: GCP_WIF_PROVIDER i GCP_CI_SA
output "wif_provider" {
  value = google_iam_workload_identity_pool_provider.github.name
}

output "ci_service_account" {
  value = google_service_account.ci.email
}

