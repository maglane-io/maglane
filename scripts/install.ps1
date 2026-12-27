# Install Maglane:  irm https://maglane.io/install.ps1 | iex
# Local demo:       & ([scriptblock]::Create((irm https://maglane.io/install.ps1))) -Demo
#                   (or set $env:MAGLANE_DEMO = "1" before irm ... | iex)
param([switch]$Demo)

$ErrorActionPreference = "Stop"

function Get-MaglaneSetting([string]$name, [string]$default = "") {
  $value = [Environment]::GetEnvironmentVariable("MAGLANE_$name")
  if (-not $value) {
    $value = [Environment]::GetEnvironmentVariable("MAGPIE_$name")
  }
  if ($value) { return $value }
  return $default
}

$repoOwner = Get-MaglaneSetting "REPO_OWNER" "maglane-io"
$repoName  = Get-MaglaneSetting "REPO_NAME" "maglane"
$repoRef   = Get-MaglaneSetting "REPO_REF" "master"
$repoRefPath = if ($repoRef -like "refs/*") { $repoRef } else { "refs/heads/$repoRef" }

$demoMode = $Demo.IsPresent -or ((Get-MaglaneSetting "DEMO") -eq "1")
$installDir = if ($demoMode) { Get-MaglaneSetting "DEMO_INSTALL_DIR" "maglane-demo" } else { Get-MaglaneSetting "INSTALL_DIR" "maglane" }

if ([string]::IsNullOrWhiteSpace($installDir) -or $installDir -eq "\") {
  throw "MAGLANE_INSTALL_DIR must not be empty or '\'."
}

$composeUrl = Get-MaglaneSetting "COMPOSE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/docker-compose.yml"

$envExampleUrl = Get-MaglaneSetting "ENV_EXAMPLE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/.env.example"

$productionComposeUrl = Get-MaglaneSetting "PRODUCTION_COMPOSE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/docker-compose.production.yml"

$demoComposeUrl = Get-MaglaneSetting "DEMO_COMPOSE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/docker-compose.demo.yml"

function Test-Command([string]$name) {
  return $null -ne (Get-Command $name -ErrorAction SilentlyContinue)
}

if (-not (Test-Command "docker")) {
  throw "Docker is required but was not found in PATH. Install Docker Desktop."
}

function Invoke-NativeCommand {
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [Parameter()][string[]]$Arguments = @(),
    [switch]$Quiet
  )

  $oldPreference = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    if ($Quiet) {
      & $FilePath @Arguments 1>$null 2>$null
    } else {
      # Out-Host keeps the command's output out of this function's return value.
      & $FilePath @Arguments | Out-Host
    }
    return $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $oldPreference
  }
}

function Invoke-NativeOrThrow {
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [Parameter()][string[]]$Arguments = @(),
    [Parameter(Mandatory)][string]$What
  )

  $exitCode = Invoke-NativeCommand -FilePath $FilePath -Arguments $Arguments
  if ($exitCode -ne 0) {
    throw "$What failed (exit code $exitCode)."
  }
}

function Get-DockerInfoText {
  $oldPreference = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    $text = (& cmd /d /c "docker info 2>&1" | Out-String).Trim()
    $exitCode = $LASTEXITCODE
    return @{ ExitCode = $exitCode; Text = $text }
  } finally {
    $ErrorActionPreference = $oldPreference
  }
}

function Get-ComposeCommand {
  $exitCode = Invoke-NativeCommand -FilePath "docker" -Arguments @("compose", "version") -Quiet
  if ($exitCode -eq 0) {
    return @{ FilePath = "docker"; BaseArgs = @("compose") }
  }
  if (Test-Command "docker-compose") {
    return @{ FilePath = "docker-compose"; BaseArgs = @() }
  }
  throw "Docker Compose is required but was not found. Install Docker Desktop or docker-compose."
}

$compose = Get-ComposeCommand
$composeFile = $compose.FilePath
$composeBaseArgs = $compose.BaseArgs

if ((Invoke-NativeCommand -FilePath "docker" -Arguments @("info") -Quiet) -ne 0) {
  $details = (Get-DockerInfoText).Text
  $message = "Docker daemon not reachable from this PowerShell session."
  if (-not [string]::IsNullOrWhiteSpace($details)) {
    $message += "`n`nDocker output:`n$details"
  }
  $message += "`n`nTips:`n- Ensure Docker Desktop shows 'Docker is running'`n- Try: docker context ls; docker context use default`n- If you're using WSL, ensure WSL integration is enabled"
  throw $message
}

