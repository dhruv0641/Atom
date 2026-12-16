<#
.SYNOPSIS
  Interactive Freefall launcher for Windows.
  Automatically loads non-empty entries from .env (if present), lets you review
  or enter 1-10 NVIDIA fallback API keys (hidden input, never written to disk by this script),
  choose a safety decider and run mode, and launch Freefall via the signed .venv Python.
#>
$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$Python = Join-Path $Root ".venv\Scripts\python.exe"
$DotEnvPath = Join-Path $Root ".env"

if (-not (Test-Path -LiteralPath $Python)) {
    Write-Host "Virtual environment not found at $Python" -ForegroundColor Red
    Write-Host "Run: uv venv --python '>=3.11' .venv; uv pip install --python .\.venv\Scripts\python.exe -e '.[dev,voice]'"
    exit 1
}

function Import-DotEnv {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $loadedNames = @()
    foreach ($rawLine in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        if ($line.StartsWith("export ")) { $line = $line.Substring(7).TrimStart() }
        $eq = $line.IndexOf("=")
        if ($eq -le 0) { continue }
        $name = $line.Substring(0, $eq).Trim()
        $val = $line.Substring($eq + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        if (-not $name -or [string]::IsNullOrEmpty($val)) { continue }
        if (-not [Environment]::GetEnvironmentVariable($name, "Process")) {
            [Environment]::SetEnvironmentVariable($name, $val, "Process")
            $loadedNames += $name
        }
    }
    return $loadedNames
}

function Read-SecretEnv {
    param(
        [Parameter(Mandatory = $true)][string]$VarName,
        [string]$Purpose = ""
    )
    $existing = [Environment]::GetEnvironmentVariable($VarName, "Process")
    if ($existing) {
        $ans = Read-Host "$VarName is already set in this session. Press Enter to keep it, or type 'r' to replace"
        if ($ans.Trim().ToLowerInvariant() -ne "r") {
            return $true
        }
    }
    $hint = if ($Purpose) { " ($Purpose)" } else { "" }
    $sec = Read-Host "Enter $VarName$hint [input hidden, memory-only; Enter to skip]" -AsSecureString
    if ($sec.Length -eq 0) {
        return $false
    }
    $bstr = [IntPtr]::Zero
    try {
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        [Environment]::SetEnvironmentVariable($VarName, $plain, "Process")
        $plain = $null
        return $true
    } finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        $sec.Dispose()
    }
}

function Get-LoadedNvidiaKeyNames {
    return @(
        @("NVIDIA_API_KEY") + (1..10 | ForEach-Object { "NVIDIA_API_KEY_$_" }) |
        Where-Object { [Environment]::GetEnvironmentVariable($_, "Process") }
    )
}

