#Requires -Version 5.1
<#
.SYNOPSIS
    Запуск всего проекта одной командой: Docker-инфраструктура + backend + worker + frontend.

.DESCRIPTION
    Dev-запуск проекта (food: frontend Nuxt + backend NestJS):
      1. Инфраструктура: postgres (:5432), redis (:6379), mailhog (:1025/:8025)
         через docker compose (backend/docker-compose.yml) — если порты не заняты.
      2. Зависимости: npm install, если node_modules отсутствует.
      3. Компоненты в отдельных окнах PowerShell:
         - backend-api    (:4000)  npm run start:dev    (NestJS, --watch)
         - backend-worker               npm run worker:dev  (BullMQ, tsx --watch)
         - frontend       (:3000)  npm run dev        (Nuxt)
      4. Ожидание готовности API (/health/ready) и фронтенда (:3000).

    Повторный запуск без ключей пропускает уже работающие компоненты.
    Ключ -Force сначала останавливает все запущенные компоненты проекта
    (включая дубликаты) и стартует всё заново.

.PARAMETER Force
    Остановить запущенные компоненты проекта и запустить всё заново.

.PARAMETER NoInfra
    Не поднимать Docker-инфраструктуру (использовать уже запущенную).

.EXAMPLE
    .\start.cmd
    .\start.cmd -Force
    .\start.cmd -NoInfra
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$NoInfra
)

$ErrorActionPreference = 'Stop'

$Root        = $PSScriptRoot
$Backend     = Join-Path $Root 'backend'
$Frontend    = Join-Path $Root 'frontend'
$ComposeFile = Join-Path $Backend 'docker-compose.yml'
$ApiPort     = 4000  # backend/.env -> PORT
$WebPort     = 3000  # дефолт Nuxt (backend/.env -> FRONTEND_BASE_URL=http://localhost:3000)

if (-not (Test-Path $Backend))  { Write-Host "[x] нет каталога backend рядом со скриптом"  -ForegroundColor Red; exit 1 }
if (-not (Test-Path $Frontend)) { Write-Host '[x] нет каталога frontend рядом со скриптом' -ForegroundColor Red; exit 1 }

function Write-Step { param([string]$Msg) Write-Host ''; Write-Host "==> $Msg" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Msg) Write-Host "  [ok] $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "  [!] $Msg" -ForegroundColor Yellow }
function Write-Err  { param([string]$Msg) Write-Host "  [x] $Msg" -ForegroundColor Red }

function Test-Port {
    param([int]$Port)
    # Nuxt может слушать ::1 (IPv6), Nest — 0.0.0.0/::: проверяем оба стека.
    foreach ($target in @('127.0.0.1', '::1')) {
        try {
            $client = New-Object System.Net.Sockets.TcpClient($target, $Port)
            $client.Close()
            return $true
        } catch { }
    }
    return $false
}

function Get-NodeProcesses {
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue
}

# Компоненты проекта: npm-обёртки и их дети (nest / tsx / nuxt / скомпилированный main).
function Get-ProjectNodeProcesses {
    $patterns = @(
        'npm-cli\.js run (start:dev|worker:dev|dev)\b',
        'nest\.js.*--watch',
        'dist[/\\]src[/\\]main',
        'dist[/\\]src[/\\]worker',
        'watch src[/\\]worker\.ts',
        'nuxi\.mjs'
    )
    $found = @()
    foreach ($p in (Get-NodeProcesses)) {
        if (-not $p.CommandLine) { continue }
        foreach ($pat in $patterns) {
            if ($p.CommandLine -match $pat) { $found += $p; break }
        }
    }
    return $found
}

function Test-WorkerRunning {
    foreach ($p in (Get-NodeProcesses)) {
        if ($p.CommandLine -and $p.CommandLine -match 'watch src[/\\]worker\.ts|dist[/\\]src[/\\]worker') { return $true }
    }
    return $false
}

function Stop-ProjectProcesses {
    $found = Get-ProjectNodeProcesses
    if ($found.Count -eq 0) { Write-Ok 'запущенных компонентов проекта не найдено'; return }
    foreach ($p in $found) {
        Write-Host ("  остановка pid={0}" -f $p.ProcessId)
        try { taskkill /PID $p.ProcessId /T /F 2>$null | Out-Null } catch { }
    }
    # Дождаться освобождения портов (иначе новый backend поймает EADDRINUSE).
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Port $ApiPort) -and -not (Test-Port $WebPort)) { break }
        Start-Sleep -Milliseconds 500
    }
}

function Start-ComponentWindow {
    param([string]$Title, [string]$Dir, [string]$NpmScript)
    $cmd = "`$Host.UI.RawUI.WindowTitle='$Title'; Set-Location -LiteralPath '$Dir'; npm run $NpmScript"
    Start-Process -FilePath 'powershell' -ArgumentList @('-NoProfile', '-NoExit', '-Command', $cmd) | Out-Null
}