$force = (Get-MaglaneSetting "FORCE") -eq "1"

function Download-File([string]$url, [string]$dest) {
  $params = @{ Uri = $url; OutFile = $dest }
  if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey("UseBasicParsing")) {
    $params.UseBasicParsing = $true
  }
  Invoke-WebRequest @params
}

function New-RandomHex([int]$bytes) {
  $buffer = New-Object byte[] $bytes
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }
  return -join ($buffer | ForEach-Object { $_.ToString("x2") })
}

$demoProject = "maglane-demo"
$demoMarker = ".maglane-demo"
$demoMarkerVersion = "1"
$demoMinCompose = [version]"2.24.4"

function Get-ComposeVersionText {
  $oldPreference = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    return (& $composeFile @($composeBaseArgs + @("version", "--short")) 2>$null | Out-String).Trim()
  } finally {
    $ErrorActionPreference = $oldPreference
  }
}

# True when the Compose version text ("2.24.4", "v2.29.1", "2.24.6-desktop.1")
# is at least the given version.
function Test-ComposeVersion([string]$text, [version]$minimum) {
  if ($text -notmatch '^v?(\d+)\.(\d+)(?:\.(\d+))?') { return $false }
  $patch = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
  $found = [version]::new([int]$Matches[1], [int]$Matches[2], $patch)
  return $found -ge $minimum
}

# A folder is a demo folder only when this installer wrote it: it holds the
# marker file and a .env that names the maglane-demo Compose project.
function Test-InstallerDemoFolder([string]$dir) {
  if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $false }
  $marker = Join-Path $dir $demoMarker
  $envFile = Join-Path $dir ".env"
  if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { return $false }
  if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) { return $false }
  $markerOk = @(Get-Content -LiteralPath $marker | Where-Object { $_ -match '^version=\d+$' }).Count -gt 0
  $envOk = @(Get-Content -LiteralPath $envFile | Where-Object { $_ -ceq "COMPOSE_PROJECT_NAME=$demoProject" }).Count -gt 0
  return $markerOk -and $envOk
}

