# HANDOFF — Dash ClearKey (app di prova iOS per MPEG-DASH + ClearKey)

Data: 19/11/2026 · Repo: https://github.com/Mevio666/dash-clearkey-ios (privato) · Account: Mevio666 · Ramo: `main` (ultimo commit: `5d4b44b`)

---

## 1. Contesto e obiettivo

L'utente ha notato che **Kodi con [inputstream.adaptive](https://github.com/xbmc/inputstream.adaptive) riproduce DASH protetto ClearKey anche su iOS** e ha chiesto un'app di prova nativa che faccia lo stesso. Vincoli: sviluppo da **Windows** (nessun Mac) → build su **GitHub Actions** (runner macOS); GitHub CLI installato e autenticato.

Punto tecnico chiave: su iOS **non esiste via ufficiale** per ClearKey (Safari/EME non lo supporta, AVPlayer non supporta DASH). La soluzione — identica a Kodi/ISA — è un player che **decifra da solo** i segmenti CENC/CBCS con la chiave fornita, senza DRM di sistema.

## 2. Stato attuale

| Cosa | Stato |
|---|---|
| App iOS (SwiftUI) con campi MPD/KID/Key + stream demo precaricato | ✅ funziona |
| Pipeline ClearKey (demuxer DASH FFmpeg + `cenc_decryption_key`) | ✅ **validata end-to-end su PC** con ffmpeg locale: con chiave decodifica, senza chiave cascata di errori H.264 |
| Build CI GitHub Actions → IPA non firmata → sideload Sideloadly | ✅ 3 build riuscite |
| ±10s + pulsante «Ricarica» (barra transport minima, NON timebar) | ✅ nella v4 |
| Timebar unica = controlli integrati di KSVideoPlayerView (auto timeshift via `seekable`) | ✅ nella v4 (vedi §4.4) |
| Fix decodifica video **loop** (v4: FFmpegDecode + hwaccel VideoToolbox, `asynchronousDecompression=false`) | ✅ build `44528490213`; testata: il loop sparisce ma **lag/drop/A-V scollegati restano** → v5 |
| Fix **lag video / frame droppati / A-V** (v5: display link nativo `preferredFrame=false`, coda frame 16 anche live, pre-buffer 2 s) + HUD diagnostica | ⚠️ **da buildare e verificare su dispositivo** — leggere la HUD nella barra in basso (vedi §4.5) |
| IPA corrente | `dist\DashClearKey-unsigned.ipa` (v3, superata da v4) |

Cronologia run Actions: `44425465534` ❌ (bug path packaging) → `44426330889` ✅ (v1) → `44516302669` ✅ (v2, barra+tuning) → `44520650368` ✅ (v3, hw self-built → loop) → `44528490213` ✅ (v4, FFmpegDecode+hwaccel + timebar singola: niente loop, ma lag/drop). **v5**: fix display link / coda frame / pre-buffer + HUD — da buildare.

## 3. Architettura (il cuore)

```
SwiftUI (campi MPD/KID/Key)
  └─ KSVideoPlayerView(coordinator:url:options:)          [KSPlayer 2.3.4, riga open source]
       └─ KSOptions.formatContextOptions["cenc_decryption_key"] = <KEY hex>   ← LA riga magica
            └─ KSMEPlayer (engine FFmpeg, firstPlayerType impostato in DashClearKeyApp)
                 └─ MEPlayerItem.openThread: avformat_open_input(url, options)
                      └─ demuxer DASH (dashdec) → scarica .m4s, propaga "decryption_key" ai sotto-input mov
                           └─ decifratura CENC (AES-CTR) / CBCS (AES-CBC) al volo (ISO/IEC 23001-7)
                                └─ VideoToolboxDecode (hw) → MetalPlayView (render), AudioEnginePlayer (audio)
```

**Perché queste versioni (NON aggiornare alla leggera):**
- **KSPlayer 2.3.4** (`from: 2.3.4` in `project.yml`): ultima riga **open source**. Dalla 5.x il modulo engine è un binario **senza slice `ios-arm64`** (solo simulatore/macOS/tvOS) → non linka su iPhone reale, e LGPL è a pagamento.
- **FFmpegKit 6.1.4** (risolta da KSPlayer via `from: 6.1.3`): xcframework **con slice `ios-arm64`** ✓, GPL, ~900 MB (repo enorme → prima build CI lenta, poi ok). Repo attivamente mantenuto (kingSlay/FFmpegKit, tag fino a 9.0.2 = ffmpeg 9).
- FFmpeg 6.1 include `cenc_decryption_key` nel demuxer DASH (verificato su tag `n6.1` di dashdec.c, righe 155/1904/2347).

