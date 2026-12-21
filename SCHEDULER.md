# Migracja harmonogramu ingesta

Harmonogramy sa w `main.tf` w `local.ingest_commands` i `local.loader_commands`.
Cloud Scheduler publikuje na osobne tematy Pub/Sub. Aplikacje na VM odbieraja komendy
przez swoje subskrypcje. Scheduler nie potrzebuje tokenu HTTP ingesta.

| UTC w pierwszym cyklu | Zrodlo | Kolejny krok loadera |
|---|---|---|
| 00:00, 00:20, 00:40 | xlsx, portal, feng | 00:55 refresh_marts |
| 01:10 | call_page | 01:55 refresh_marts |
| 02:10 | call_page | 02:55 refresh_marts |
| 03:10 | call_document | 04:15 refresh_marts |
| | | 04:35 extract_calls, 05:45 refresh_marts |

Cykl powtarza sie co 6 h. Zadania sa niezalezne. Sukces Scheduler oznacza publikacje,
a wynik pobierania widac w `/runs` i w Cloud Logging. Po awarii VM zalegle komendy
moga przyjsc w innej kolejnosci. Pub/Sub przechowuje je przez 6 h.

## Pierwsze wdrozenie po V7

1. Na maszynie z aktualnym stanem Terraform ustaw tymczasowo `ingest_schedule_enabled = false`
   w lokalnym `terraform.tfvars`. Sprawdz plan przed apply, w szczegolnosci brak wymiany VM
   i bucketa. Ten etap dodaje kolejke, uprawnienie sa-ingest i metadane bez tworzenia zadan.
2. Przed zmiana repo deploy uruchom na vm-ingest `sudo google_metadata_script_runner startup`.
   Sprawdz `sudo grep '^INGEST_COMMANDS_SUBSCRIPTION=ingest-commands$' /etc/app/config.env`.
   Wdroz nowy obraz ingest-module. Stary cron nadal dziala. Sprawdz pole `scheduled_pulls`
   w `GET /health` i wpis `Listening for ingest commands` w logach.
3. Miedzy pullami wdroz repo deploy. Polecenie `compose up --remove-orphans` w deploy.sh usuwa
   kontener cron. Potwierdz to przez `sudo docker ps --format '{{.Names}}'` na vm-ingest.
4. Usun tymczasowa flage (domyslnie true). Plan powinien dodac szesc zadan ingest-*.
   Po apply sprawdz najblizszy przebieg i caly cykl, w tym dwa oddzielne przebiegi call_page.
   W Logs Explorer uzyj filtra
   `resource.type="gce_instance" AND jsonPayload.container.name="/ingest-ingest-1" AND jsonPayload.message:"trigger=schedule"`.
   W `GET /runs` sprawdz statusy, czasy i liczbe przebiegow. Nie wklejaj tokenu do logow.

## Wycofanie

Ustaw `ingest_schedule_enabled = false` i sprawdz plan. Apply usunie tylko zadania ingesta,
zachowujac kolejke. Przed przywroceniem poprzedniej konfiguracji deploy z cronem poczekaj
na zakonczenie pulli i oproznienie kolejki. Przy niedostepnym odbiorcy poczekaj na uplyw
retencji od ostatniej publikacji. Ponowne dostarczenie tej samej wiadomosci po sukcesie
lub wyniku partial jest pomijane. Dwie niezalezne publikacje maja rozne ID.
