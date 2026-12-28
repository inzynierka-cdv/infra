# Co v7 wybiera z regulaminu

Przykłady z gałęzi `feature/call-ingestion-v7` w loader-api, commit `00cdd70`. Każdy regulamin przetworzono osobno, bez listingu, strony i dodatkowych kryteriów. Tekst odczytał parser `parse_document()`, a skrót przygotowała funkcja `compact.prepare()`. Liczby obejmują samą treść dokumentów. W obu przypadkach reguły nie potwierdziły samodzielnie żadnej z czterech grup pól. Do porównania nie trzeba było wysyłać danych do Gemini.

| Nabór | Tekst po odczytaniu pliku | Tekst wybrany dla Gemini | Decyzje dla wszystkich bloków |
|---|---:|---:|---|
| [Łódzkie, FELD.08.08, PDF](../../../loader-api/tests/fixtures/documents/regulamin.pdf) | [21 513 znaków](pdf-pelny.txt) | [9 683 znaki](pdf-skrot.txt) | [49 ze 126 bloków](pdf-punktacja.txt) |
| [CUPT, FENX.05.07, DOCX](../../../loader-api/tests/fixtures/documents/regulamin.docx) | [45 287 znaków](docx-pelny.txt) | [11 875 znaków](docx-skrot.txt) | [35 ze 174 bloków](docx-punktacja.txt) |

## Czy wystarczy jedno dopasowanie?

Dla długiego dokumentu dodatni wynik pozwala trafić na listę kandydatów. W PDF zmieściło się wszystkich 49 kandydatów. W DOCX dodatni wynik dostały 92 bloki. 57 z nich odpadło z powodu limitu. To, ile punktów wystarczy, zależy od długości i punktacji pozostałych bloków.

1. [Funkcja passages()](../../../loader-api/app/extraction/compact.py#L122) dostaje tekst podzielony na bloki. Jeśli krótki dokument mieści się w limicie i nie ma w nim bloków wcześniej wybranych z innych dokumentów ani cytatów już wykorzystanych przez reguły, przechodzi w całości.
2. Dla długiego dokumentu każda z trzech grup wyrażeń regularnych może raz przyznać punkty. Grupa priorytetowa daje 4, mocna 3, ogólna 1. Ta sama fraza może pasować do dwóch grup. Suma wynosi od 0 do 8. To priorytet przy wyborze, a nie prawdopodobieństwo poprawności informacji.
3. Kod pomija bloki z zerem punktów, sprawdza pozostałe od najwyższego wyniku i przy remisie bierze wcześniejszy blok. Odrzuca powtórzenia i wykorzystane już cytaty. Każdy wybrany blok kosztuje tyle znaków, ile zawiera, plus 5 na separatory. Limit wynosi 12 000 na regulamin i 6 000 na każdy dokument kryteriów.
4. Jeśli blok się nie mieści, algorytm sprawdza kolejny. Krótki blok z niższym wynikiem może się jeszcze zmieścić. Wybrane bloki wracają do kolejności źródłowej. Znak […] wskazuje przerwę. Wyjątkiem jest dokument będący jednym zbyt długim blokiem. W takim przypadku kod może zachować sam początek.

## Gdzie punktacja zawodzi

Na stronie 6 [regulaminu z Łódzkiego](../../../loader-api/tests/fixtures/documents/regulamin.pdf) warto porównać bloki 55–58 w [raporcie punktacji](pdf-punktacja.txt).

| Blok | Treść w skrócie | Punkty | Wynik |
|---|---|---:|---|
| 55 | Nagłówek o kwocie na dofinansowanie | 1 | Zachowany |
| 56 | Łączny budżet 15 000 000 zł i część finansowana z EFS+ | 0 | Pominięty |
| 57 | Część z budżetu państwa 833 333,33 zł | 1 | Zachowany |
| 58 | Maksymalny poziom dofinansowania 90% | 8 | Zachowany |

W bloku 56 fraza „kwota środków przeznaczonych” nie pasuje do wzorca oczekującego bezpośrednio po „kwota” słowa zaczynającego się od „przeznaczon”. Sama kwota w złotych nie daje punktów. W bloku 58 znak procentu daje 4 punkty, a „Maksymalny” trafia do dwóch grup i daje kolejne 3 i 1. W bloku 14 sam wpis w spisie treści dostał 8 punktów za pomoc publiczną i de minimis.

Wniosek dotyczy skrótu regulaminu. Budżet naboru może być dostępny także w listingu albo na stronie. Pierwszy test poprawki powinien sprawdzić, czy zachowujemy łączną kwotę razem z jej opisem i odróżniamy ją od składników finansowania oraz limitu pojedynczego projektu.

## Gdzie szukać lepszych metod

- [Docling, podział dokumentu według struktury](https://docling-project.github.io/docling/concepts/chunking/). Od tego warto zacząć. Przy podziale można uwzględnić hierarchię sekcji i zachować nagłówki tabel.
- [Sentence Transformers, Retrieve & Re-Rank](https://www.sbert.net/examples/sentence_transformer/applications/retrieve_rerank/README.html). Najpierw wyszukujemy kandydatów, potem oceniamy ich trafność dla konkretnego pytania. W naszym przypadku warto osobno zapytać o budżet całego naboru i maksymalną kwotę jednego projektu.
- [Anthropic, Contextual Retrieval](https://www.anthropic.com/research/contextual-retrieval). Przydatne przy badaniu, jak kontekst sekcji wpływa na wyszukiwanie fragmentów za pomocą BM25 i embeddingów.

Porównanie metod warto zacząć od ręcznego zaznaczenia w pełnych dokumentach zdań potwierdzających warunki i ich wyjątki. Dla tego samego limitu znaków mierzymy, jaki odsetek takich dowodów trafia do skrótu. Dopiero potem sprawdzamy, jak model interpretuje zachowane fragmenty.
