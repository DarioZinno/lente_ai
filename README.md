# Lente AI

Foto dagli occhiali Brilliant Labs Frame → LLM (Gemini o Claude) → risposta sulla lente, a blocchi scorribili con i tap.

## Gesti

| Stato | 1 tap | 2 tap | 3 tap |
|---|---|---|---|
| Riposo (display spento) | — | scatta, apre il carrello | riapre l'ultima risposta |
| Carrello ("FOTO n") | invia tutto all'LLM | aggiunge una foto | scarta l'ultima |
| Attesa ("...") | — | annulla | — |
| Lettura ("2/5") | blocco successivo | chiude | — |

In lettura il display si spegne dopo qualche secondo; il tap successivo lo riaccende sullo stesso blocco.
Senza occhiali, l'app funziona come simulatore: pulsanti "1/2/3 tap" e foto dal telefono.

## Struttura

```
assets/frame_app.lua    app che gira sugli occhiali (tap, scatto, display)
lib/main.dart           schermata principale, collegamento con gli occhiali
lib/lens_controller.dart macchina a stati dei gesti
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
Il modo più semplice: nella pagina del repository, "Add file" → "Upload files", trascina **il contenuto** di questa cartella (anche la cartella `assets` e `lib`) e conferma.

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
2. Prova senza occhiali: "Foto dal telefono", poi "1 tap" per inviare e "1 tap" per scorrere i blocchi.

### 6. Quando arrivano gli occhiali
1. Ricaricali, aggiorna il firmware con l'app ufficiale Noa.
2. Disaccoppiali da Noa e dalle impostazioni Bluetooth di iOS.
3. Apri Lente AI e dai un tap agli occhiali per svegliarli: si collegano e l'app parte da sola.

## Aggiornare l'app
Modifichi i file su GitHub → nuova build su Codemagic → in SideStore installi il nuovo `.ipa` sopra il vecchio (le impostazioni restano).

## Test veloce sul PC (facoltativo, ancora da provare)
Con Flutter installato sul PC si può provare il simulatore nel browser, senza aspettare la build:

```
flutter create --platforms=web .
flutter run -d chrome
```

Il Bluetooth nel browser non è usato: si testano impaginazione, gesti e chiamate all'LLM.