**Riferimenti ai sorgenti verificati** (KSPlayer 2.3.4 / FFmpeg 6.1) — utili per qualunque modifica futura:
- `MEPlayerItem.swift:191-202` — avformat_open_input con `options.formatContextOptions.avOptions` (il punto dove la chiave entra in FFmpeg)
- `dashdec.c:1904-1905` — dashdec propaga `decryption_key` a ogni segmento
- `MEPlayerItemTrack.swift:300-316` — `makeDecode`: il ramo **hardware** richiede `asynchronousDecompression && hardwareDecode`, altrimenti decodifica **software** (`FFmpegDecode`)
- `KSOptions.swift:64-68` — `userAgent` → `formatContextOptions["user_agent"]` (propaga a manifest **e** segmenti, via `ffio_copy_url_options`/`av_dict_copy` in dashdec)
- `KSPlayerLayer.swift:488` — `prepareToPlay()` (usato dal pulsante «Ricarica»)
- Statics default (`KSOptions.swift`): `preferredForwardBufferDuration=3`, `maxBufferDuration=30`, `isSecondOpen=false`, `hardwareDecode=true`, `asynchronousDecompression=false` (commento del sorgente: non usa il decoder VT fatto in casa di default perché *"some videos have wrong packet PTS order"* — è il flag da **tenere a false**, vedi §4.4)
- `MEPlayerItemTrack.swift` (`makeDecode`): usa `VideoToolboxDecode` **solo** se `mediaType==.video && asynchronousDecompression && hardwareDecode`; altrimenti `FFmpegDecode`. `VideoToolboxDecode` NON riordina i frame (`frame.timestamp = packet.timestamp`).
- `AVFFmpegExtension.swift` (`AVCodecParameters.createContext`): se `codec_type==VIDEO && hardwareDecode` chiama `getFormat()` → `get_format` aggancia l'hwaccel VideoToolbox di FFmpeg (`AV_PIX_FMT_VIDEOTOOLBOX`, `hw_device_ctx`) con fallback software. Quindi **FFmpegDecode + hardwareDecode=true = decode hardware con riordino corretto**.
- `KSVideoPlayerView.swift` (`VideoTimeShowView`): mostra slider+tempo se `playerLayer.player.seekable`, altrimenti `Text("Live Streaming")` → timeshift automatico senza codice nostro.

## 4. Cronologia debug (per non ripetere errori)

1. **Run CI #1 fallita** — packaging: l'app con `-derivedDataPath build` sta in `build/Build/Products/Release-iphoneos/`, non in `build/Build/...`. Fix: `find build/Build/Products -name DashClearKey.app`.
2. **v1: delay all'avvio + scatti** — cause: `isSecondOpen=false` (attende buffer pieno), `videoAdaptable` (ABR switching a riproduzione in corso), selezione qualità massima (partiva il 4K sul demo). Fix in `PlaybackOptions`.
3. **v2: "video a scatti, audio ok"** — dati dall'utente (⚙ info: **Display FPS 14, ~200 dropped frames**, iPhone 12, sia demo che stream proprio) → **audio fluido ⇒ non rete** → causa trovata nel sorgente: default `asynchronousDecompression=false` → **decodifica video software** (`FFmpegDecode`) invece di `VideoToolboxDecode`. Fix v3: `asynchronousDecompression=true` + `hardwareDecode=true` + `wantedVideo` più sicuro (preferisce **H.264**, cap ≤2,5 Mbps, e se `variant_bitrate` manca non si fida dell'ordinamento → prima traccia video). **In attesa di verifica su dispositivo.**
4. **v3: "video a bassi fps + drop OPPURE si loopa su un pezzo", audio ok** → la via `asynchronousDecompression=true` instrada su `VideoToolboxDecode` (decoder VT fatto in casa di KSPlayer) che **non riordina i frame**. Sui flussi DASH (B-frame + PTS che ripartono sui confini di segmento `.m4s`) i timestamp vanno fuori ordine → blocco/ripetizione di un pezzo o scatti. È esattamente il caso che il sorgente KSPlayer evita tenendo il flag a false di default.
   - **Fix v4** in `PlaybackOptions`/`playerView`: `asynchronousDecompression = false` + `hardwareDecode = true`. La decodifica passa da `FFmpegDecode`, che riordina correttamente i frame **e** usa l'hwaccel VideoToolbox di FFmpeg (via `createContext`→`getFormat`) → niente loop, fps pieni. Il crollo a 14 fps della v2 era la selezione traccia (4K/HEVC) prima del cap: ora `wantedVideo` cappa a H.264 ≤2,5 Mbps (software fallback comunque leggero, `threads=auto`).
   - **Timebar v4**: rimossa la `PlaybackBar` custom (era il duplicato: slider sotto + overlay KSPlayer sopra). Resta l'unica timebar integrata di `KSVideoPlayerView`, che mostra lo slider di seek solo se `player.seekable` (VOD o live con finestra di timeshift/DVR) e "Live Streaming" per il live puro → **si attiva in automatico col timeshift**. Sotto resta solo una barra transport (±10s, «Ricarica»), che NON è una timebar.
