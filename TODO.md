# TODO - infra

## Przed MVP (blokuje deploy przez repo `deploy`)

Repo `deploy` (`deploy.sh`, `build-deploy.yml`, `*/compose.yaml`) zaklada rzeczy, ktorych Terraform jeszcze nie robi:

- [ ] `config.env` z startup scriptu: dopisac `VM_NAME`, `REGISTRY` (pelna sciezka
      `<region>-docker.pkg.dev/<projekt>/apps`) i `PUBLIC_HOST` (nip.io, tylko VM-ki z publicznym IP)
- [ ] `/etc/app/secrets.env`: generowac raz przy pierwszym starcie (`POSTGRES_PASSWORD` na loaderze,
      `INGEST_API_TOKEN` na ingest), nigdy nie nadpisywac
- [ ] startup script: zamiast wlasnego `docker compose up` wolac `/opt/deploy/deploy.sh` bez argumentow
      (przy okazji znika niezgodnosc `compose.yml` vs `compose.yaml`)
- [ ] CI: `sa-ci` + Workload Identity Federation (pool + provider dla organizacji GitHub) + role
      (Artifact Registry writer, IAP tunnel, OS Login admin, serviceAccountUser na SA VM-ek);
      outputy pod zmienne organizacji `GCP_WIF_PROVIDER`, `GCP_CI_SA`, `GCP_REGISTRY`, `GCP_ZONE`, `GCP_PROJECT_ID`
- [ ] retry policy + dead letter (topic DLQ + subskrypcja + uprawnienia service agenta Pub/Sub)
      dla subskrypcji `landing-loader`

## Po MVP

- [ ] Dane Postgresa na osobnym dysku: `google_compute_disk` + `attached_disk` w `vm-loader`
      (formatowanie i montowanie w startup scripcie, wolumen Postgresa na tym dysku), zeby odtworzenie
      VM-ki (replace) nie kasowalo bazy
- [ ] Backupy Postgresa: nocny `pg_dump` do osobnego bucketa (lifecycle na stare kopie,
      `objectCreator` dla `sa-loader`) + przecwiczone odtworzenie z backupu
- [ ] `loader-commands`: topic + subskrypcja + Cloud Scheduler co 15 min (`{"cmd":"refresh_marts"}`),
      `PUBSUB_COMMANDS_SUBSCRIPTION` w `config.env`
- [ ] Remote state w buckecie GCS (backend `gcs`, wersjonowanie)
- [ ] Podzial `main.tf` na pliki / moduly
- [ ] CORS bucketa: zamienic `origin = ["*"]` na domene frontendu
- [ ] Secret Manager zamiast `secrets.env`
- [ ] Ops Agent (logi i metryki VM-ek w Cloud Logging/Monitoring)
- [ ] Budget alert
- [ ] Ewentualnie `e2-medium` dla vm-loader (Postgres + parsowanie XLSX na 2 GB RAM)