function Read-NvidiaFallbackKeys {
    $existing = @(Get-LoadedNvidiaKeyNames)
    if ($existing.Count -gt 0) {
        Write-Host "Loaded $($existing.Count) NVIDIA key(s) ($($existing -join ', '))." -ForegroundColor Green
        $edit = (Read-Host "Press Enter to use these keys, or type 'e' to enter/replace keys").Trim().ToLowerInvariant()
        if ($edit -ne "e") {
            return
        }
    }

    $rawCount = (Read-Host "How many NVIDIA fallback keys do you want to enter? [1-10, Enter for 5]").Trim()
    $count = 5
    if (-not [string]::IsNullOrWhiteSpace($rawCount)) {
        $parsed = 0
        if (-not [int]::TryParse($rawCount, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 10) {
            Write-Host "Using 5 keys (enter a number from 1 to 10)." -ForegroundColor Yellow
            $count = 5
        } else {
            $count = $parsed
        }
    }
    Write-Host "Enter up to $count NVIDIA API key(s) in priority order (empty Enter stops early):" -ForegroundColor Cyan
    for ($i = 1; $i -le $count; $i++) {
        $varName = "NVIDIA_API_KEY_$i"
        $ok = Read-SecretEnv -VarName $varName -Purpose "NVIDIA slot $i/$count"
        if (-not $ok -and -not ($i -eq 1 -and [Environment]::GetEnvironmentVariable("NVIDIA_API_KEY", "Process"))) {
            break
        }
    }
    $totalLoaded = @(Get-LoadedNvidiaKeyNames).Count
    Write-Host "NVIDIA keys loaded in memory: $totalLoaded (automatic rotation on 401/402/403/429/5xx)." -ForegroundColor Green
}

function Get-ServerModels {
    param(
        [string]$BaseUrl,
        [string]$ApiKey = ""
    )
    try {
        $headers = @{}
        if ($ApiKey) { $headers["Authorization"] = "Bearer $ApiKey" }
        $resp = Invoke-RestMethod -Uri "$BaseUrl/models" -Headers $headers -TimeoutSec 3 -ErrorAction Stop
        if ($resp.data) {
            return @($resp.data | ForEach-Object { $_.id } | Where-Object { $_ } | Sort-Object -Unique)
        }
    } catch {
        return @()
    }
    return @()
}

function Pick-LocalModel {
    param(
        [string]$Vendor,
        [string]$BaseUrl,
        [string]$FallbackExample
    )
    $models = @(Get-ServerModels -BaseUrl $BaseUrl)
    if ($models.Count -gt 0) {
        Write-Host "`nDetected $Vendor models at ${BaseUrl}:" -ForegroundColor Cyan
        $limit = [Math]::Min($models.Count, 15)
        for ($i = 0; $i -lt $limit; $i++) {
            Write-Host ("  [{0}] {1}" -f ($i + 1), $models[$i])
        }
        if ($models.Count -gt $limit) {
            Write-Host "  ... ($($models.Count - $limit) more)"
        }
        $pick = Read-Host "Pick number [1-$limit] or type model name (Enter for '$($models[0])')"
        if ([string]::IsNullOrWhiteSpace($pick)) {
            return "${Vendor}:$($models[0])"
        }
        $idx = 0
        if ([int]::TryParse($pick.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $limit) {
            return "${Vendor}:$($models[$idx - 1])"
        }
        return "${Vendor}:$($pick.Trim())"
    }
    Write-Host "`nCould not list models from $BaseUrl (is $Vendor running?)." -ForegroundColor Yellow
    $m = Read-Host "Model name (e.g. $FallbackExample)"
    if ([string]::IsNullOrWhiteSpace($m)) { $m = $FallbackExample }
    return "${Vendor}:$($m.Trim())"
}

Write-Host "=== Freefall Windows Launcher ===" -ForegroundColor Cyan
$dotLoaded = @(Import-DotEnv -Path $DotEnvPath)
if ($dotLoaded.Count -gt 0) {
    Write-Host "Loaded $($dotLoaded.Count) setting(s) from .env ($($dotLoaded -join ', '))." -ForegroundColor DarkCyan
} else {
    Write-Host "Tip: you can paste your keys in .env so you do not need to re-enter them." -ForegroundColor DarkGray
}
Write-Host "Keys entered interactively stay in process memory only.`n"

Write-Host "Select model provider:"
Write-Host "  [1] NVIDIA Cloud (NIM) (NVIDIA_API_KEY_1..10, 5-10 fallback keys) [default]"
Write-Host "  [2] OpenRouter         (OPENROUTER_API_KEY)"
Write-Host "  [3] OpenAI             (OPENAI_API_KEY)"
Write-Host "  [4] Anthropic          (ANTHROPIC_API_KEY)"
Write-Host "  [5] Google Gemini      (GEMINI_API_KEY)"
Write-Host "  [6] DeepSeek           (DEEPSEEK_API_KEY)"
Write-Host "  [7] Vercel AI Gateway  (AI_GATEWAY_API_KEY)"
Write-Host "  [8] OpenAI-Compatible  (custom endpoint + OPENAI_COMPATIBLE_API_KEY)"
Write-Host "  [9] Ollama (local)     (no key needed)"
Write-Host " [10] vLLM (local)       (no key needed)"
Write-Host " [11] LM Studio (local)  (no key needed)"
Write-Host " [12] Demo offline       (fake:demo, no key, dry-run only)"

$pChoice = (Read-Host "`nProvider [1-12, Enter for 1]").Trim()
if ([string]::IsNullOrWhiteSpace($pChoice)) { $pChoice = "1" }

$ProviderSpec = ""
$NeedsDeciderPrompt = $true

switch ($pChoice) {
    "1" {
        Read-NvidiaFallbackKeys
        $firstKey = @(Get-LoadedNvidiaKeyNames) |
            ForEach-Object { [Environment]::GetEnvironmentVariable($_, "Process") } |
            Where-Object { $_ } | Select-Object -First 1
        $nimBase = if ($env:FREEFALL_NVIDIA_BASE_URL) { $env:FREEFALL_NVIDIA_BASE_URL } else { "https://integrate.api.nvidia.com/v1" }
        $visionModels = @()
        if ($firstKey) {
            $allNim = @(Get-ServerModels -BaseUrl $nimBase -ApiKey $firstKey)
            $visionModels = @($allNim | Where-Object { $_ -match "vl|vision|vlm|nemotron.*vl|cosmos|pixtral|qwen.*vl|gemma" })
        }
        $def = if ($env:FREEFALL_PROVIDER -and $env:FREEFALL_PROVIDER -match "^nvidia(-nim)?:") {
            $env:FREEFALL_PROVIDER
        } else {
            "nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b"
        }
        if ($visionModels.Count -gt 0) {
            Write-Host "`nVision-capable NVIDIA Cloud models found:" -ForegroundColor Cyan
            $limit = [Math]::Min($visionModels.Count, 12)
            for ($i = 0; $i -lt $limit; $i++) {
                Write-Host ("  [{0}] {1}" -f ($i + 1), $visionModels[$i])
            }
            $pick = Read-Host "Pick [1-$limit], type model id, or press Enter for '$def'"
            $idx = 0
            if ([string]::IsNullOrWhiteSpace($pick)) {
                $ProviderSpec = $def
            } elseif ([int]::TryParse($pick.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $limit) {
                $ProviderSpec = "nvidia:$($visionModels[$idx - 1])"
            } elseif ($pick -match ":") {
                $ProviderSpec = $pick.Trim()
            } else {
                $ProviderSpec = "nvidia:$($pick.Trim())"
            }
        } else {
            $m = Read-Host "NVIDIA vision model spec (Enter for '$def')"
            $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "nvidia:$($m.Trim())" }
        }
    }
    "2" {
        $def = "openrouter:google/gemini-3.1-flash-lite"
        $m = Read-Host "Model spec (Enter for '$def')"
        $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "openrouter:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "OPENROUTER_API_KEY" -Purpose "planner"
    }
    "3" {
        $def = "openai:gpt-6-luna"
        $m = Read-Host "Model spec (Enter for '$def')"
        $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "openai:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "OPENAI_API_KEY" -Purpose "planner"
    }
    "4" {
        $def = "anthropic:claude-haiku-5-5"
        $m = Read-Host "Model spec (Enter for '$def')"
        $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "anthropic:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "ANTHROPIC_API_KEY" -Purpose "planner"
    }
    "5" {
        $def = "gemini:gemini-3.1-flash-lite"
        $m = Read-Host "Model spec (Enter for '$def')"
        $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "gemini:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "GEMINI_API_KEY" -Purpose "planner"
    }
    "6" {
        $def = "deepseek:deepseek-flash"
        $m = Read-Host "Model spec (Enter for '$def')"
        $ProviderSpec = if ([string]::IsNullOrWhiteSpace($m)) { $def } elseif ($m -match ":") { $m.Trim() } else { "deepseek:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "DEEPSEEK_API_KEY" -Purpose "planner"
    }
    "7" {
        $m = Read-Host "Vercel model spec (e.g. vercel:anthropic/claude-haiku-5.5)"
        $ProviderSpec = if ($m -match ":") { $m.Trim() } else { "vercel:$($m.Trim())" }
        $null = Read-SecretEnv -VarName "AI_GATEWAY_API_KEY" -Purpose "planner"
    }
    "8" {
        $url = Read-Host "Base URL (Enter for http://localhost:8000/v1)"
        if (-not [string]::IsNullOrWhiteSpace($url)) {
            $env:FREEFALL_OPENAI_COMPATIBLE_BASE_URL = $url.Trim()
        }
        $m = Read-Host "Model name"
        $ProviderSpec = "openai-compatible:$($m.Trim())"
        $null = Read-SecretEnv -VarName "OPENAI_COMPATIBLE_API_KEY" -Purpose "custom endpoint"
    }
    "9" {
        $url = if ($env:FREEFALL_OLLAMA_BASE_URL) { $env:FREEFALL_OLLAMA_BASE_URL } else { "http://localhost:11434/v1" }
        $ProviderSpec = Pick-LocalModel -Vendor "ollama" -BaseUrl $url -FallbackExample "qwen3-vl:8b"
    }
    "10" {
        $url = if ($env:FREEFALL_VLLM_BASE_URL) { $env:FREEFALL_VLLM_BASE_URL } else { "http://localhost:8000/v1" }
        $ProviderSpec = Pick-LocalModel -Vendor "vllm" -BaseUrl $url -FallbackExample "model-name"
    }
    "11" {
        $url = if ($env:FREEFALL_LMSTUDIO_BASE_URL) { $env:FREEFALL_LMSTUDIO_BASE_URL } else { "http://localhost:1234/v1" }
        $ProviderSpec = Pick-LocalModel -Vendor "lmstudio" -BaseUrl $url -FallbackExample "model-name"
    }
    "12" {
        $ProviderSpec = "fake:demo"
        $NeedsDeciderPrompt = $false
    }
    default {
        Write-Host "Invalid choice." -ForegroundColor Red
        exit 2
    }
}

$DeciderSpec = "local"
if ($NeedsDeciderPrompt) {
    $envDecider = if ($env:FREEFALL_DECIDER) { $env:FREEFALL_DECIDER } else { "local" }
    Write-Host "`nSelect safety decider:"
    Write-Host "  [1] local (offline heuristic, no extra key) [default]"
    Write-Host "  [2] structured:$ProviderSpec (uses your planner model and fallback keys)"
    Write-Host "  [3] openai:gpt-6-luna (uses OPENAI_API_KEY)"
    $dChoice = (Read-Host "Decider [1-3, Enter for '$envDecider']").Trim()
    switch ($dChoice) {
        "1" { $DeciderSpec = "local" }
        "2" { $DeciderSpec = "structured:$ProviderSpec" }
        "3" {
            $DeciderSpec = "openai:gpt-6-luna"
            $null = Read-SecretEnv -VarName "OPENAI_API_KEY" -Purpose "safety decider"
        }
        default { $DeciderSpec = $envDecider }
    }
}

Write-Host "`nSelect action to run:"
Write-Host "  [1] Run text task - Dry-run (plans only, clicks nothing) [default]"
Write-Host "  [2] Run text task - LIVE    (real mouse & keyboard; Esc twice stops)"
Write-Host "  [3] Run voice task (microphone) - Dry-run or LIVE"
Write-Host "  [4] Start Brain WebSocket server (freefall serve on 127.0.0.1:8765)"
Write-Host "  [5] Diagnostics (freefall doctor --ping)"
Write-Host "  [6] Start MCP server (freefall mcp)"

$aChoice = (Read-Host "`nAction [1-6, Enter for 1]").Trim()
if ([string]::IsNullOrWhiteSpace($aChoice)) { $aChoice = "1" }

$CliArgs = @()
switch ($aChoice) {
    "1" {
        $task = Read-Host "Enter task text (Enter for 'show me a dry run')"
        if ([string]::IsNullOrWhiteSpace($task)) { $task = "show me a dry run" }
        $CliArgs = @("run", "--dry-run", "--provider", $ProviderSpec, "--decider", $DeciderSpec, "--text", $task)
    }
    "2" {
        if ($ProviderSpec -eq "fake:demo") {
            Write-Host "fake:demo only runs in dry-run mode. Pick a real model for --live." -ForegroundColor Red
            exit 2
        }
        $task = Read-Host "Enter task text"
        if ([string]::IsNullOrWhiteSpace($task)) {
            Write-Host "Task text cannot be empty." -ForegroundColor Red
            exit 2
        }
        $CliArgs = @("run", "--live", "--provider", $ProviderSpec, "--decider", $DeciderSpec, "--text", $task)
    }
    "3" {
        Write-Host "`nSpeech-to-text (STT) backend:"
        Write-Host "  [1] openai:gpt-4o-mini-transcribe (needs OPENAI_API_KEY) [default]"
        Write-Host "  [2] deepseek:asr                  (needs DEEPSEEK_API_KEY)"
        Write-Host "  [3] gemini:gemini-3.1-flash-lite  (needs GEMINI_API_KEY)"
        Write-Host "  [4] whisper-local                 (local server on 127.0.0.1:8178)"
        $sChoice = (Read-Host "STT [1-4, Enter for 1]").Trim()
        $SttSpec = switch ($sChoice) {
            "2" { $null = Read-SecretEnv -VarName "DEEPSEEK_API_KEY" -Purpose "speech-to-text"; "deepseek:asr" }
            "3" { $null = Read-SecretEnv -VarName "GEMINI_API_KEY" -Purpose "speech-to-text"; "gemini:gemini-3.1-flash-lite" }
            "4" { "whisper-local" }
            default { $null = Read-SecretEnv -VarName "OPENAI_API_KEY" -Purpose "speech-to-text"; "openai:gpt-4o-mini-transcribe" }
        }
        $liveChoice = (Read-Host "Mode: [d] Dry-run (default) or [l] LIVE").Trim().ToLowerInvariant()
        $CliArgs = @("run", "--voice", "--stt", $SttSpec, "--provider", $ProviderSpec, "--decider", $DeciderSpec)
        if ($liveChoice -eq "l") {
            $CliArgs += "--live"
        } else {
            $CliArgs += "--dry-run"
        }
    }
    "4" {
        $CliArgs = @("serve", "--provider", $ProviderSpec, "--decider", $DeciderSpec)
    }
    "5" {
        $ping = (Read-Host "Ping provider to test live API call? [Y/n]").Trim().ToLowerInvariant()
        $CliArgs = @("doctor")
        if ($ping -ne "n" -and $ProviderSpec -ne "fake:demo") {
            $CliArgs += @("--ping", "--ping-spec", $ProviderSpec)
        }
    }
    "6" {
        $httpChoice = (Read-Host "Transport: [1] stdio (default) or [2] HTTP 127.0.0.1:8766").Trim()
        if ($httpChoice -eq "2") {
            $null = Read-SecretEnv -VarName "FREEFALL_MCP_TOKEN" -Purpose "32+ printable ASCII chars, no spaces"
            $CliArgs = @("mcp", "--http", "127.0.0.1:8766")
        } else {
            $CliArgs = @("mcp")
        }
    }
    default {
        Write-Host "Invalid action." -ForegroundColor Red
        exit 2
    }
}

Write-Host "`nRunning: freefall $($CliArgs -join ' ')" -ForegroundColor Green
& $Python -m freefall.cli @CliArgs
exit $LASTEXITCODE