function Wait-HttpOk {
    param([string]$Url, [int]$TimeoutSec, [string]$Label)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
            if ($r.StatusCode -lt 400) { Write-Ok "$Label готов ($Url)"; return $true }
        } catch { }
        Start-Sleep -Seconds 2
    }
    Write-Warn "$Label не ответил за $TimeoutSec c — смотрите его окно"
    return $false
}

Write-Host '=== Запуск проекта: frontend (Nuxt :3000) + backend (NestJS :4000) ===' -ForegroundColor White

# --- 1. Инфраструктура ---
Write-Step 'Инфраструктура: postgres / redis / mailhog'
if ($NoInfra) {
    Write-Warn 'пропущена (-NoInfra)'
} elseif ((Test-Port 5432) -and (Test-Port 6379)) {
    Write-Ok 'postgres (:5432) и redis (:6379) уже запущены — пропуск'
} else {
    $LASTEXITCODE = 0
    try { docker info *> $null } catch { $LASTEXITCODE = 1 }
    if ($LASTEXITCODE -ne 0) {
        Write-Err 'Docker недоступен. Запустите Docker Desktop и повторите (или .\start.cmd -NoInfra, если инфраструктура уже работает).'
        exit 1
    }
    Write-Host '  docker compose up -d postgres redis mailhog ...'
    docker compose -f $ComposeFile up -d postgres redis mailhog
    $deadline = (Get-Date).AddSeconds(60)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        if ((Test-Port 5432) -and (Test-Port 6379)) { $ready = $true; break }
        Start-Sleep -Seconds 2
    }
    if ($ready) { Write-Ok 'инфраструктура готова' }
    else { Write-Err 'инфраструктура не поднялась за 60 c — проверьте Docker'; exit 1 }
}

# --- 2. Зависимости ---
Write-Step 'Зависимости (npm)'
foreach ($dir in @($Backend, $Frontend)) {
    $name = Split-Path $dir -Leaf
    if (Test-Path (Join-Path $dir 'node_modules')) {
        Write-Ok "$name : node_modules есть"
    } else {
        Write-Host "  npm install в $name ..."
        Push-Location $dir
        try { npm install } finally { Pop-Location }
    }
}

# --- 3. Состояние компонентов ---
Write-Step 'Состояние компонентов'
$backendUp  = Test-Port $ApiPort
$frontendUp = Test-Port $WebPort
$workerUp   = Test-WorkerRunning
if ($backendUp)           { Write-Ok "backend уже отвечает на :$ApiPort" }          else { Write-Warn "backend не запущен" }
if ($workerUp)            { Write-Ok 'worker уже запущен' }                        else { Write-Warn 'worker не запущен' }
if ($frontendUp)          { Write-Ok "frontend уже отвечает на :$WebPort" }         else { Write-Warn 'frontend не запущен' }

if ($Force) {
    Write-Step 'Остановка запущенных компонентов (-Force)'
    Stop-ProjectProcesses
    $backendUp = $false; $workerUp = $false; $frontendUp = $false
}

# --- 4. Запуск (каждый компонент в своём окне) ---
Write-Step 'Запуск компонентов'
$apiStarted = $false; $workerStarted = $false; $webStarted = $false
if ($Force -or -not $backendUp) {
    Start-ComponentWindow "backend-api (:$ApiPort)" $Backend 'start:dev'
    $apiStarted = $true
    Write-Ok "backend-api : окно запущено (npm run start:dev)"
} else {
    Write-Ok "backend-api : уже работает, пропуск"
}
if ($Force -or -not $workerUp) {
    Start-ComponentWindow 'backend-worker' $Backend 'worker:dev'
    $workerStarted = $true
    Write-Ok 'backend-worker : окно запущено (npm run worker:dev)'
} else {
    Write-Ok 'backend-worker : уже работает, пропуск'
}
if ($Force -or -not $frontendUp) {
    Start-ComponentWindow "frontend (:$WebPort)" $Frontend 'dev'
    $webStarted = $true
    Write-Ok "frontend : окно запущено (npm run dev)"
} else {
    Write-Ok "frontend : уже работает, пропуск"
}

# --- 5. Ожидание готовности ---
if ($apiStarted) { Wait-HttpOk "http://localhost:$ApiPort/health/ready" 90 'backend'  | Out-Null }
if ($webStarted) { Wait-HttpOk "http://localhost:$WebPort" 120 'frontend' | Out-Null }

# --- Итог ---
Write-Step 'Готово'
Write-Host "  Фронтенд:  http://localhost:$WebPort"
Write-Host "  API:       http://localhost:$ApiPort/api/v1"
Write-Host "  Health:    http://localhost:$ApiPort/health/ready"
Write-Host '  MailHog:   http://localhost:8025 (dev-письма SMTP)'
Write-Host ''
Write-Host '  Логи каждого компонента — в отдельных окнах (backend-api / backend-worker / frontend).'
Write-Host '  Остановка: закрыть окна; перезапуск начисто: .\start.cmd -Force'