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

# The suite runs in a job object that kills every process in it when its one handle closes: once the suite's nvim has
# exited, or this script has, no program a row started (or one that program started) outlives the suite, even when the
# suite was killed and ran no finally. nvim starts suspended and resumes only once it is in the job, so nothing it
# starts escapes; the job allows no breakaway. Run returns nvim's exit code, or -1 when it ran past the bound.
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class SkuSuite {
  [StructLayout(LayoutKind.Sequential)]
  struct StartupInfo {
    public int cb;
    public IntPtr lpReserved, lpDesktop, lpTitle;
    public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
    public short wShowWindow, cbReserved2;
    public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
  }

  [StructLayout(LayoutKind.Sequential)]
  struct ProcessInformation {
    public IntPtr hProcess, hThread;
    public int dwProcessId, dwThreadId;
  }

  [StructLayout(LayoutKind.Sequential)]
  struct BasicLimits {
    public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
    public uint LimitFlags;
    public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
    public uint ActiveProcessLimit;
    public UIntPtr Affinity;
    public uint PriorityClass, SchedulingClass;
  }

  [StructLayout(LayoutKind.Sequential)]
  struct ExtendedLimits {
    public BasicLimits Basic;
    public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
    public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
  }

  const uint KillOnJobClose = 0x2000, ExtendedLimitInformation = 9, CreateSuspended = 0x4, UseStdHandles = 0x100;
  const uint WaitTimeout = 0x102;

  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern IntPtr CreateJobObject(IntPtr attributes, string name);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool SetInformationJobObject(IntPtr job, uint infoClass, ref ExtendedLimits info, uint size);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
    IntPtr env, string cwd, ref StartupInfo si, out ProcessInformation pi);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern uint ResumeThread(IntPtr thread);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern uint WaitForSingleObject(IntPtr handle, uint ms);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool GetExitCodeProcess(IntPtr process, out uint code);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool TerminateProcess(IntPtr process, uint code);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr GetStdHandle(int which);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool CloseHandle(IntPtr handle);

  public static int Run(string commandLine, uint timeoutMs) {
    IntPtr job = CreateJobObject(IntPtr.Zero, null);
    if (job == IntPtr.Zero) throw new Win32Exception();
    try {
      var limits = new ExtendedLimits();
      limits.Basic.LimitFlags = KillOnJobClose;
      if (!SetInformationJobObject(job, ExtendedLimitInformation, ref limits, (uint)Marshal.SizeOf(limits)))
        throw new Win32Exception();
      var si = new StartupInfo();
      si.cb = Marshal.SizeOf(si);
      si.dwFlags = (int)UseStdHandles;
      si.hStdInput = GetStdHandle(-10);
      si.hStdOutput = GetStdHandle(-11);
      si.hStdError = GetStdHandle(-12);
      ProcessInformation pi;
      if (!CreateProcess(null, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero, true, CreateSuspended,
          IntPtr.Zero, null, ref si, out pi))
        throw new Win32Exception();
      try {
        if (!AssignProcessToJobObject(job, pi.hProcess)) {
          var err = new Win32Exception();
          TerminateProcess(pi.hProcess, 1);
          throw err;
        }
        ResumeThread(pi.hThread);
        if (WaitForSingleObject(pi.hProcess, timeoutMs) == WaitTimeout) return -1;
        uint code;
        if (!GetExitCodeProcess(pi.hProcess, out code)) throw new Win32Exception();
        return (int)code;
      } finally {
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
      }
    } finally {
      CloseHandle(job);
    }
  }
}
'@

$tmp = Join-Path ([IO.Path]::GetTempPath()) "sku-test-$([Guid]::NewGuid().ToString('N').Substring(0, 6))"
New-Item -ItemType Directory $tmp | Out-Null
try {
  foreach ($var in 'HERDR_ENV', 'HERDR_PANE_ID', 'HERDR_TAB_ID', 'HERDR_WORKSPACE_ID', 'HERDR_SESSION',
    'HERDR_SOCKET_PATH', 'HERDR_CLIENT_SOCKET_PATH', 'HERDR_BIN_PATH', 'HERDR_CONFIG_PATH',
    'REX_SERVER', 'REX_BLOCK', 'REX_BIN_DIR', 'REX_CLIENT', 'TERM_PROGRAM',
    'TMUX', 'TMUX_PANE', 'TMUX_TMPDIR', 'ZELLIJ', 'ZELLIJ_PANE_ID', 'ZELLIJ_SESSION_NAME', 'ZELLIJ_SOCKET_DIR') {
    Remove-Item "Env:$var" -ErrorAction SilentlyContinue
  }
  $env:PATH = "$root\tests\bin;$env:SystemRoot\system32;$env:SystemRoot"
  $env:HOME = $tmp
  $env:XDG_CONFIG_HOME = "$tmp\config"; $env:XDG_DATA_HOME = "$tmp\data"
  $env:XDG_STATE_HOME = "$tmp\state"; $env:XDG_CACHE_HOME = "$tmp\cache"
  $code = [SkuSuite]::Run("`"$nvim`" --headless -u NONE -i NONE -l `"$root\tests\minit.lua`"", 300000)
  if ($code -eq -1) { Write-Error 'the suite did not finish within 300 s' }
  exit $code
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
