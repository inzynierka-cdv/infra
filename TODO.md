# TODO - droga do "prod ready"

Stan na 2026-12-13: dziala caly przeplyw (ingest -> bucket -> Pub/Sub -> loader -> Postgres; frontend + api
za nginxem z HTTPS na vm-api; CI z GitHub Actions przez WIF; Cloud Scheduler wysyla komendy loadera,
loader wola Gemini na Vertex AI). Uproszczenia MVP sa swiadome - ponizej lista,
co trzeba domknac. Priorytety: P0 = bez tego nie nazywamy tego produkcja, P1 = powinno byc, P2 = dobrze miec.

## 0. Domkniecie biezacej pracy

- [x] Zacommitowac i wypchnac: `infra` (firewall MVP, IP loadera, `JWT_SECRET`, TODO), `deploy` (vm-api,
      logi przed rollbackiem), `backend-api` (workflow), `frontend-app` (Suspense w `/calls/[id]/apply`)
- [x] `loader-api`: poprawka migracji 006, usuniety stary 003 (na main)
- [ ] Na drugiej maszynie nie uruchamiac Terraforma, dopoki nie ma wspolnego state (task 1)
- [ ] **Zmergowac `feature/scheduler-commands` do `main`** - jest juz zaaplikowana (Scheduler,
      `loader-commands`, Vertex AI, IAM na `control/`), a `apply` z `main` by ja zniszczyl
- [ ] Usunac galaz `feature/deploy-config-fix` (stary TODO, zastapiony tym plikiem)
- [x] Frontend: usuniety mock naborow z `src/api/index.ts` (od `db47e91` produkcja nie pokazywala naborow
      z backendu); dane testowe przeniesione do `e2e/fixtures/calls.json`

## P0 - fundamenty

### 1. Wspolny Terraform state
- [ ] Bucket GCS na state (wersjonowanie, brak publicznego dostepu), stworzony raz recznie lub osobnym `bootstrap/`
- [ ] Backend `gcs` w `main.tf`, `terraform init -migrate-state`
- [ ] `terraform.tfvars` bez sekretow -> do repo (albo `default` w zmiennych), zeby kazdy mial te same wartosci
- **Gotowe gdy:** `terraform plan` z dowolnej maszyny pokazuje "No changes"

### 2. Dane, ktore przezywaja awarie
- [ ] Osobne dyski (`google_compute_disk` + `attached_disk`) na dane Postgresa na vm-loader i vm-api;
      startup script formatuje (tylko pusty dysk) i montuje, wolumeny Postgresa na tym dysku
- [ ] Sekrety przezywaja odtworzenie VM-ki (task 3) - inaczej nowe haslo nie pasuje do starej bazy
- [ ] Nocny `pg_dump` obu baz do bucketa backupow (lifecycle np. 30 dni, `objectCreator` dla SA VM-ek)
- [ ] Przecwiczone odtworzenie z backupu na czystej VM-ce (zapisany runbook)
- **Gotowe gdy:** `terraform apply -replace=google_compute_instance.vm["loader"]` nie traci danych

### 3. Sekrety w Secret Manager
- [ ] Sekrety (`POSTGRES_PASSWORD` x2, `JWT_SECRET`, `INGEST_API_TOKEN`, `CEIDG_API_TOKEN`) w Secret Manager; `secretAccessor` tylko dla SA, ktora go potrzebuje
- [ ] Startup script / `deploy.sh` pobiera je do `secrets.env` (zamiast `openssl rand` na VM-ce)
- Zrobione dla hasel wspolnych (`pgadmin-password`, `pg-reader-password`, `local.shared_secrets`); reszta dalej losowana na VM-ce
- **Gotowe gdy:** zadnego sekretu nie da sie stracic razem z VM-ka

### 4. Siec i dostep (zawezanie firewalla krok po kroku)
- [ ] SSH tylko z zakresu IAP (35.235.240.0/20)
- [ ] 80/443 tylko do `ingest` i `api`
- [ ] Loader bez publicznego IP; 8080 tylko z tagu `api` (backend wola loader-api po VPC:
      `LOADER_API_URL=http://vm-loader:8080`, `GET /offers`)
