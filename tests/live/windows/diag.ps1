# Windows diagnosis of the herdr and rex backends (draft PR only, never merged). Runs on a throwaway CI runner:
# starts a herdr server and a rex server for this user, puts stub agents in panes/blocks, and drives headless nvim
# through tests/live/windows/diag.lua. Every step prints its exit code and output; nothing here is a gate.
$ErrorActionPreference = 'Continue'
$PSNativeCommandArgumentPassing = 'Windows'
$Repo = (Resolve-Path "$PSScriptRoot\..\..\..").Path
$R = Join-Path $env:RUNNER_TEMP 'sku'
$Bin = "$R\bin"; $Out = "$R\out"; $Work = "$R\work"
New-Item -ItemType Directory -Force $Bin, $Out, $Work | Out-Null
$Diag = "$Repo\tests\live\windows\diag.lua"
$Cfg = "$R\cfg.json"

function X {
  $exe = $args[0]
  $rest = @($args | Select-Object -Skip 1)
  Write-Host "+ $exe $($rest -join ' ')"
  $text = & $exe @rest 2>&1 | Out-String
  Write-Host "  exit $LASTEXITCODE"
  if ($text.Trim()) { Write-Host $text }
  return $text
}
function Invoke-Nvim($phase) {
  Write-Host "+ nvim phase $phase"
  & nvim --headless -u NONE -i NONE -l $Diag $Cfg $phase 2>&1 | Out-String | Write-Host
}
function WaitDone($phase, $sec) {
  for ($i = 0; $i -lt $sec * 2; $i++) {
    if ((Test-Path "$Out\$phase.txt") -and (Select-String -Quiet -Pattern '^DONE' "$Out\$phase.txt")) { return }
    Start-Sleep -Milliseconds 500
  }
  Write-Host "phase $phase did not finish within $sec s"
}
function SaveCfg($extra) {
  $c = @{ repo = $Repo; out = $Out; work = $Work } + $extra
  $c | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 $Cfg
}