5. **v4: loop sparito, ma "video lagga, frame droppati, A/V scollegati", audio ok** → stesso sintomo con 3 decoder diversi (v2 sw, v3 VT interno, v4 FFmpeg+VT) ⇒ **non è il decoder**, è a valle. Analisi sul sorgente KSPlayer 2.3.4 (clone locale):
   - `MetalPlayView.draw` presenta **al massimo 1 frame per tick** del `CADisplayLink`; con `KSOptions.preferredFrame = true` (default) il display link viene portato a `preferredFrameRateRange(min: fps, max: 2·fps, preferred: fps)` → p.es. 30 Hz per contenuti 30 fps su iPhone 60 Hz, 24/25 Hz su ProMotion: **zero margine**. Ogni tick perso sul main thread lascia un frame indietro rispetto al clock audio → `KSOptions.videoClockSync` (diff < −4/fps) risponde con `dropNextFrame` / `flush` / `seek` → lag + drop, audio intatto.
   - Coda frame decodificati `videoFrameMaxCount(isLive:)` = 16 VOD ma **4 sul live** (~160 ms): un'attesa di rete sul confine di segmento la svuota.
   - `isSecondOpen=true` partiva con 2 frame in coda → desync immediato al primo download di segmento.
   - Escluse con verifica: `discard` delle rappresentazioni non scelte è applicato (dashdec non scarica le altre 16); `bitRate` = `variant_bitrate` (scelta: H.264 720p 1,95 Mbps sul demo); latenza uscita audio già compensata (`AudioEnginePlayer`: `time − outputLatency`); `updateView` non riapre il player se l'URL non cambia; timestamp `FFmpegDecode` standard (`best_effort_timestamp`). ffprobe demo: H.264 timebase 1/24, start 0; HEVC start −0,083 s (format start_time −0,083, irrilevante per il sync).
   - **Fix v5**: `KSOptions.preferredFrame = false` (in `DashClearKeyApp.init`, display link alla frequenza nativa 60/120 Hz), override `videoFrameMaxCount` → 16 sempre, `isSecondOpen=false` + `preferredForwardBufferDuration=2`. **HUD** nella barra in basso (1×/s, vista separata `StatsHUD`): `fps · drop · A/V ms · buf s` (stessi dati di ⚙ → info: `dynamicInfo.displayFPS`, `droppedVideoFrameCount+droppedVideoPacketCount`, `audioVideoSyncDiff`, `playableTime−currentPlaybackTime`).
   - **Come leggere la HUD** (§4.5): fps ≈ fps del contenuto e drop fermo = ok. A/V molto negativo (< −160 ms) con buf alto ⇒ il video non tiene il passo nel render/decode (prossimo passo: `syncDecodeVideo`, `display`/`isUseDisplayLayer`, abbassare `maxInitialVideoBitrate`). buf che crolla a ~0 ⇒ rete/segmenti (prossimo passo: `preferredForwardBufferDuration` più alto, `maxBufferDuration`).

## 5. Repository, CI e comandi utili

- Cartella locale: `C:\Users\Mario\Documents\dash_clear_key` (git 2.56, gh autenticato).
- `project.yml` (XcodeGen) genera `DashClearKey.xcodeproj` — **il .xcodeproj è generato e va tenuto fuori da git** (già in `.gitignore`).
- Workflow `.github/workflows/build-ios.yml`: runner `macos-15` → `brew install xcodegen` → `xcodegen generate` → resolve SPM → build unsigned (`CODE_SIGNING_ALLOWED=NO`) → zip `Payload/` → artefatto **`DashClearKey-unsigned-ipa`**. Push su `main` (esclusi `*.md`) o `workflow_dispatch`. Durata ~5-11 min (prime build più lente: clone SPM ~900 MB).
- I push di sole modifiche a file `.md` non fanno partire la CI (`paths-ignore` nel workflow).

```powershell
# scaricare l'ultima IPA
gh run download <run-id> --name DashClearKey-unsigned-ipa --dir dist
# seguire una build
gh run watch <run-id> --exit-status
# vedere le run
gh run list --workflow=build-ios.yml --limit 5
```

