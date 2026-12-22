# DASH ClearKey — app di prova per iOS

App di test (SwiftUI) che **riproduce stream MPEG-DASH protetti con ClearKey** (CENC/CBCS) su iPhone/iPad.

È il rendersi conto di ciò che su iOS fa Kodi con [inputstream.adaptive](https://github.com/xbmc/inputstream.adaptive):
nessun DRM di sistema (FairPlay/EME), ma un player che legge il manifest, scarica i segmenti cifrati e **li decifra da solo con la chiave fornita** — per questo funziona su iOS dove AVPlayer e i player web (EME/ClearKey non supportato da Apple) falliscono.

---

## Come funziona

```
┌─────────────────────────── iPhone / iPad ────────────────────────────┐
│                                                                      │
│  SwiftUI ──► KSVideoPlayerView (KSPlayer 2.3.4, open source)         │
│                │                                                    │
│                ▼                                                    │
│  KSOptions.formatContextOptions["cenc_decryption_key"] = <KEY hex>  │
│                │                                                    │
│                ▼                                                    │
│  KSMEPlayer (engine FFmpeg, via FFmpegKit xcframework arm64)        │
│      avformat_open_input(mpd, options)                               │
│        └─► demuxer DASH (dashdec)                                   │
│              ├─ legge l'MPD, scarica i segmenti .m4s                 │
│              ├─ decryption_key → decifra CENC (AES-CTR) /           │
│              │   CBCS (AES-CBC) al volo (ISO/IEC 23001-7)            │
│              └─► H.264/AAC decodificati (VideoToolbox hw)           │
│                                                                    │
│  Nessuna EME, nessun FairPlay: la chiave è applicata direttamente,  │
│  esattamente come InputStream Adaptive in Kodi.                     │
└──────────────────────────────────────────────────────────────────────┘
```

L'app ha campi per **URL MPD, KID e Key** (precariati con uno stream demo pubblico e funzionante), così puoi testare qualsiasi stream.

### Controlli durante la riproduzione

- **Barra sempre visibile** sotto al player: slider di posizione (per tornare indietro/avanti nel VOD), tempo corrente/durata e skip ±10 s.
- **Pulsante «Ricarica»**: riapre lo stream (`prepareToPlay`) — se la riproduzione si interrompe o il live si ferma, un tap e riparte dal punto giusto (nel live, dal bordo attuale).
- Per gli stream **live** la barra mostra lo stato `LIVE` invece dello slider.

### Anti-delay / anti-scatti (tuning KSPlayer)

All'avvio lo streaming prima partiva in ritardo e a scatti; le cause erano tre e sono state corrette in `PlaybackOptions`:

| Causa | Fix |
|---|---|
| **Decodifica video in software** (default KSPlayer: `asynchronousDecompression = false` → `FFmpegDecode` al posto di `VideoToolboxDecode`) → ~14 fps e centinaia di frame droppati, audio liscio | `asynchronousDecompression = true` + `hardwareDecode = true` → decodifica **hardware VideoToolbox** |
| Attesa del buffer iniziale pieno prima di partire | `isSecondOpen = true` → parte con i primi frame decodificati |
| Cambio qualità automatico (ABR) durante la riproduzione → micro-stalli | `videoAdaptable = false` (la qualità si cambia a mano dal menu ⚙) |
| Selezione iniziale della qualità massima (4K sul demo!) | override di `wantedVideo`: parte da ≤ 2,5 Mbps **preferendo H.264**, con fallback sicuro se il bitrate non è noto |
| Sottotitoli embedded attivati in automatico (carico extra) | `autoSelectEmbedSubtitle = false` |

## HLS SAMPLE-AES (AVPlayer, senza engine custom)

Se l'URL finisce in `.m3u8` l'app usa **AVPlayer** e non KSPlayer. AVPlayer sa già decifrare SAMPLE-AES, ma se il manifest dichiara FairPlay chiede una licenza. Un piccolo proxy su `127.0.0.1` riscrive solo la riga della chiave ([Apple TN2454](https://developer.apple.com/library/archive/technotes/tn2454/_index.html)):

```diff
-#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://…keyId=<KID>",KEYFORMAT="com.apple.streamingkeydelivery",…,IV=0x…
+#EXT-X-KEY:METHOD=SAMPLE-AES,URI="http://127.0.0.1:<porta>/<token>/k/<KID>",KEYFORMAT="identity",IV=0x…
```

I segmenti non passano dal proxy: AVPlayer li scarica dalla CDN.

- **KID**: deve essere quello del manifest; vuoto = usa la Key con qualunque KID.
- **IV**: solo se manca nel manifest (di solito arriva con la licenza).
- **Altre chiavi**: una `KID:KEY` per riga, per i live che cambiano chiave.
- **User-Agent**: vale per manifest e segmenti.
- Supportati: TS (H.264/AAC), AAC packed, fMP4 `cbcs`. Non supportati: `cenc`/SAMPLE-AES-CTR; AirPlay video disattivato (la TV non raggiunge `127.0.0.1`).
- Apple consiglia `identity` solo per i test. L'app non ottiene chiavi: usa quelle di contenuti che sei autorizzato a riprodurre.

Test (in CI, job `test-hls`): `Tests/rewriter` e `Tests/avplayer`, sulle fixture sintetiche di `Tests/make_fixtures.py`.

## Struttura del repo

| File | Scopo |
|---|---|
| `project.yml` | Specifica XcodeGen → genera `DashClearKey.xcodeproj` (non committato) |
| `App/` | Sorgenti SwiftUI dell'app |
| `.github/workflows/build-ios.yml` | GitHub Actions: build su runner macOS → **IPA non firmata** come artefatto |
| `scripts/test-clearkey-ffmpeg.ps1` | Test della pipeline ClearKey su PC con FFmpeg (nessun iPhone richiesto) |
| `web/player.html` | Bonus: player web dash.js per verificare MPD/KID/Key in 10 secondi su desktop |

## Compilazione con GitHub Actions (non serve un Mac)

Il workflow usa un runner `macos-15` con Xcode: genera il progetto con XcodeGen, risolve le dipendenze SPM (KSPlayer 2.3.4 → FFmpegKit ~900 MB) e produce un'**IPA non firmata**.

1. Push su `main` (o avvia manualmente *build-ios* da Actions → *Run workflow*).
2. Al termine (≈15-25 min la prima volta, il clone SPM è pesante) apri la run e scarica l'artefatto **`DashClearKey-unsigned-ipa`**.
3. Installa l'IPA sull'iPhone con **Sideloadly** (funziona da Windows):
   - Scarica [Sideloadly](https://sideloadly.io/) e installa anche iTunes (driver Apple).
   - Collega l'iPhone, trascina l'IPA, inserisci il tuo **Apple ID** → Sideloadly firma e installa.
   - Con un Apple ID **gratuito**: l'app scade dopo 7 giorni (basta reinstallarla); massimo 3 app laterali.
   - Con un account **Developer a pagamento** ($99/anno): firma con certificato proprio, dura 1 anno — in quel caso puoi anche firmare direttamente in CI aggiungendo i secrets (certificato p12 + provisioning profile).

In alternativa ad AltStore/Sideloadly funziona anche il flusso inverso: apri il progetto in Xcode su un Mac e fai Run.

> Nota licenze: KSPlayer 2.3.4 e FFmpegKit sono **GPL**. Per un'app di test personale nessun problema; se un giorno distribuisci un'app commerciale basata su questi componenti serve la loro licenza LGPL a pagamento (o un engine custom come alternative).

## Verificare tutto su PC prima dell'iPhone

La pipeline è identica a quella dell'app, quindi puoi provarla subito in locale:

```powershell
# decifra e decodifica un frame dello stream demo (testato, funzionante)
.\scripts\test-clearkey-ffmpeg.ps1
```

equivalente a:

```powershell
ffmpeg -ss 10 -cenc_decryption_key 166634C675823C235A4A9446FAD52E4D `
  -i "https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd" `
  -map 0:v:0 -frames:v 1 -update 1 -y frame.png
```

Con la chiave giusta il frame viene decodificato; **senza** chiave FFmpeg produce una cascata di errori H.264 (`non-existing PPS`, `invalid data`) — dimostrazione che il contenuto è davvero cifrato e la chiave serve.

Oppure apri `web/player.html` in Chrome/Edge/Firefox (ClearKey via EME funziona solo lì; Safari/iOS non lo supporta — ed è il motivo di quest'app).

## Stream demo precaricato

[Asset di test Axinom](https://github.com/Axinom/dash-test-vectors) "MultiDRM SingleKey", versione ClearKey:

| Campo | Valore |
|---|---|
| MPD | `https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd` |
| KID | `9EB4050DE44B4802932E27D75083E266` (nel manifest: `9eb4050d-e44b-4802-932e-27d75083e266`) |
| Key | `166634C675823C235A4A9446FAD52E4D` |
| Contenuto | H.264 (fino a 4K) + HEVC + AAC, 12 min, schema **cenc** |

## Usare i tuoi stream

L'app accetta:

- **MPD**: qualunque URL http/https di manifest DASH (SegmentTemplate/SegmentList, on-demand o live).
- **KID**: 32 hex, UUID con trattini, o base64/base64url (16 byte). Usato solo come verifica, nel player è la key a decifrare.
- **Key**: 32 hex oppure base64/base64url (16 byte). Arriva a FFmpeg come `cenc_decryption_key`.

Limiti noti:

- **Una sola chiave per stream** (`cenc_decryption_key`): per asset multi-key servirebbe l'opzione `cenc_decryption_keys` (KID→key, presente in FFmpeg ≥ 7, non nella 6.1 usata da KSPlayer 2.3.4).
- **Solo ffmpeg 6.1 sotto**: se ti serve qualcosa di più recente (AV1, HEVC Dolby, ecc.) si valuta l'upgrade a un engine custom su FFmpegKit 9.
- I segmenti devono essere MP4 fMP4 (CENC/CBCS): non copre WebM cifrato.

## Risoluzione problemi

- **La build CI fallisce su KSPlayer/StrictConcurrency**: KSPlayer 2.3.4 usa `.enableExperimentalFeature("StrictConcurrency")`, supportato anche dai compilatori Swift 6; se il runner aggiornato dovesse lamentarsi, blocca Xcode nella run: `sudo xcode-select -s /Applications/Xcode_15.4.app` come step prima del build.
- **Prima build lenta**: è il clone SPM di FFmpegKit (~900 MB). Le successive (cache Actions) sono molto più veloci.
- **Stream non parte**: verifica KID/Key su PC con lo script ffmpeg sopra; se lì funziona e in app no, controlla che il manifest sia raggiungibile dal telefono (la build di test ha ATS disattivato, quindi anche http va bene).
- **Audio/qualità**: nel player usa il pulsante info per bitrate/buffer e i menu per cambiare traccia/qualità.

## Requisiti

- iOS 16+ (iPhone/iPad) per l'app; Xcode 16 (runner `macos-15`) per la build.
- FFmpeg 5.1+ per lo script di test locale (opzione `cenc_decryption_key` del demuxer DASH).
