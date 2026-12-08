# TODO - infra

## Zrobione (commit a6a6384, 2026-12-01)

- [x] `config.env` z `VM_NAME`, `REGISTRY`, `PUBLIC_HOST` (kontrakt z `deploy.sh`)
- [x] `/etc/app/secrets.env` generowany raz przy pierwszym starcie (`POSTGRES_PASSWORD`, `INGEST_API_TOKEN`)
- [x] startup script uruchamia `/opt/deploy/deploy.sh` (koniec niezgodnosci `compose.yml` / `compose.yaml`)
- [x] CI: Workload Identity Federation (pool `github`, tylko organizacja `inzynierka-cdv`) + `sa-github`
      z rolami (Artifact Registry writer, IAP tunnel, OS Login admin, compute viewer, serviceAccountUser)

## Teraz (przed kolejnym `apply`)

- [ ] Jeden state dla calego zespolu: bucket GCS na state (wersjonowanie) + backend `gcs`
      i `terraform init -migrate-state` z maszyny, z ktorej byl ostatni `apply`.
      Lokalny `terraform.tfstate` na tej maszynie jest z 2026-11-16 - NIE robic z niego `plan`/`apply`
- [ ] Ujednolicic `terraform.tfvars` miedzy maszynami (tu: `repository_id = "apps"` i brak `deploy_repo_url`,
      a na VM-kach registry `inzynierka-cdv-repo`) - zla wartosc = nowe registry albo VM-ki bez repo deploy.
      Rozwazyc `terraform.tfvars` w repo (nie ma w nim sekretow) albo `default` w zmiennych
- [x] Firewall uproszczony do jednej reguly `allow-mvp` (22/80/443/8080 z internetu do wszystkich VM-ek),
      loader dostal publiczne IP - zawezamy w kolejnych iteracjach (ponizej)
- [ ] retry policy + dead letter (topic DLQ + subskrypcja + uprawnienia service agenta Pub/Sub)
      dla subskrypcji `landing-loader` (bez tego nack = natychmiastowe ponowienie w petli)

## Nastepne iteracje (vm-api)

- [ ] `LOADER_DATABASE_URL` dla backendu: lista naborow czyta baze loadera (Postgres na vm-loader) -
      opublikowac 5432 na loaderze, regula firewalla tylko z tagu `api`, haslo loadera na vm-api
- [ ] Logowanie Google: `NEXT_PUBLIC_GOOGLE_CLIENT_ID` (build arg frontendu) + `GOOGLE_CLIENT_ID` w backendzie
      (+ adres nip.io vm-api w Authorized JavaScript origins w Google Cloud Console)
- [ ] `CEIDG_API_TOKEN` dla backendu (lookup firm)

## Po MVP

- [ ] Zawezenie firewalla krok po kroku: SSH tylko z IAP (35.235.240.0/20), 80/443 tylko do ingest/api,
      loader bez publicznego IP (8080 tylko z tagu `api`, albo wcale, jesli api go nie wola)

- [ ] Dane Postgresa na osobnym dysku: `google_compute_disk` + `attached_disk` w `vm-loader`
      (formatowanie i montowanie w startup scripcie, wolumen Postgresa na tym dysku), zeby odtworzenie
      VM-ki (replace) nie kasowalo bazy. Razem z tym `secrets.env` musi przetrwac odtworzenie
      (na tym dysku albo w Secret Managerze) - inaczej nowe haslo nie pasuje do starej bazy
- [ ] Backupy Postgresa: nocny `pg_dump` do osobnego bucketa (lifecycle na stare kopie,
      `objectCreator` dla `sa-loader`) + przecwiczone odtworzenie z backupu
- [ ] `loader-commands`: topic + subskrypcja + Cloud Scheduler co 15 min (`{"cmd":"refresh_marts"}`),
      `PUBSUB_COMMANDS_SUBSCRIPTION` w `config.env`
- [ ] Secret Manager zamiast `secrets.env`
- [ ] Podzial `main.tf` na pliki / moduly
- [ ] CORS bucketa: zamienic `origin = ["*"]` na domene frontendu
- [ ] `sa-github`: `compute.osAdminLogin` na poziomie projektu daje sudo na kazdej VM-ce -
      rozwazyc zawezenie (np. IAM na poziomie instancji)
- [ ] Ops Agent (logi i metryki VM-ek w Cloud Logging/Monitoring)
- [ ] Budget alert
- [ ] Ewentualnie `e2-medium` dla vm-loader (Postgres + parsowanie XLSX na 2 GB RAM)