# Demo folders created before the demo-only names stored the settings under
# the names the base Compose file reads. Copy them to the MAGLANE_DEMO_* names
# the overlay reads, so the existing database still accepts its credentials
# and the stored proxies still decrypt with the same key. Like Compose, the
# last assignment of a name wins.
function Update-DemoEnvFile([string]$envFile) {
  $text = [IO.File]::ReadAllText($envFile)
  $lines = @($text -split "\r?\n")
  $added = @()
  foreach ($name in @("DB_USERNAME", "DB_PASSWORD", "DB_NAME", "PROXY_ENCRYPTION_KEY", "JWT_SECRET")) {
    if (@($lines | Where-Object { $_.StartsWith("MAGLANE_DEMO_$name=", [StringComparison]::Ordinal) }).Count -gt 0) { continue }
    $old = @($lines | Where-Object { $_.StartsWith("$name=", [StringComparison]::Ordinal) } | Select-Object -Last 1)
    if ($old.Count -eq 0) { continue }
    $added += "MAGLANE_DEMO_$name=" + $old[0].Substring("$name=".Length)
  }
  if ($added.Count -eq 0) { return }
  $prefix = if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { "`n" } else { "" }
  $block = @("# Demo-only names, copied from the lines above.") + $added
  [IO.File]::AppendAllText($envFile, $prefix + ($block -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
}

# Runs a demo Compose command. It always names the demo project, both Compose
# files and the demo .env, and hides inherited COMPOSE_* variables while it
# runs (they are restored afterwards), so an exported COMPOSE_PROJECT_NAME or
# COMPOSE_FILE can never point it at another installation. An exported instance
# ID belongs to another backend, so it is hidden too. Paths are relative
# to the demo folder, which must be the current location.
function Invoke-DemoCompose([string[]]$Arguments, [string]$What) {
  $saved = @(Get-ChildItem -Path Env: | Where-Object { $_.Name -match '^(COMPOSE_|(MAGLANE|MAGPIE)_INSTANCE_ID)' })
  foreach ($variable in $saved) { Remove-Item -LiteralPath "Env:$($variable.Name)" }
  try {
    $demoArgs = @("--env-file", ".env", "-p", $demoProject, "-f", "docker-compose.yml", "-f", "docker-compose.demo.yml")
    Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeBaseArgs + $demoArgs + $Arguments) -What $What
  } finally {
    foreach ($variable in $saved) { Set-Item -LiteralPath "Env:$($variable.Name)" -Value $variable.Value }
  }
}

if ($demoMode) {
  $composeVersion = Get-ComposeVersionText
  if (-not (Test-ComposeVersion $composeVersion $demoMinCompose)) {
    $found = if ($composeVersion) { $composeVersion } else { "unknown" }
    throw "The demo needs Docker Compose $demoMinCompose or newer; found: $found. It uses the Compose !override and !reset tags to publish only 127.0.0.1 ports. Update Docker Desktop or the Docker Compose plugin and try again."
  }

  $demoReused = $false
  if (Test-Path -LiteralPath $installDir) {
    if (-not (Test-InstallerDemoFolder $installDir)) {
      throw "Refusing to use $installDir`: it exists but was not created by the Maglane demo installer. Nothing was changed. Delete it or set MAGLANE_DEMO_INSTALL_DIR to another folder."
    }
    if ($force) {
      Write-Host "Removing the existing demo and its data..."
      Push-Location -LiteralPath $installDir
      try {
        Invoke-DemoCompose @("down", "-v", "--remove-orphans") "docker compose down"
      } finally {
        Pop-Location
      }
      Remove-Item -LiteralPath $installDir -Recurse -Force
    } else {
      Write-Host "Found an existing demo in $installDir; reusing its settings and data."
      $demoReused = $true
      Update-DemoEnvFile (Join-Path (Resolve-Path -LiteralPath $installDir).ProviderPath ".env")
    }
  }

  if (-not $demoReused) {
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    # Throwaway secrets: the demo holds no real proxies or credentials.
    $separator = [IO.Path]::PathSeparator
    $demoKey = New-RandomHex 32
    $demoEnv = @(
      "# Maglane demo settings, generated by install.ps1 -Demo.",
      "# Remove the demo from this folder with:",
      "#   docker compose --env-file .env -p $demoProject -f docker-compose.yml -f docker-compose.demo.yml down -v",
      "COMPOSE_PROJECT_NAME=$demoProject",
      "COMPOSE_FILE=docker-compose.yml${separator}docker-compose.demo.yml",
      # Demo-only names: values exported for another installation must never
      # become the demo's key, JWT secret or database credentials. The base
      # file still requires PROXY_ENCRYPTION_KEY; the overlay replaces it.
      "PROXY_ENCRYPTION_KEY=$demoKey",
      "MAGLANE_DEMO_PROXY_ENCRYPTION_KEY=$demoKey",
      "MAGLANE_DEMO_JWT_SECRET=$(New-RandomHex 32)",
      "MAGLANE_DEMO_DB_NAME=maglane",
      "MAGLANE_DEMO_DB_USERNAME=maglane_demo_$(New-RandomHex 4)",
      "MAGLANE_DEMO_DB_PASSWORD=$(New-RandomHex 20)"
    )
    $utf8 = [Text.UTF8Encoding]::new($false)
    $installPath = (Resolve-Path -LiteralPath $installDir).ProviderPath
    [IO.File]::WriteAllText((Join-Path $installPath ".env"), (($demoEnv -join "`n") + "`n"), $utf8)
    $markerLines = @(
      "# Created by the Maglane demo installer (install.ps1 -Demo).",
      "# The installer reuses or removes this folder only while this file exists.",
      "version=$demoMarkerVersion"
    )
    [IO.File]::WriteAllText((Join-Path $installPath $demoMarker), (($markerLines -join "`n") + "`n"), $utf8)
  }

  Write-Host "Downloading docker-compose.yml..."
  Download-File $composeUrl (Join-Path $installDir "docker-compose.yml")
  Write-Host "Downloading docker-compose.demo.yml..."
  Download-File $demoComposeUrl (Join-Path $installDir "docker-compose.demo.yml")

  Set-Location -LiteralPath $installDir
  Write-Host "Pulling images..."
  Invoke-DemoCompose @("pull") "docker compose pull"
  Write-Host "Starting the Maglane demo..."
  Invoke-DemoCompose @("up", "-d") "docker compose up"
  if ($demoReused) {
    # Compose does not notice changes to inline configs; restart the target.
    Invoke-DemoCompose @("up", "-d", "--no-deps", "--force-recreate", "demo-target") "docker compose up demo-target"
  }
  Write-Host "Seeding the demo (the first start takes a minute or two)..."
  Invoke-DemoCompose @("run", "--rm", "demo-seed") "demo seed"

  $demoDisplay = ((@($composeFile) + $composeBaseArgs + @("--env-file", ".env", "-p", $demoProject, "-f", "docker-compose.yml", "-f", "docker-compose.demo.yml")) -join " ")
  Write-Host "The demo runs in: $installDir"
  Write-Host "Run these from that folder (cd `"$installDir`"):"
  Write-Host "  Stop it:   $demoDisplay stop"
  Write-Host "  Remove it: $demoDisplay down -v"
  Write-Host "             then delete the folder."
  Write-Host "Nothing from the demo carries over to a normal install."
  return
}

# BEGIN shared with install.ps1 and update.ps1. Keep both copies identical.
function Get-DotenvValue([string]$key) {
  $settings = [regex]::Matches($envContent, "(?m)^[ \t]*(?:export[ \t]+)?$key[ \t]*(?:[:=][ \t]*(?<value>[^\r\n]*))?(?=#|\r?$)")
  if ($settings.Count -eq 0) { return "" }
  $value = $settings[$settings.Count - 1].Groups["value"].Value
  if ($value -match '^"(?<quoted>[^"]*)"|^''(?<quoted>[^'']*)''') {
    return $Matches["quoted"]
  }
  return ($value -replace '[ \t]+#.*$', '').TrimEnd()
}

# Runs a read-only docker command without showing its errors.
function Get-DockerOutput([string[]]$Arguments) {
  $oldPreference = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    $lines = @(& docker @Arguments 2>$null | ForEach-Object { "$_" })
    return @{ Ok = ($LASTEXITCODE -eq 0); Lines = $lines }
  } catch {
    return @{ Ok = $false; Lines = @() }
  } finally {
    $ErrorActionPreference = $oldPreference
  }
}

function Get-ContainerEnv([string[]]$Environment, [string]$Name) {
  $line = @($Environment | Where-Object { $_ -and $_.StartsWith("$Name=", [StringComparison]::Ordinal) } | Select-Object -Last 1)
  if ($line.Count -eq 0) { return "" }
  return $line[0].Substring($Name.Length + 1)
}

function Get-ComposeContainer([string]$Project, [string]$Service) {
  $found = Get-DockerOutput @("ps", "-q", "--filter", "label=com.docker.compose.project=$Project",
    "--filter", "label=com.docker.compose.service=$Service", "--filter", "label=com.docker.compose.oneoff=False")
  if (-not $found.Ok -or $found.Lines.Count -eq 0) { return "" }
  return $found.Lines[0]
}

# The backend image has no shell; docker cp also reads stopped containers.
function Get-ContainerFileText([string]$Container, [string]$Path) {
  $copy = [IO.Path]::GetTempFileName()
  try {
    if (-not (Get-DockerOutput @("cp", "-L", "${Container}:$Path", $copy)).Ok) { return "" }
    return [IO.File]::ReadAllText($copy).Trim()
  } catch {
    return ""
  } finally {
    Remove-Item -LiteralPath $copy -Force -ErrorAction SilentlyContinue
  }
}

# IDs are free text. Only accept what a quoted .env value holds literally.
function Test-InstanceId([string]$id) {
  return $id.Length -le 191 -and $id -cmatch '\A[A-Za-z0-9._:/@+-]([A-Za-z0-9 ._:/@+-]*[A-Za-z0-9._:/@+-])?\z'
}

function Write-InstanceIdWarning([string]$reason, [string[]]$owners, [string[]]$live) {
  # $result is Find-InstanceId's. An ID file works without .env unless its ID is
  # known to be the wrong one.
  if ($result.Configured) { return }
  Write-Warning "No instance ID was saved to .env: $reason."
  if ($owners) {
    Write-Warning "  IDs that own rotating proxies:"
    foreach ($id in $owners) { Write-Warning "    $id" }
  }
  if ($live) {
    Write-Warning "  IDs of running backends:"
    foreach ($id in $live) { Write-Warning "    $id" }
  }
  Write-Warning "  A backend opens only the rotating proxies its own ID owns. If they stay closed, set"
  Write-Warning "  MAGLANE_INSTANCE_ID=<ID> in .env to the ID that owns them and run: docker compose up -d backend"
  if (-not $owners) {
    Write-Warning "  To list those IDs, run psql in the postgres container with:"
    Write-Warning "    SELECT DISTINCT instance_id FROM rotating_proxies"
  }
}

# Finds the instance ID an existing backend must keep once its container is
# replaced. An ID that is already configured is returned as Configured, a
# detected one as Detected. Problems only print a warning. An ID file does not
# count as configured when it left all rotating proxies without a running
# backend: a Compose file refreshed without this script makes the backend create
# a new ID.
function Find-InstanceId([string]$Backend, [string]$Project, [string]$ExportedId, [string]$ExportedFile) {
  $result = @{ Configured = ""; Detected = ""; Reason = "" }
  $environment = @()
  if ($Backend) {
    $environment = @((Get-DockerOutput @("inspect", "--format", "{{range .Config.Env}}{{println .}}{{end}}", $Backend)).Lines)
  }
  foreach ($value in @($ExportedId, (Get-DotenvValue "MAGLANE_INSTANCE_ID"), (Get-DotenvValue "MAGPIE_INSTANCE_ID"),
      (Get-ContainerEnv $environment "MAGLANE_INSTANCE_ID"), (Get-ContainerEnv $environment "MAGPIE_INSTANCE_ID"))) {
    if (-not [string]::IsNullOrWhiteSpace($value)) {
      $result.Configured = $value
      return $result
    }
  }
  if (-not $Backend) {
    Write-InstanceIdWarning "no backend container exists to check"
    return $result
  }
  foreach ($path in @($ExportedFile, (Get-DotenvValue "MAGLANE_INSTANCE_ID_FILE"), (Get-DotenvValue "MAGPIE_INSTANCE_ID_FILE"),
      (Get-ContainerEnv $environment "MAGLANE_INSTANCE_ID_FILE"), (Get-ContainerEnv $environment "MAGPIE_INSTANCE_ID_FILE"))) {
    if ([string]::IsNullOrWhiteSpace($path)) { continue }
    $value = Get-ContainerFileText $Backend $path
    if ($value) {
      $result.Configured = $value
      break
    }
  }

  if ((Get-ContainerEnv $environment "DB_HOST") -cne "postgres") {
    Write-InstanceIdWarning "the backend does not use this project's PostgreSQL container"
    return $result
  }
  $postgres = Get-ComposeContainer $Project "postgres"
  if (-not $postgres) {
    Write-InstanceIdWarning "the PostgreSQL container is not running"
    return $result
  }
  $query = "SELECT DISTINCT regexp_replace(instance_id, '[[:cntrl:]]', '?', 'g') FROM rotating_proxies WHERE btrim(COALESCE(instance_id, '')) <> ''"
  $rows = Get-DockerOutput @("exec", "-e", "PGCONNECT_TIMEOUT=10", "-e", "PGOPTIONS=-c statement_timeout=15000", $postgres,
    "psql", "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-U", (Get-ContainerEnv $environment "DB_USERNAME"),
    "-d", (Get-ContainerEnv $environment "DB_NAME"), "-c", $query)
  if (-not $rows.Ok) {
    Write-InstanceIdWarning "the rotating proxies in PostgreSQL could not be read"
    return $result
  }
  $owners = @($rows.Lines | Where-Object { $_ } | Select-Object -Unique)
  if ($owners.Count -eq 0 -or $owners -ccontains $result.Configured) { return $result }

  # Each running backend keeps a heartbeat in Redis. v2.1.0 and older use the
  # magpie: prefix.
  $redisUrl = Get-ContainerEnv $environment "REDIS_URL"
  if (-not $redisUrl) { $redisUrl = Get-ContainerEnv $environment "redisUrl" }
  if ($redisUrl -cnotmatch '\Aredis://([^/]*@)?redis(:6379)?(/0?)?\z' -or
      (Get-ContainerEnv $environment "REDIS_MODE") -notmatch '\A\s*(single)?\s*\z') {
    Write-InstanceIdWarning "the backend does not use this project's Redis container" $owners
    return $result
  }
  $redis = Get-ComposeContainer $Project "redis"
  if (-not $redis) {
    Write-InstanceIdWarning "the Redis container is not running" $owners
    return $result
  }
  # No double quotes in here: Windows PowerShell drops them.
  $probe = 'case $REDIS_PASSWORD in ?*) REDISCLI_AUTH=$REDIS_PASSWORD; export REDISCLI_AUTH;; esac; set -f; IFS=; exec redis-cli -e --raw EVAL $1 0'
  $lua = 'local now=redis.call([[TIME]])[1]*1000 local ids={[[ok]]} for _,prefix in ipairs({[[maglane]],[[magpie]]}) do for _,id in ipairs(redis.call([[ZRANGEBYSCORE]],prefix..[[:instances:active]],[[(]]..now,[[+inf]])) do ids[#ids+1]=string.gsub(id,[[%c]],[[?]]) end end return ids'
  $heartbeats = Get-DockerOutput @("exec", $redis, "sh", "-c", $probe, "sh", $lua)
  if (-not $heartbeats.Ok -or $heartbeats.Lines.Count -eq 0 -or $heartbeats.Lines[0] -cne "ok") {
    Write-InstanceIdWarning "the running backends in Redis could not be read" $owners
    return $result
  }
  $live = @($heartbeats.Lines | Select-Object -Skip 1 | Where-Object { $_ } | Select-Object -Unique)
  if ($result.Configured) {
    if (@($live | Where-Object { $owners -ccontains $_ }).Count -gt 0) { return $result }
    $result.Configured = ""
  }

  $status = @((Get-DockerOutput @("inspect", "--format", "{{.State.Status}}", $Backend)).Lines)
  if ($live.Count -gt 0 -and $status -cnotcontains "running") {
    Write-InstanceIdWarning "this backend is not running, but another one is" $owners $live
    return $result
  }
  if ($live.Count -gt 1) {
    Write-InstanceIdWarning "several backends are running" $owners $live
    return $result
  }
  if ($live.Count -eq 1 -and $owners -ccontains $live[0]) {
    $chosen = $live[0]
    $reason = "the running backend uses it for its rotating proxies"
  } elseif ($owners.Count -eq 1) {
    $chosen = $owners[0]
    $reason = "it is the only ID that owns rotating proxies"
  } else {
    Write-InstanceIdWarning "several IDs own rotating proxies and none belongs to the running backend" $owners $live
    return $result
  }
  if (-not (Test-InstanceId $chosen)) {
    Write-InstanceIdWarning "the ID to keep has characters that are not safe to write to .env" $owners $live
    return $result
  }
  $result.Detected = $chosen
  $result.Reason = $reason
  $others = @($owners | Where-Object { $_ -cne $chosen })
  if ($others.Count -gt 0) {
    Write-Warning "These other instance IDs also own rotating proxies. Those stay closed unless another backend uses the ID:"
    foreach ($id in $others) { Write-Warning "    $id" }
  }
  return $result
}
# END shared with install.ps1 and update.ps1.

# Keep the ID that owns existing rotating proxies. A forced reinstall replaces
# .env and the backend, but the database volume stays.
$instanceId = Get-MaglaneSetting "INSTANCE_ID"
if (Test-Path -LiteralPath $installDir) {
  if (-not $force) {
    throw "Refusing to install into existing path: $installDir. Delete it or set MAGLANE_FORCE=1."
  }
  if (-not $instanceId -and (Test-Path -LiteralPath $installDir -PathType Container)) {
    $installPath = (Resolve-Path -LiteralPath $installDir).ProviderPath
    $oldEnv = Join-Path $installPath ".env"
    $envContent = if (Test-Path -LiteralPath $oldEnv -PathType Leaf) { [IO.File]::ReadAllText($oldEnv) } else { "" }
    $pathComparison = if ([IO.Path]::DirectorySeparatorChar -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $existingBackend = ""
    $existingProject = ""
    $candidates = Get-DockerOutput @("ps", "-a", "-q", "--filter", "label=com.docker.compose.service=backend", "--filter", "label=com.docker.compose.oneoff=False")
    foreach ($backendId in $candidates.Lines) {
      $labels = (Get-DockerOutput @("inspect", "--format", "{{json .Config.Labels}}", $backendId)).Lines | Select-Object -First 1 | ConvertFrom-Json
      if ($labels -and [string]::Equals($labels.'com.docker.compose.project.working_dir', $installPath, $pathComparison)) {
        $existingBackend = $backendId
        $existingProject = $labels.'com.docker.compose.project'
      }
    }
    $instance = Find-InstanceId $existingBackend $existingProject "" ""
    $instanceId = if ($instance.Configured) { $instance.Configured } else { $instance.Detected }
  }
  Remove-Item -LiteralPath $installDir -Recurse -Force
}

if ($instanceId -and -not (Test-InstanceId $instanceId)) {
  Write-Warning "The configured instance ID has characters that are not safe to write to .env. Set MAGLANE_INSTANCE_ID there yourself."
  $instanceId = ""
}

New-Item -ItemType Directory -Path $installDir | Out-Null

Write-Host "Downloading docker-compose.yml..."
Download-File $composeUrl (Join-Path $installDir "docker-compose.yml")

Write-Host "Downloading production Compose configuration..."
Download-File $productionComposeUrl (Join-Path $installDir "docker-compose.production.yml")

Write-Host "Downloading .env.example..."
try {
  Download-File $envExampleUrl (Join-Path $installDir ".env.example")
} catch {
  # best-effort
}

Set-Location -LiteralPath $installDir

function Escape-DotenvValue([string]$value) {
  $escaped = $value.Replace('\', '\\').Replace('"', '\"')
  return $escaped
}

function New-RandomAlnum([int]$length, [string]$alphabet) {
  if ($length -le 0) { return "" }

  $bytes = New-Object byte[] $length
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $rng.GetBytes($bytes)
  } finally {
    if ($null -ne $rng) {
      $rng.Dispose()
    }
  }

  $builder = New-Object System.Text.StringBuilder
  $alphaLength = $alphabet.Length
  foreach ($b in $bytes) {
    $null = $builder.Append($alphabet[$b % $alphaLength])
  }

  return $builder.ToString()
}

if ($env:PROXY_ENCRYPTION_KEY) {
  $key = $env:PROXY_ENCRYPTION_KEY
} else {
  Write-Host "Enter PROXY_ENCRYPTION_KEY (will be saved to .env):"
  $s1 = Read-Host -AsSecureString
  Write-Host "Confirm PROXY_ENCRYPTION_KEY:"
  $s2 = Read-Host -AsSecureString

  $p1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s1))
  $p2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s2))

  if ([string]::IsNullOrEmpty($p1)) { throw "PROXY_ENCRYPTION_KEY cannot be empty." }
  if ($p1 -ne $p2) { throw "Keys did not match." }
  if ($p1.Contains("`n") -or $p1.Contains("`r")) { throw "PROXY_ENCRYPTION_KEY must be a single line." }

  $key = $p1
}

$key = $key.Trim()
if ([string]::IsNullOrEmpty($key)) { throw "PROXY_ENCRYPTION_KEY cannot be empty." }
if ($key.Contains("`n") -or $key.Contains("`r")) { throw "PROXY_ENCRYPTION_KEY must be a single line." }

if ($env:JWT_SECRET) {
  $jwtSecret = $env:JWT_SECRET
} else {
  $jwtSecret = New-RandomAlnum -length 64 -alphabet "0123456789abcdef"
}

$jwtSecret = $jwtSecret.Trim()
if ($jwtSecret.Contains("`n") -or $jwtSecret.Contains("`r")) { throw "JWT_SECRET must be a single line." }

if ($env:DB_USERNAME) {
  $dbUsername = $env:DB_USERNAME
} else {
  $dbUsername = "maglane_" + (New-RandomAlnum -length 12 -alphabet "abcdefghijklmnopqrstuvwxyz0123456789")
}

if ($env:DB_PASSWORD) {
  $dbPassword = $env:DB_PASSWORD
} else {
  $dbPassword = New-RandomAlnum -length 40 -alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
}

$dbName = if ($env:DB_NAME) { $env:DB_NAME } else { "maglane" }

$dbUsername = $dbUsername.Trim()
$dbPassword = $dbPassword.Trim()
$dbName = $dbName.Trim()

if ([string]::IsNullOrEmpty($dbUsername)) { throw "DB_USERNAME cannot be empty." }
if ([string]::IsNullOrEmpty($dbPassword)) { throw "DB_PASSWORD cannot be empty." }
if ([string]::IsNullOrEmpty($dbName)) { throw "DB_NAME cannot be empty." }
if ($dbUsername.Contains("`n") -or $dbUsername.Contains("`r")) { throw "DB_USERNAME must be a single line." }
if ($dbPassword.Contains("`n") -or $dbPassword.Contains("`r")) { throw "DB_PASSWORD must be a single line." }
if ($dbName.Contains("`n") -or $dbName.Contains("`r")) { throw "DB_NAME must be a single line." }

$backendImage = Get-MaglaneSetting "BACKEND_IMAGE"
$frontendImage = Get-MaglaneSetting "FRONTEND_IMAGE"
$backendTag = Get-MaglaneSetting "BACKEND_TAG" (Get-MaglaneSetting "IMAGE_TAG")
$frontendTag = Get-MaglaneSetting "FRONTEND_TAG" (Get-MaglaneSetting "IMAGE_TAG")

$imageSettings = @{
  MAGLANE_BACKEND_IMAGE = $backendImage
  MAGLANE_BACKEND_TAG = $backendTag
  MAGLANE_FRONTEND_IMAGE = $frontendImage
  MAGLANE_FRONTEND_TAG = $frontendTag
}
foreach ($setting in $imageSettings.GetEnumerator()) {
  if ($setting.Value -and ($setting.Value.Contains("`n") -or $setting.Value.Contains("`r"))) {
    throw "$($setting.Key) must be a single line."
  }
}

$escapedKey = Escape-DotenvValue $key
$escapedJWTSecret = Escape-DotenvValue $jwtSecret
$escapedDBName = Escape-DotenvValue $dbName
$escapedDBUsername = Escape-DotenvValue $dbUsername
$escapedDBPassword = Escape-DotenvValue $dbPassword
$escapedBackendImage = if ($backendImage) { Escape-DotenvValue $backendImage } else { "" }
$escapedFrontendImage = if ($frontendImage) { Escape-DotenvValue $frontendImage } else { "" }
$escapedBackendTag = if ($backendTag) { Escape-DotenvValue $backendTag } else { "" }
$escapedFrontendTag = if ($frontendTag) { Escape-DotenvValue $frontendTag } else { "" }

$envLines = @()
$envLines += "PROXY_ENCRYPTION_KEY=""$escapedKey"""
$envLines += "JWT_SECRET=""$escapedJWTSecret"""
$envLines += "DB_NAME=""$escapedDBName"""
$envLines += "DB_USERNAME=""$escapedDBUsername"""
$envLines += "DB_PASSWORD=""$escapedDBPassword"""
if ($backendImage) {
  $envLines += "MAGLANE_BACKEND_IMAGE=""$escapedBackendImage"""
}
if ($backendTag) {
  $envLines += "MAGLANE_BACKEND_TAG=""$escapedBackendTag"""
}
if ($frontendImage) {
  $envLines += "MAGLANE_FRONTEND_IMAGE=""$escapedFrontendImage"""
}
if ($frontendTag) {
  $envLines += "MAGLANE_FRONTEND_TAG=""$escapedFrontendTag"""
}
if ($instanceId) {
  $envLines += "MAGLANE_INSTANCE_ID=""$instanceId"""
}

$envPath = Join-Path (Get-Location) ".env"
$envContent = ($envLines -join "`n") + "`n"

# best-effort to restrict file ACLs; still works if it fails.
try {
  $null = New-Item -ItemType File -Path $envPath -Force
  & icacls $envPath /inheritance:r /grant:r "$($env:USERNAME):(R,W)" *> $null
} catch { }

[IO.File]::WriteAllText($envPath, $envContent, [Text.UTF8Encoding]::new($false))
if ($instanceId) {
  Write-Host "Saved MAGLANE_INSTANCE_ID=$instanceId in .env. This backend opens the rotating proxies that ID owns."
}

Write-Host "Pulling images..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeBaseArgs + @("-f", "docker-compose.yml", "pull")) -What "docker compose pull"

Write-Host "Preparing database..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeBaseArgs + @("-f", "docker-compose.yml", "run", "--rm", "backend", "--migrate-only")) -What "backend database migration"

Write-Host "Starting Maglane..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeBaseArgs + @("-f", "docker-compose.yml", "up", "-d")) -What "docker compose up"

$composeDisplay = ((@($composeFile) + $composeBaseArgs) -join " ")
Write-Host ""
Write-Host "Maglane is up."
Write-Host "- UI:  http://localhost:5050"
Write-Host "- API: http://localhost:5656/api"
Write-Host ""
Write-Host "To stop:"
Write-Host "  cd `"$installDir`" && $composeDisplay down"
