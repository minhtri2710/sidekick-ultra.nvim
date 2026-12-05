# Windows diagnosis of the user report "herdr pane wT:pB: copilot is not the foreground program (in front: cmd.exe)"
# (diag branch only, never merged). Installs @github/copilot with npm under a plain and a spaced global prefix (a user
# name with a space puts %AppData%\npm under one). For each: starts copilot from nvim inside a herdr pane and sends to
# it, then sends to a copilot that a pane's shell ran, by name (pwsh may pick copilot.ps1) and by its .cmd shim.
# Every step prints its exit code and output; nothing here is a gate.
$ErrorActionPreference = 'Continue'
$PSNativeCommandArgumentPassing = 'Windows'
$Repo = (Resolve-Path "$PSScriptRoot\..\..\..").Path
$R = Join-Path $env:RUNNER_TEMP 'skc'
$Out = "$R\out.txt"; $Work = "$R\work"
New-Item -ItemType Directory -Force $R, $Work | Out-Null
$Lua = "$Repo\tests\live\windows\copilot.lua"
# A pane's shell does not see the runner's PATH additions, so nvim is run by its full path.
$NvimExe = (Get-Command nvim).Source
$HerdrDir = Split-Path (Get-Command herdr).Source

function X {
  $exe = $args[0]
  $rest = @($args | Select-Object -Skip 1)
  Write-Host "+ $exe $($rest -join ' ')"
  $text = & $exe @rest 2>&1 | Out-String
  Write-Host "  exit $LASTEXITCODE"
  if ($text.Trim()) { Write-Host $text }
  return $text
}
function WaitDone($label, $sec) {
  for ($i = 0; $i -lt $sec * 2; $i++) {
    if ((Test-Path $Out) -and (Select-String -Quiet -SimpleMatch "$label DONE" $Out)) { return }
    Start-Sleep -Milliseconds 500
  }
  Write-Host "$label did not finish within $sec s"
}
function Split($pane) {
  ((X herdr pane split --pane $pane --direction down --cwd $Work --no-focus) | ConvertFrom-Json).result.pane.pane_id
}
function Nvim($pane, $label, $target) {
  X herdr pane run $pane "& '$NvimExe' --headless -u NONE -i NONE -l '$Lua' '$Repo' '$Out' '$HerdrDir' '$label' $target" | Out-Null
  WaitDone $label 150
  X herdr pane read $pane --source recent --lines 30 | Out-Null
}

$userPath0 = [Environment]::GetEnvironmentVariable('Path', 'User')
$base = @((Split-Path (Get-Command nvim).Source), (Split-Path (Get-Command herdr).Source), (Split-Path (Get-Command node).Source))
X herdr version | Out-Null
X node --version | Out-Null
foreach ($prefix in @("$R\npm", "$R\npm sp")) {
  $label = if ($prefix -match ' ') { 'spaced' } else { 'plain' }
  Write-Host "===== prefix $label ($prefix)"
  X npm install --global --prefix $prefix --no-audit --no-fund '@github/copilot@1.0.121' | Out-Null
  X cmd /c type "$prefix\copilot.cmd" | Out-Null
  Get-ChildItem $prefix | ForEach-Object { Write-Host "  $($_.Name)" }
  # herdr panes start from the account's registry environment: put this prefix first on the user PATH.
  [Environment]::SetEnvironmentVariable('Path', ((@($prefix) + $base + $userPath0) -join ';'), 'User')
  $server = Start-Process herdr -ArgumentList 'server' -NoNewWindow -PassThru -RedirectStandardOutput "$R\$label-server.log" -RedirectStandardError "$R\$label-server.err"
  $up = $false
  for ($i = 0; $i -lt 40; $i++) { & herdr workspace list *> $null; if ($LASTEXITCODE -eq 0) { $up = $true; break }; Start-Sleep -Milliseconds 500 }
  Write-Host "herdr server up: $up (pid $($server.Id))"
  if (-not $up) { continue }
  $A = ((X herdr workspace create --cwd $Work --label "skc-$label") | ConvertFrom-Json).result.root_pane.pane_id
  Nvim $A "$label-start" ''
  foreach ($way in @('name', 'cmd')) {
    $B = Split $A
    $line = if ($way -eq 'name') { 'copilot --banner' } else { "& '$prefix\copilot.cmd' --banner" }
    X herdr pane run $B $line | Out-Null
    Start-Sleep -Seconds 15
    $info = X herdr pane process-info --pane $B
    try {
      ($info | ConvertFrom-Json).result.process_info.foreground_processes | ForEach-Object {
        $kids = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($_.pid)" | ForEach-Object { "$($_.Name)($($_.ProcessId))" }
        Write-Host ("FG pid={0} argv={1} children={2}" -f $_.pid, ($_.argv | ConvertTo-Json -Compress), ($kids -join ','))
      }
    } catch { Write-Host "process-info not parsed" }
    X herdr pane get $B | Out-Null
    $C = Split $A
    Nvim $C "$label-ran-$way" "'$B'"
    X herdr pane read $B --source recent --lines 20 | Out-Null
  }
  X herdr pane list | Out-Null
  X herdr server stop | Out-Null
  Start-Sleep -Seconds 2
}
[Environment]::SetEnvironmentVariable('Path', $userPath0, 'User')
Write-Host "===== out.txt"
if (Test-Path $Out) { Get-Content -Raw $Out | Write-Host }
exit 0