**Installazione su iPhone (Windows, senza account a pagamento):** Sideloadly + iTunes (driver) → trascinare `dist\DashClearKey-unsigned.ipa` → Apple ID personale → firma e installa. Profilo gratuito: **scade dopo 7 giorni**, si reinstalla dal nulla in ~30 s. In Impostazioni → Generali → VPN e gestione dispositivo → fidarsi del profilo. Con account Developer a pagamento si può firmare direttamente in CI via secrets (p12 + provisioning profile) — da implementare se serve.

## 6. Come si testa

- **In app**: campi MPD/KID/Key accettano hex, UUID (`xxxxxxxx-xxxx-…`) o base64/base64url (16 byte). Demo precaricata:
  - MPD: `https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd` (H.264 fino a 4K + HEVC + AAC, 12 min, schema **cenc**)
  - KID: `9EB4050DE44B4802932E27D75083E266` · Key: `166634C675823C235A4A9446FAD52E4D` (asset di test pubblico Axinom)
- **Su PC prima dell'iPhone** (pipeline identica, ffmpeg 5.1+; sul PC dell'utente c'è ffmpeg 9.0.2 gyan full):
  ```powershell
  .\scripts\test-clearkey-ffmpeg.ps1 [-Mpd <url>] [-Key <hex>] [-Seconds 10]
  ```
  equivalente: `ffmpeg -ss 10 -cenc_decryption_key <KEY> -i <MPD> -map 0:v:0 -frames:v 1 -update 1 -y frame.png`. Senza chiave → errori H.264 a cascata (il contenuto è cifrato davvero).
- **Web** (`web/player.html`): dash.js + ClearKey via EME, solo Chrome/Edge/Firefox desktop (utile per validare KID/Key in 10 s; Safari/iOS non supportano ClearKey EME — è il motivo dell'app).

## 7. Limiti noti

- **Una sola chiave per stream** (`cenc_decryption_key`); multi-key richiede `cenc_decryption_keys` (KID→key) disponibile in FFmpeg ≥ 7 → oggi non raggiungibile restando su KSPlayer 2.3.4/FFmpegKit 6.1 (piattaforma per l'upgrade: engine custom su FFmpegKit 9.0.2).
- Segmenti **MP4/fMP4** con CENC/CBCS; non copre WebM cifrato.
- **Licenze GPL** (KSPlayer 2.3.4 e FFmpegKit): ok per uso personale/test; distribuzione commerciale richiede la LGPL a pagamento di kingslay (o engine custom).
- iOS 16+ (per `KSVideoPlayerView`), iPhone/iPad.
- KSPlayer 2.3.4 usa `.enableExperimentalFeature("StrictConcurrency")`: accettato anche dal compilatore Swift 6/Xcode 16; se un futuro runner dovesse lamentarsi → step `sudo xcode-select -s /Applications/Xcode_15.4.app` prima del build (fallback documentato, non ancora necessario).
- Il KID inserito nel form è **solo di verifica/visualizzazione**: a decifrare è la Key.

## 8. Cose aperte / proposte concordate ma non fatte

1. **Buildare e verificare la v5 su dispositivo** (il punto più importante): video fluido e in sync, HUD con fps ≈ fps del contenuto, drop fermo, A/V vicino a 0; timebar unica (quella integrata, toccando il video) e, su un manifest live con timeshift, slider al posto di "Live Streaming". Se ancora lag → leggere la HUD come in §4.5 e riportare i 4 valori.
2. **Campo User-Agent nel form** (richiesta dell'utente, API verificata: `options.userAgent`, propagato anche ai segmenti) — da aggiungere: un TextField opzionale, vuoto = default "KSPlayer".
3. **Cache SPM in CI** (`actions/cache` chiave su `Package.resolved`) per build più rapide — evitare il clone da ~900 MB a ogni run se le build diventano frequenti.
4. Facoltativi: firma a pagamento in CI via secrets; supporto multi-key; upgrade a FFmpegKit 9.0.2 con engine custom.

## 9. Mappa dei file

```
dash_clear_key/
├── project.yml                     # spec XcodeGen (dipendenza KSPlayer 2.3.4)
├── App/
│   ├── DashClearKeyApp.swift        # entry: imposta KSOptions.firstPlayerType = KSMEPlayer.self
│   └── ContentView.swift            # form (MPD/KID/Key) + PlaybackOptions + PlaybackBar + PlayerScreen
├── .github/workflows/build-ios.yml # CI → IPA non firmata (paths-ignore: *.md)
├── scripts/test-clearkey-ffmpeg.ps1# test pipeline su PC
├── web/player.html                 # tester web dash.js (desktop, EME)
├── dist/DashClearKey-unsigned.ipa  # artefatto installabile (v3, non ancora testata su device)
└── README.md                       # guida d'uso + troubleshooting
```