# Stubs: claude as an npm-style .cmd shim (node.exe runs the script), codex as a native .exe (a copy of node.exe).
Copy-Item "$Repo\tests\live\windows\stub.js" "$Bin\stub.js"
Copy-Item "$Repo\tests\live\windows\stub.js" "$Bin\claude.js"
Set-Content -Encoding ascii "$Bin\claude.cmd" "@node `"%~dp0claude.js`" claude %*"
# The real npm packages, under their own prefix (not on PATH): what herdr and rex report for them is recorded below.
$Npm = "$R\npm"
X npm install --global --prefix $Npm --no-audit --no-fund '@anthropic-ai/claude-code' '@openai/codex' | Out-Null
X cmd /c type "$Npm\claude.cmd" | Out-Null
Copy-Item (Get-Command node).Source "$Bin\codex.exe"
$env:PATH = "$Bin;$env:PATH"
# herdr and rex panes start from the account's registry environment, not the server's: put the stubs, nvim and herdr
# on the user PATH, as an installed CLI would be.
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$dirs = @($Bin, (Split-Path (Get-Command nvim).Source), (Split-Path (Get-Command herdr).Source))
[Environment]::SetEnvironmentVariable('Path', (($dirs + $userPath) -join ';'), 'User')
X where.exe claude codex nvim herdr | Out-Null

SaveCfg @{}
Invoke-Nvim probe

# --- herdr -------------------------------------------------------------------------------------------------------
X herdr version | Out-Null
$server = Start-Process herdr -ArgumentList 'server' -NoNewWindow -PassThru -RedirectStandardOutput "$Out\herdr-server.log" -RedirectStandardError "$Out\herdr-server.err"
$up = $false
for ($i = 0; $i -lt 40; $i++) { & herdr workspace list *> $null; if ($LASTEXITCODE -eq 0) { $up = $true; break }; Start-Sleep -Milliseconds 500 }
Write-Host "herdr server up: $up (pid $($server.Id))"
if ($up) {
  $ws = X herdr workspace create --cwd $Work --label sku-live
  $A = ($ws | ConvertFrom-Json).result.root_pane.pane_id
  $B = ((X herdr pane split --pane $A --direction right --cwd $Work --no-focus) | ConvertFrom-Json).result.pane.pane_id
  $C = ((X herdr pane split --pane $B --direction down --cwd $Work --no-focus) | ConvertFrom-Json).result.pane.pane_id
  Write-Host "panes: claude=$A codex=$B shell=$C"
  X herdr pane run $A 'claude' | Out-Null
  X herdr pane run $B "codex '$Bin\stub.js' codex" | Out-Null
  Start-Sleep -Seconds 3
  X herdr pane report-agent $A --source sku-live --agent claude --state idle | Out-Null
  X herdr pane report-agent $B --source sku-live --agent codex --state idle | Out-Null
  Start-Sleep -Seconds 1
  X herdr pane read $A --source recent --lines 20 | Out-Null
  X herdr pane read $B --source recent --lines 20 | Out-Null
  SaveCfg @{ herdr = @{ claude = $A; codex = $B } }
  Invoke-Nvim herdr-out
  foreach ($tool in 'claude', 'codex') {
    $p = ((X herdr pane split --pane $A --direction down --cwd $Work --no-focus) | ConvertFrom-Json).result.pane.pane_id
    X herdr pane run $p "& '$Npm\$tool.cmd'" | Out-Null
    Start-Sleep -Seconds 8
    X herdr pane process-info --pane $p | Out-Null
    X herdr pane get $p | Out-Null
    X herdr pane close $p | Out-Null
  }
  # A global npm prefix whose path holds a space (%AppData%\npm under a user name with a space): the stub shim and the
  # real claude-code, each with and without arguments. What argv does herdr report for the cmd.exe in front?
  $Sp = "$R\npm sp"
  New-Item -ItemType Directory -Force $Sp | Out-Null
  Copy-Item "$Bin\claude.js" "$Sp\stubclaude.js"
  Set-Content -Encoding ascii "$Sp\stubclaude.cmd" "@node `"%~dp0stubclaude.js`" claude %*"
  X npm install --global --prefix $Sp --no-audit --no-fund '@openai/codex' | Out-Null
  X cmd /c type "$Sp\codex.cmd" | Out-Null
  foreach ($line in @("& '$Sp\stubclaude.cmd'", "& '$Sp\stubclaude.cmd' --resume x", "& '$Sp\codex.cmd'", "& '$Sp\codex.cmd' --help")) {
    $p = ((X herdr pane split --pane $A --direction down --cwd $Work --no-focus) | ConvertFrom-Json).result.pane.pane_id
    Write-Host "== spaced prefix: $line"
    X herdr pane run $p $line | Out-Null
    Start-Sleep -Seconds 8
    $info = X herdr pane process-info --pane $p
    try {
      ($info | ConvertFrom-Json).result.process_info.foreground_processes | ForEach-Object {
        Write-Host ("FG pid={0} argv0={1} argv={2}" -f $_.pid, $_.argv0, ($_.argv | ConvertTo-Json -Compress))
      }
    } catch { Write-Host "process-info not parsed" }
    X herdr pane read $p --source recent --lines 15 | Out-Null
    X herdr pane close $p | Out-Null
  }
  X herdr pane run $C "nvim --headless -u NONE -i NONE -l '$Diag' '$Cfg' herdr-in" | Out-Null
  WaitDone herdr-in 90
  X herdr pane read $C --source recent --lines 40 | Out-Null
  X herdr server stop | Out-Null
}

