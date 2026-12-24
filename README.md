# Lente AI

Foto dagli occhiali Brilliant Labs Frame → LLM (Gemini o Claude) → risposta sulla lente, a blocchi scorribili con i tap.

## Gesti

I tap si danno con un colpo deciso **sul lato** della stanghetta (l'accelerometro sente solo i colpi laterali). Gli occhiali contano i tap da soli e, a display spento, mostrano subito **un puntino per ogni tap sentito**: se vedi meno puntini dei tap che hai dato, colpisci più deciso.

Con **Gesti semplici** (predefinito):

| Stato | 1 tap | 2 tap | 3 tap |
|---|---|---|---|
| Riposo (display spento) | scatta | scatta | riapre l'ultima risposta dall'inizio |
| Carrello ("FOTO n") | un'altra foto | invia tutto all'LLM | scarta l'ultima |
| Attesa ("...") | — | annulla | — |
| Lettura ("2/5") | blocco successivo (sull'ultimo resta) | chiude e torna alle foto | torna al primo blocco |

Con i gesti classici (impostazione spenta) a riposo scatta solo il doppio tap e nel carrello 1 tap invia, 2 tap aggiungono una foto.

Durante lo scatto in alto sulla lente compare una **barra**: tieni la testa ferma finché compare "FOTO n".
La risposta resta sulla lente finché non la chiudi con 2 tap (si può impostare uno spegnimento automatico).
Senza occhiali, l'app funziona come simulatore: pulsanti "1/2/3 tap" e foto dal telefono.

### Telecomando o anello Bluetooth
Anelli e telecomandi che si collegano all'iPhone come tastiera funzionano come i tap (con l'app aperta in primo piano):
avanti (freccia destra/giù, pagina giù, spazio, invio, play) = 1 tap, premuto 2 o 3 volte di fila = 2 o 3 tap;
indietro (freccia sinistra/su, pagina su) = 2 tap; Esc o cancella = 3 tap.
Se un tasto non è previsto, l'app lo scrive nella riga dell'ultimo gesto.

## Fotocamera e documenti

- Il sensore è 1280x720 montato di lato; ogni foto ne usa 720x720. Con **Pagina intera** un gesto fotografa le due zone (pan -140 e +140, sovrapposte di 160 px) e il telefono le unisce in una sola pagina verticale.
- Prima del primo scatto gli occhiali aspettano (al massimo 1,5 s) che l'esposizione sia assestata e la testa ferma; quando cambia la zona fanno uno scatto a vuoto, perché il primo fotogramma può avere ancora la finestra vecchia.
- Esposizione automatica tarata per i fogli: obiettivo 0.5, prima allunga il tempo (fino a circa 130 ms) e poi alza il guadagno fino a 8x; durante gli scatti di un gesto resta ferma. In "Ultima foto" si vedono tempo, guadagno e luce misurata dell'ultimo scatto ("TROPPO BUIO" se non basta).
- Sul telefono: si toglie il rumore "a righe" del sensore, gli scatti di ogni zona vengono allineati e fusi (meno rumore e meno blocchetti JPEG), le zone unite, la foto raddrizzata, la luce corretta (carta bianca, lettere nere), ingrandita e resa più nitida.
- All'AI: con Gemini 3 le immagini vanno alla risoluzione massima; con la lettura in due passaggi l'AI prima trascrive e poi risponde partendo dal testo.

## Archivio delle foto
Ogni foto (dagli occhiali o dal telefono) viene salvata **solo nell'app**, nella sua cartella privata, insieme alle domande fatte e alle risposte. Dall'icona dell'archivio in alto: tocca una foto per aprirla, ingrandirla, salvarla nel Rullino, eliminarla o rifarci una domanda; tieni premuto per selezionarne più di una. Gli occhiali non salvano niente: le foto arrivano già al telefono.

## PDF di riferimento
Dall'icona PDF in alto si caricano PDF dall'app File: restano nell'app e quelli **attivi** vengono mandati all'AI insieme alle foto, che risponde basandosi su di essi e indica la fonte. Non servono per la sola trascrizione. Con Gemini ogni PDF si carica una volta (File API, vale 48 ore, poi si ricarica da solo); con Claude viaggia nella richiesta (al massimo 100 pagine in tutto). Agli occhiali arriva solo la risposta.

## Memoria degli occhiali
Gli occhiali hanno circa 100 KB di memoria per l'app Lua, le librerie e la pagina mostrata (una pagina 600x360 a 1 bit sono 27 KB). Per questo lo script è corto, libera ogni messaggio appena letto e ogni pagina appena disegnata, e fa lavorare la raccolta della memoria più spesso. L'errore "not enough memory" sulla lente vuol dire che è finita.

## Struttura

```
assets/frame_app.lua    app che gira sugli occhiali (tap, scatto, display)
lib/main.dart           schermata principale, collegamento con gli occhiali, telecomando
lib/lens_controller.dart macchina a stati dei gesti
lib/photo_processing.dart fusione degli scatti, unione delle zone, miglioramento dei documenti
lib/archive.dart, lib/archive_page.dart  archivio delle foto con domande e risposte
lib/pdf_library.dart, lib/pdf_page.dart  PDF di riferimento per l'AI
lib/lens_renderer.dart  disegna il testo e lo divide in blocchi
lib/llm_client.dart     chiamate a Gemini e Claude
lib/settings*.dart      impostazioni e relativa schermata
codemagic.yaml          build in cloud dell'app iOS
```

## Prima installazione

### 1. Account (una volta sola)
1. **GitHub**: crea un account e un repository **privato** chiamato `lente_ai`.
2. **Codemagic**: registrati su codemagic.io con l'account GitHub (piano gratuito, senza carta).
3. **Gemini**: crea una chiave API su Google AI Studio (aistudio.google.com).

### 2. Carica il progetto su GitHub
Il modo più semplice: nella pagina del repository, "Add file" → "Upload files", trascina **il contenuto** di questa cartella (anche le cartelle `assets` e `lib`) e conferma.

### 3. Compila in cloud
1. Su Codemagic: "Add application" → GitHub → scegli `lente_ai`.
2. Codemagic trova `codemagic.yaml`. Premi "Start new build" e scegli il workflow **ios-sidestore**.
3. Dopo circa 10 minuti, scarica **LenteAI.ipa** dagli artifact della build.
   Se la build fallisce, copia la parte rossa del log e mandala a Claude.

### 4. Installa sull'iPhone con SideStore
1. Sull'iPhone attiva la **Modalità sviluppatore**: Impostazioni → Privacy e sicurezza → Modalità sviluppatore (serve un riavvio).
2. Installa **SideStore** seguendo la guida ufficiale (sidestore.io). Serve un PC (Windows, macOS o Linux) solo questa volta, per esempio con IPAForge o AltServer.
3. Apri SideStore → "+" → scegli `LenteAI.ipa` → accedi con il tuo Apple ID.
4. SideStore rinnova da solo la firma prima dei 7 giorni (iPhone e Wi-Fi accesi ogni tanto).

### 5. Primo avvio
1. Apri Lente AI → icona impostazioni → incolla la chiave Gemini → Salva.
2. Prova senza occhiali: "Foto dal telefono", poi "2 tap" per inviare e "1 tap" per scorrere i blocchi.

### 6. Quando arrivano gli occhiali
1. Ricaricali e dai un tap per svegliarli.
2. Apri Lente AI: si collegano e l'app parte da sola. Se il firmware è vecchio, la scheda "Firmware degli occhiali" in fondo alla schermata lo aggiorna (il file è incluso nell'app).

## Aggiornare l'app
Modifichi i file su GitHub → nuova build su Codemagic → in SideStore installi il nuovo `.ipa` sopra il vecchio (le impostazioni restano).

## Test veloce sul PC (facoltativo, ancora da provare)
Con Flutter installato sul PC si può provare il simulatore nel browser, senza aspettare la build:

```
flutter create --platforms=web .
flutter run -d chrome
```

Il Bluetooth nel browser non è usato: si testano impaginazione, gesti e chiamate all'LLM.
