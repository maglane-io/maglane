param([switch]$LocalConfig, [switch]$LegacyDefaults)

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

$installDir = Get-MaglaneSetting "INSTALL_DIR"
if (-not $installDir) {
  $installDir = "maglane"
  if (-not (Test-Path -LiteralPath "maglane" -PathType Container) -and
      (Test-Path -LiteralPath "magpie" -PathType Container)) {
    $installDir = "magpie"
  }
}

if ([string]::IsNullOrWhiteSpace($installDir) -or $installDir -eq "\") {
  throw "MAGLANE_INSTALL_DIR must not be empty or '\'."
}

if (-not (Test-Path -LiteralPath $installDir -PathType Container)) {
  throw "Install directory not found: $installDir. Run the installer first or set MAGLANE_INSTALL_DIR."
}

$composeUrl = Get-MaglaneSetting "COMPOSE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/docker-compose.yml"

$envExampleUrl = Get-MaglaneSetting "ENV_EXAMPLE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/.env.example"

$productionComposeUrl = Get-MaglaneSetting "PRODUCTION_COMPOSE_URL" "https://raw.githubusercontent.com/$repoOwner/$repoName/$repoRefPath/docker-compose.production.yml"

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

Set-Location -LiteralPath $installDir

$requiredSecrets = @("PROXY_ENCRYPTION_KEY")
$envPath = Join-Path (Get-Location).ProviderPath ".env"
$envContent = ""
if (Test-Path -LiteralPath $envPath) {
  $envContent = [IO.File]::ReadAllText($envPath)
}

function Test-DotenvKey([string]$key) {
  return $envContent -cmatch "(?m)^[ \t]*(?:export[ \t]+)?$key[ \t]*(?:[:=#]|\r?$)"
}

function Add-DotenvLines([string[]]$lines) {
  $newline = if ($envContent.Contains("`r`n")) { "`r`n" } elseif ($envContent.Contains("`n")) { "`n" } else { [Environment]::NewLine }
  $prefix = if ($envContent -and -not $envContent.EndsWith("`n")) { $newline } else { "" }
  [IO.File]::AppendAllText($envPath, $prefix + ($lines -join $newline) + $newline)
  $script:envContent = [IO.File]::ReadAllText($envPath)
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

if (Test-Path -LiteralPath $envPath) {
  foreach ($secretName in $requiredSecrets) {
    $hasSecretInDotenv = Test-DotenvKey $secretName
    $hasSecretInProcess = -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($secretName))
    if (-not $hasSecretInDotenv -and -not $hasSecretInProcess) {
      throw "Missing $secretName in $installDir\\.env. Add $secretName to .env or set it in your environment and rerun."
    }
  }
} else {
  $missing = @()
  foreach ($secretName in $requiredSecrets) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($secretName))) {
      $missing += $secretName
    }
  }

  if ($missing.Count -gt 0) {
    throw "Missing $installDir\\.env (required secrets: $($missing -join ', ')). Restore it or set $($missing -join ', ') and rerun."
  }
}

function Download-File([string]$url, [string]$dest) {
  $params = @{ Uri = $url; OutFile = $dest }
  if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey("UseBasicParsing")) {
    $params.UseBasicParsing = $true
  }
  Invoke-WebRequest @params
}

# Discover through Docker rather than the project inferred from the base file.
# An overlay's name:, -p or COMPOSE_PROJECT_NAME may have selected another name.
$installPath = (Get-Location).ProviderPath
# Check the old base file before refreshing it, including stacks whose
# containers have been removed.
if ((Split-Path -Leaf $installPath) -eq "magpie" -or
    ((Test-Path -LiteralPath "docker-compose.yml" -PathType Leaf) -and
     (Select-String -LiteralPath "docker-compose.yml" -Pattern '^\s*container_name:\s*magpie_backend(\s|$)' -Quiet))) {
  $LegacyDefaults = $true
}
$pathComparison = if ([IO.Path]::DirectorySeparatorChar -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$backendIds = @(& docker ps -a -q --filter "label=com.docker.compose.service=backend")
if ($LASTEXITCODE -ne 0) {
  throw "Cannot find the existing backend configuration. Update aborted."
}
$selectedFiles = $null
$selectedProject = $null
$selectedDirectory = $null
$selectedBackend = ""
foreach ($backendId in $backendIds) {
  # A quote-free template also works with Windows PowerShell's native argument
  # passing. Read the labels and container name without reading its environment.
  $metadata = @(& docker inspect --format '{{json .Config.Labels}}{{println}}{{.Name}}' $backendId)
  if ($LASTEXITCODE -ne 0) {
    throw "Cannot inspect the existing backend. Update aborted."
  }
  $labels = $metadata[0] | ConvertFrom-Json
  if ($labels.'com.docker.compose.oneoff' -eq 'True') { continue }
  $files = $labels.'com.docker.compose.project.config_files'
  $project = $labels.'com.docker.compose.project'
  $directory = $labels.'com.docker.compose.project.working_dir'
  $belongsToInstall = -not [string]::IsNullOrWhiteSpace($directory) -and [string]::Equals($directory, $installPath, $pathComparison)
  foreach ($file in @($files -split ',')) {
    if ([string]::Equals($file, (Join-Path $installPath 'docker-compose.yml'), $pathComparison)) {
      $belongsToInstall = $true
    }
  }
  if (-not $belongsToInstall) { continue }
  if ([string]::IsNullOrWhiteSpace($files) -or [string]::IsNullOrWhiteSpace($project) -or
      -not (Test-Path -LiteralPath $directory -PathType Container)) {
    throw "Cannot determine the existing backend's Compose project and files. Update aborted."
  }
  if ($null -ne $selectedFiles -and ($selectedFiles -cne $files -or $selectedProject -cne $project -or $selectedDirectory -cne $directory)) {
    throw "Multiple Compose configurations match this installation. Update aborted."
  }
  $selectedFiles = $files
  $selectedProject = $project
  $selectedDirectory = $directory
  $selectedBackend = $backendId
  if ($metadata[1] -eq "/magpie_backend") {
    $LegacyDefaults = $true
  }
}
$composeFileArgs = @()
if ($null -ne $selectedFiles) {
  $composeFileArgs += @("-p", $selectedProject, "--project-directory", $selectedDirectory)
  foreach ($file in $selectedFiles.Split(',')) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
      throw "Existing Compose file is missing: $file. Update aborted."
    }
    $composeFileArgs += @("-f", $file)
  }
  Write-Host "Preserving Compose project $selectedProject and files: $selectedFiles"
}
$composeUpdateArgs = @($composeBaseArgs + $composeFileArgs)