- [ ] WIF: `attribute_condition` zawezone do konkretnych repo i galezi `main`, nie calej organizacji
- [ ] `sa-github`: OS Login admin tylko na instancjach (IAM na poziomie VM), nie na projekcie
- **Gotowe gdy:** skan portow z internetu widzi tylko 80/443 na ingest i api

### 5. Niezawodnosc przetwarzania
- [ ] Pub/Sub `landing-loader`: `retry_policy` (backoff) + `dead_letter_policy` + topic/subskrypcja DLQ
      + role dla service agenta Pub/Sub
- [ ] Migracje testowane na pustej bazie w CI `loader-api` (Postgres jako service w jobie) + zasada:
      zastosowanej migracji sie nie edytuje, poprawka = nowy plik
- [x] `loader-commands` + Cloud Scheduler (`refresh_marts` i `extract_calls` co 6 h, zgrane z pullami
      ingesta)
- [ ] Przelaczyc vm-ingest z crona na `ingest-commands` zgodnie z SCHEDULER.md i zweryfikowac caly cykl w /runs
- [ ] Vertex AI: limit kosztow ekstrakcji (budget alert z task 6; `EXTRACT_BATCH_LIMIT` w loaderze)

### 6. Obserwowalnosc
- [x] Logi kontenerow w Cloud Logging (sterownik gcplogs w compose, `logging.logWriter` dla `sa-*`)
- [ ] Ops Agent na VM-kach (metryki i logi systemowe w Cloud Monitoring)
- [ ] Uptime checki: `https://<api>/api/health`, `https://<ingest>/health`
- [ ] Alerty: VM/uptime down, dysk > 80%, wiadomosci w DLQ, bledy 5xx
- [ ] Budget alert na projekcie

## P1 - jakosc i bezpieczenstwo dostarczania

### 7. CI jako bramka jakosci
- [ ] W kazdym repo aplikacji job `test` (lint, testy, build) przed `deploy`, takze na PR
- [ ] Branch protection na `main` (PR + zielone checki)
- [ ] Terraform w CI: `fmt -check`, `validate`, `plan` jako komentarz w PR (apply nadal recznie albo po approve)
- [ ] Skanowanie obrazow (Artifact Registry vulnerability scanning lub Trivy w CI)

### 8. Deploy
- [ ] `deploy.sh`: przy deployu jednego serwisu `--wait` tylko na ten serwis; serwisy bez tagu pomijane
      (niezalezne deploye frontend/api, brak problemu pierwszego wdrozenia)
- [ ] Cleanup policy w Artifact Registry (np. trzymac 20 ostatnich tagow na obraz)
- [ ] Wlasna domena zamiast nip.io (nip.io jest wspolne dla wszystkich - limity Let's Encrypt
      na domene moga zablokowac certyfikat) + rekordy DNS w Terraformie

### 9. Konfiguracja aplikacji
- [ ] Logowanie Google: `NEXT_PUBLIC_GOOGLE_CLIENT_ID` (build arg) + `GOOGLE_CLIENT_ID` w backendzie
      + origin w Google Cloud Console
- [ ] `CEIDG_API_TOKEN` w backendzie
- [ ] CORS bucketa: `origin` = domena frontendu zamiast `*`
- [ ] `loader-api`: `--reload` z `CMD` w Dockerfile przeniesione do lokalnego compose

### 10. Utrzymanie VM-ek
- [ ] Automatyczne aktualizacje bezpieczenstwa (`unattended-upgrades`)
- [ ] Rozmiary maszyn wg pomiarow (vm-loader prawdopodobnie `e2-medium`)

## P2 - porzadek i skala

- [ ] Podzial `main.tf` na pliki (network, iam, compute, pubsub, storage, ci) i moduly
- [ ] Drugie srodowisko (staging) z tego samego kodu (osobny projekt GCP + tfvars)
- [ ] Dokumentacja: diagram architektury, runbooki (deploy, rollback, restore, rotacja sekretu)
- [ ] Analiza alternatyw do pracy: Cloud Run + Cloud SQL vs VM + compose (koszt, utrzymanie, skalowanie)
