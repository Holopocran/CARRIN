param (
    [string]$tag = "v1.3.610",
    [string]$apkPath = "C:\dev\CARRIN\build\app\outputs\flutter-apk\carrin_v1.3.610.apk",
    [string]$releaseTitle = "CARRIN v1.3.610",
    [string]$releaseNotes = "Notificações push em tempo real com app fechado via Firebase e download/instalação direta."
)

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class CredManager {
    [DllImport("Advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CredRead(string target, int type, int reservedFlag, out IntPtr credentialPtr);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CREDENTIAL {
        public int Flags;
        public int Type;
        public string TargetName;
        public string Comment;
        public long LastWritten;
        public int CredentialBlobSize;
        public IntPtr CredentialBlob;
        public int Persist;
        public int AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    public static string GetPassword(string target) {
        IntPtr credPtr;
        if (CredRead(target, 1, 0, out credPtr)) {
            CREDENTIAL cred = (CREDENTIAL)Marshal.PtrToStructure(credPtr, typeof(CREDENTIAL));
            byte[] b = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, b, 0, cred.CredentialBlobSize);
            string s2 = Encoding.UTF8.GetString(b);
            if (s2.StartsWith("ghp_") || s2.StartsWith("github_pat_")) return s2;
            return Encoding.Unicode.GetString(b);
        }
        return null;
    }
}
"@

$token = [CredManager]::GetPassword("git:https://github.com")
if (-not $token) {
    $token = [CredManager]::GetPassword("GitHub - https://api.github.com/wmartins090-web")
}

if (-not $token) {
    Write-Error "Token GitHub nao encontrado no Gerenciador de Credenciais."
    exit 1
}

$headers = @{
    "Authorization" = "Bearer $token"
    "Accept" = "application/vnd.github.v3+json"
    "User-Agent" = "CARRIN-Releaser"
}

$repo = "Holopocran/CARRIN"

if (-not (Test-Path $apkPath)) {
    Write-Error "APK nao encontrado em $apkPath"
    exit 1
}

Write-Output "Verificando release $tag no GitHub..."
$release = $null
try {
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/tags/$tag" -Headers $headers -Method Get
    Write-Output "Release existente encontrada: ID $($release.id)"
} catch {
    Write-Output "Criando nova release para a tag $tag..."
    $bodyObj = @{
        tag_name = $tag
        name = $releaseTitle
        body = $releaseNotes
        draft = $false
        prerelease = $false
    }
    $jsonBody = $bodyObj | ConvertTo-Json
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases" -Headers $headers -Method Post -Body $jsonBody -ContentType "application/json; charset=utf-8"
    Write-Output "Release criada com sucesso! ID: $($release.id)"
}

$releaseId = $release.id
if (-not $releaseId) {
    Write-Error "Nao foi possivel obter o ID da release no GitHub."
    exit 1
}

$assetName = [System.IO.Path]::GetFileName($apkPath)

if ($release.assets) {
    $existing = $release.assets | Where-Object { $_.name -eq $assetName }
    if ($existing) {
        Write-Output "Removendo asset antigo ID $($existing.id)..."
        Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/assets/$($existing.id)" -Headers $headers -Method Delete
        Start-Sleep -Seconds 2
    }
}

Write-Output "Fazendo upload de $assetName ($([math]::Round((Get-Item $apkPath).Length / 1MB, 1)) MB) para a release..."
$uploadUrl = "https://uploads.github.com/repos/$repo/releases/$releaseId/assets?name=$assetName"

& curl.exe -s -X POST `
    -H "Authorization: Bearer $token" `
    -H "Accept: application/vnd.github.v3+json" `
    -H "Content-Type: application/vnd.android.package-archive" `
    --data-binary "@$apkPath" `
    "$uploadUrl"

Write-Output "`nUpload concluido! Verificando link publico..."
Start-Sleep -Seconds 4

$check = & curl.exe -L -I -s "https://github.com/$repo/releases/download/$tag/$assetName" | Select-String "HTTP/|Content-Type|Content-Length"
Write-Output $check

# Upload automatico para Cloudflare R2 CDN (Edge rapido e espelho de contingencia)
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Atualizacao automatica do version.json local antes do upload
$repoRoot = Split-Path -Parent $scriptDir
$localVersionJson = Join-Path $repoRoot "version.json"
$cleanVersion = $tag.TrimStart('v')
$buildNum = 0
if ($cleanVersion -match '\.(\d+)$') {
    $buildNum = [int]$matches[1]
} elseif ($cleanVersion -match '^\d+$') {
    $buildNum = [int]$cleanVersion
}

$r2CredPath = Join-Path $scriptDir "r2_credentials.json"
$hasR2Creds = Test-Path $r2CredPath
$defaultApkUrl = if ($hasR2Creds) {
    "https://pub-4bdefe4ec784476eae543ebde4bd2f20.r2.dev/$assetName"
} else {
    "https://github.com/$repo/releases/download/$tag/$assetName"
}

$notesArray = @($releaseNotes -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
if ($notesArray.Count -eq 0) {
    $notesArray = @($releaseNotes)
}

$vData = [ordered]@{
    version = $cleanVersion
    build_number = $buildNum
    release_date = (Get-Date).ToString("yyyy-MM-dd")
    title = $releaseTitle
    release_notes = $notesArray
    apk_url = $defaultApkUrl
    size_bytes = (Get-Item $apkPath).Length
    is_active = $true
    force_update = $false
}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$jsonContent = $vData | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($localVersionJson, $jsonContent, $utf8NoBom)
Write-Output "Arquivo version.json atualizado automaticamente (UTF-8 sem BOM) para v$cleanVersion (build $buildNum)."

Write-Output "`nFazendo upload para Cloudflare R2 (CDN Global sem egress)..."
$r2Script = Join-Path $scriptDir "upload_to_r2.py"
$r2Success = $false
if ($hasR2Creds -and (Test-Path $r2Script)) {
    & python -X utf8 $r2Script -a "$apkPath" -v "$tag"
    if ($LASTEXITCODE -eq 0) {
        $r2Success = $true
    }
} else {
    Write-Warning "Credenciais/script do Cloudflare R2 indisponiveis neste ambiente; usando GitHub Releases como URL principal."
}

# Verificacao rigorosa: SO disparar push apos o arquivo estar 100% online no servidor
$serverReady = $false
$localBytes = (Get-Item $apkPath).Length

Write-Output "`n[CHECK DE SEGURANÇA] Validando se o APK e version.json estão 100% disponíveis nos servidores antes de enviar o push..."

# 1. Checa Cloudflare R2
$r2CredPath = Join-Path $scriptDir "r2_credentials.json"
if (Test-Path $r2CredPath) {
    $r2Cred = Get-Content $r2CredPath -Raw | ConvertFrom-Json
    $r2ApkUrl = "$($r2Cred.public_base_url.TrimEnd('/'))/$assetName"
    $r2VersionUrl = "$($r2Cred.public_base_url.TrimEnd('/'))/version.json"

    for ($i = 1; $i -le 6; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri $r2ApkUrl -Method Head -TimeoutSec 10 -UseBasicParsing
            if ($resp.StatusCode -eq 200 -and $resp.Headers["Content-Length"] -eq $localBytes) {
                Write-Output "[OK] APK confirmado no Cloudflare R2 com tamanho exato ($localBytes bytes)!"
                $serverReady = $true
                break
            }
        } catch {
            Write-Output "Tentativa $($i) - Aguardando propagacao na CDN do Cloudflare R2..."
            Start-Sleep -Seconds 3
        }
    }
}

# 2. Se R2 não foi validado, checa GitHub Releases
if (-not $serverReady) {
    $ghUrl = "https://github.com/$repo/releases/download/$tag/$assetName"
    try {
        $ghResp = Invoke-WebRequest -Uri $ghUrl -Method Head -TimeoutSec 10 -UseBasicParsing -MaximumRedirection 5
        if ($ghResp.StatusCode -eq 200) {
            Write-Output "[OK] APK confirmado disponível no GitHub Releases!"
            $serverReady = $true
        }
    } catch {
        Write-Warning "Não foi possível confirmar o download no GitHub Releases: $_"
    }
}

if (-not $serverReady) {
    Write-Error "[BLOQUEIO DE SEGURANÇA] O APK ainda não foi confirmado como acessível para download nos servidores (R2 ou GitHub). A notificação push NÃO será enviada para evitar alertar usuários antes do arquivo estar pronto."
    exit 1
}

Write-Output "`n[CONFIRMADO] O arquivo subiu com sucesso e está 100% pronto para download!"

# Disparo automatico de Notificacao Push via Firebase FCM
Write-Output "`nDisparando notificacao push FCM para todos os usuarios instalados..."
$fcmScript = Join-Path $scriptDir "send_fcm_notification.py"
if (Test-Path $fcmScript) {
    $env:PYTHONUTF8 = "1"
    & python -X utf8 $fcmScript -v "$tag" -b "$releaseNotes"
} else {
    Write-Warning "Script send_fcm_notification.py nao encontrado em $fcmScript"
}