if ($LegacyDefaults) {
  $pins = @()
  if (-not (Test-DotenvKey "DB_NAME")) {
    $pins += "DB_NAME=magpie"
  }
  if (-not (Test-DotenvKey "DB_USERNAME")) {
    $pins += "DB_USERNAME=magpie_user"
  }
  if ((Get-DotenvValue "REDIS_MODE") -eq "sentinel" -and -not (Test-DotenvKey "REDIS_MASTER_NAME")) {
    $pins += "REDIS_MASTER_NAME=magpie-master"
  }
  if ($pins.Count -gt 0) {
    Add-DotenvLines $pins
    foreach ($pin in $pins) {
      Write-Host "Added $pin to .env to preserve the existing deployment."
    }
  }
}

# Do this before refreshing the Compose file and replacing the backend: the new
# file gives a backend without a configured ID a new one from its data volume.
$instance = Find-InstanceId $selectedBackend $selectedProject (Get-MaglaneSetting "INSTANCE_ID") (Get-MaglaneSetting "INSTANCE_ID_FILE")
if ($instance.Detected) {
  try {
    Add-DotenvLines @("MAGLANE_INSTANCE_ID=""$($instance.Detected)""")
    # An exported empty value would hide the one in .env.
    [Environment]::SetEnvironmentVariable("MAGLANE_INSTANCE_ID", $null)
    Write-Host "Added MAGLANE_INSTANCE_ID=$($instance.Detected) to .env: $($instance.Reason)."
  } catch {
    Write-Warning "Could not write to .env. Add MAGLANE_INSTANCE_ID=$($instance.Detected) there to keep rotating proxies working."
  }
}

function Warn-LegacyImage([string]$oldKey, [string]$oldImage, [string]$newKey, [string]$newImage) {
  if ((Get-DotenvValue $oldKey) -ceq $oldImage -and -not [Environment]::GetEnvironmentVariable($newKey) -and
      -not (Get-DotenvValue $newKey)) {
    Write-Warning ".env sets $oldKey=$oldImage. To switch images, set $newKey=$newImage in .env and rerun the update."
  }
}

Warn-LegacyImage "MAGPIE_BACKEND_IMAGE" "kuuchen/magpie-backend" "MAGLANE_BACKEND_IMAGE" "maglane/backend"
Warn-LegacyImage "MAGPIE_FRONTEND_IMAGE" "kuuchen/magpie-frontend" "MAGLANE_FRONTEND_IMAGE" "maglane/frontend"

if (-not $LocalConfig) {
  Write-Host "Downloading latest docker-compose.yml..."
  $tmpCompose = "docker-compose.yml.new.$PID"
  Download-File $composeUrl $tmpCompose

  if (Test-Path -LiteralPath "docker-compose.yml") {
    Copy-Item -LiteralPath "docker-compose.yml" -Destination "docker-compose.yml.bak" -Force
  }
  Move-Item -LiteralPath $tmpCompose -Destination "docker-compose.yml" -Force

  Write-Host "Downloading production Compose configuration..."
  $tmpProductionCompose = "docker-compose.production.yml.new.$PID"
  Download-File $productionComposeUrl $tmpProductionCompose
  Move-Item -LiteralPath $tmpProductionCompose -Destination "docker-compose.production.yml" -Force

  Write-Host "Refreshing .env.example (optional)..."
  try {
    Download-File $envExampleUrl ".env.example"
  } catch {
    # best-effort
  }
}

Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeUpdateArgs + @("config", "--quiet")) -What "Compose configuration validation"

Write-Host "Pulling images..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeUpdateArgs + @("pull")) -What "docker compose pull"

Write-Host "Migration safety: confirm you have coordinated PostgreSQL and Redis backups."
Write-Host "Workspace migrations change resource ownership columns; rollback requires those backups."
Write-Host "Stopping backend for database migration..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeUpdateArgs + @("stop", "backend")) -What "docker compose stop backend"

Write-Host "Running database migration..."
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeUpdateArgs + @("run", "--rm", "backend", "--migrate-only")) -What "backend database migration"

Write-Host "Applying update..."
$upArgs = @("up", "-d")
if ($LocalConfig) { $upArgs += "--remove-orphans" }
Invoke-NativeOrThrow -FilePath $composeFile -Arguments @($composeUpdateArgs + $upArgs) -What "docker compose up"

Write-Host "Done."