# --- rex -------------------------------------------------------------------------------------------------------------
$Rex = "$Bin\rex.exe"
Invoke-WebRequest 'https://blob.superlogical.com/download/rex-win32/preview/latest.exe' -OutFile $Rex
Write-Host "rex.exe sha256 $((Get-FileHash $Rex -Algorithm SHA256).Hash)"
X rex -- --version | Out-Null
X rex server start | Out-Null
X rex --autostart=false server status | Out-Null
$new = X rex --autostart=false new sku-live -c $Work --window claude --json '--' claude
$sid = try { ($new | ConvertFrom-Json).session_id } catch { $null }
Write-Host "rex session: $sid"
if ($sid) {
  $cx = X rex --autostart=false window new -s $sid codex -c $Work --focus=false --json '--' codex "$Bin\stub.js" codex
  X rex --autostart=false window new -s $sid envdump -c $Work --focus=false --json '--' cmd /c "set > `"$Out\rex-block-env.txt`"" | Out-Null
  Start-Sleep -Seconds 3
  X rex --autostart=false api call -s $sid session.view | Out-Null
  foreach ($tool in 'claude', 'codex') {
    $w = X rex --autostart=false window new -s $sid "real-$tool" -c $Work --focus=false --json '--' "$Npm\$tool.cmd"
    Start-Sleep -Seconds 8
    X rex --autostart=false block call -s $sid -b (($w | ConvertFrom-Json).block_ids[0]) process | Out-Null
  }
  foreach ($bid in @(($new | ConvertFrom-Json).initial_windows[0].block_ids[0], ($cx | ConvertFrom-Json).block_ids[0])) {
    X rex --autostart=false block call -s $sid -b $bid process | Out-Null
  }
  SaveCfg @{}
  Invoke-Nvim rex-out
  X rex --autostart=false new sku-nvim -c $Work --json '--' nvim --headless -u NONE -i NONE -l $Diag $Cfg rex-in | Out-Null
  WaitDone rex-in 90
  # Why a started block exits: every block of the nvim session, and three direct splits of the claude stub's block.
  foreach ($line in (X rex --autostart=false ls --json | ConvertFrom-Json).sessions) {
    $view = X rex --autostart=false api call -s $line.session_id session.view | ConvertFrom-Json
    foreach ($b in $view.windows.layers.blocks) {
      X rex --autostart=false block call -s $line.session_id -b $b.block_id process | Out-Null
      X rex --autostart=false capture -s $line.session_id -b $b.block_id --trim | Out-Null
    }
  }
  $anchor = ($new | ConvertFrom-Json).initial_windows[0].block_ids[0]
  # The same split run by cmd.exe inside a block (not by nvim): is the new block's PATH empty there too?
  Set-Content -Encoding ascii "$R\split-in-block.cmd" "@rex --autostart=false split -s $sid -b %REX_BLOCK% --focus=false --json -- cmd /k echo PATH=%%PATH%% > `"$Out\split-in-block.json`""
  X rex --autostart=false window new -s $sid splitter -c $Work --focus=false --json '--' "$R\split-in-block.cmd" | Out-Null
  Start-Sleep -Seconds 5
  $ib = try { (Get-Content -Raw "$Out\split-in-block.json" | ConvertFrom-Json).block_ids[0] } catch { $null }
  if ($ib) { X rex --autostart=false capture -s $sid -b $ib --trim | Out-Null } else { Write-Host "split-in-block printed no block id" }
  foreach ($variant in @(@('--', 'claude'), @('--', 'claude.cmd'), @('--shell=none', '--', 'claude'), @('--', "$Npm\claude.cmd"))) {
    $sp = X rex --autostart=false split -s $sid -b $anchor --focus=false --json @variant
    Start-Sleep -Seconds 4
    $nb = try { ($sp | ConvertFrom-Json).block_ids[0] } catch { $null }
    if ($nb) {
      X rex --autostart=false block call -s $sid -b $nb process | Out-Null
      X rex --autostart=false capture -s $sid -b $nb --trim | Out-Null
    }
  }
}
X rex --autostart=false api call server.stop | Out-Null

# --- report ------------------------------------------------------------------------------------------------------------
Get-ChildItem $Out | ForEach-Object {
  Write-Host "===== $($_.Name)"
  Get-Content -Raw $_.FullName | Write-Host
}
exit 0
