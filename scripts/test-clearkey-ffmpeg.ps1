<#
.SYNOPSIS
  Test rapido di uno stream DASH ClearKey con FFmpeg (senza iPhone).
.DESCRIPTION
  Decifra e decodifica un frame dal MPD usando l'opzione cenc_decryption_key
  del demuxer DASH: e' la stessa pipeline usata dall'app iOS (KSPlayer/FFmpegKit).
  Richiede ffmpeg nel PATH (testato con ffmpeg 9.0.2 full build di gyan.dev).
.EXAMPLE
  .\test-clearkey-ffmpeg.ps1
  .\test-clearkey-ffmpeg.ps1 -Mpd "https://esempio/manifest.mpd" -Key AABB... -Seconds 30
#>
param(
    [string]$Mpd = "https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd",
    [string]$Key = "166634C675823C235A4A9446FAD52E4D",
    [double]$Seconds = 10,
    [string]$Out = "$PSScriptRoot\decoded_frame.png"
)

Write-Host "Stream : $Mpd"
Write-Host "Key    : $Key"
Write-Host "Frame  : $Seconds s -> $Out"
Write-Host ""

# NOTA: -ss PRIMA di -i = seek lato demuxer DASH (salta i segmenti + decifra)
ffmpeg -hide_banner -loglevel warning -ss $Seconds -cenc_decryption_key $Key -i $Mpd -map 0:v:0 -frames:v 1 -update 1 -y $Out
if ($LASTEXITCODE -eq 0 -and (Test-Path $Out)) {
    Write-Host ""
    Write-Host "OK: segmento DASH decifrato e decodificato correttamente ($Out)" -ForegroundColor Green
} else {
    Write-Host ""
    Write-Host "FALLITO: chiave errata, stream cifrato o URL non raggiungibile." -ForegroundColor Red
    exit 1
}
