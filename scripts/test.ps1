# Windows twin of scripts/test: runs the suite in an isolated HOME with stub herdr/rex/tmux/zellij (.cmd) on PATH,
# under a 300 s bound.
$ErrorActionPreference = 'Stop'

$MiniTestSha = '4d0fbfbae53ef872250fb3701dc1756262d36bf4'
$MiniTestUrl = 'https://github.com/echasnovski/mini.test'

$root = (Resolve-Path "$PSScriptRoot\..").Path
$nvim = if ($env:NVIM) { $env:NVIM } else { (Get-Command nvim).Source }
$deps = "$root\.tests\deps\mini.test"

if ($env:SKU_SPEC) { Write-Host "SKU_SPEC=$env:SKU_SPEC (narrowed run)" }

if (-not (Test-Path "$deps\.git")) {
  git clone --quiet $MiniTestUrl $deps
  git -C $deps -c advice.detachedHead=false checkout --quiet $MiniTestSha
}
if ((git -C $deps rev-parse HEAD) -ne $MiniTestSha) {
  Write-Error "mini.test is not at $MiniTestSha"
}

& $nvim --version | Select-Object -First 1

$tmp = Join-Path ([IO.Path]::GetTempPath()) "sku-test-$([Guid]::NewGuid().ToString('N').Substring(0, 6))"
New-Item -ItemType Directory $tmp | Out-Null
try {
  foreach ($var in 'HERDR_ENV', 'HERDR_PANE_ID', 'HERDR_TAB_ID', 'HERDR_WORKSPACE_ID', 'HERDR_SESSION',
    'HERDR_SOCKET_PATH', 'HERDR_CLIENT_SOCKET_PATH', 'HERDR_BIN_PATH', 'HERDR_CONFIG_PATH',
    'REX_SERVER', 'REX_SESSION', 'REX_BLOCK', 'REX_CLIENT', 'TERM_PROGRAM',
    'TMUX', 'TMUX_PANE', 'TMUX_TMPDIR', 'ZELLIJ', 'ZELLIJ_PANE_ID', 'ZELLIJ_SESSION_NAME', 'ZELLIJ_SOCKET_DIR') {
    Remove-Item "Env:$var" -ErrorAction SilentlyContinue
  }
  $env:PATH = "$root\tests\bin;$env:SystemRoot\system32;$env:SystemRoot"
  $env:HOME = $tmp
  $env:XDG_CONFIG_HOME = "$tmp\config"; $env:XDG_DATA_HOME = "$tmp\data"
  $env:XDG_STATE_HOME = "$tmp\state"; $env:XDG_CACHE_HOME = "$tmp\cache"
  $p = Start-Process $nvim -ArgumentList '--headless', '-u', 'NONE', '-i', 'NONE', '-l', "`"$root\tests\minit.lua`"" `
    -NoNewWindow -PassThru
  $null = $p.Handle # without it, ExitCode stays empty after the wait
  if (-not $p.WaitForExit(300000)) {
    $p.Kill()
    Write-Error 'the suite did not finish within 300 s'
  }
  exit $p.ExitCode
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
