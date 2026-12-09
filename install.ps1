# install.ps1 - installs the valar CLI on Windows (the counterpart of install.sh).
#
#   irm https://app.valarhq.ai/cli/install.ps1 | iex
#   (or: irm https://raw.githubusercontent.com/valarhq/valar-code-cli/main/install.ps1 | iex)
#
# Knobs are env vars (a piped script takes no parameters), the same as install.sh:
#
#   VALAR_VERSION       release tag to install (default: the latest release)
#   VALAR_PREFIX        install directory (default: %USERPROFILE%\.local\bin; as SYSTEM,
#                       C:\Program Files\Valar on the machine PATH)
#   GITHUB_TOKEN        optional; lifts the GitHub API rate limit
#   VALAR_DOWNLOAD_URL  where the latest release is served (default: https://api.valarhq.ai/cli/latest,
#                       then https://app.valarhq.ai/cli/latest). Several addresses, separated by
#                       spaces, are tried in order. 'github' skips them
#   VALAR_NO_SETUP      1 installs only
#
# In a console it then runs `valar setup --no-upgrade`, keeping the release it just installed,
# leaving its exit code in $LASTEXITCODE and stopping with an error when it is not 0.
#
# The latest release is served at https://api.valarhq.ai/cli/latest and
# https://app.valarhq.ai/cli/latest, tried in that order, with no per-IP rate limit, so a whole
# office behind one public IP can install at once. The API host comes first because a network that
# lets only Valar's API through still reaches it. Any failure on both (unreachable, or a file that
# does not verify) falls back to the GitHub release. A pinned older version comes from GitHub.

# The whole body runs in its own scope: `irm | iex` evaluates in the CALLER's session, and the
# preference variables, the helper function and the token-bearing headers must not outlive
# the install there.
& {
  $ErrorActionPreference = 'Stop'
  # The progress bar makes Invoke-WebRequest an order of magnitude slower on PowerShell 5.1.
  $ProgressPreference = 'SilentlyContinue'
  # Character codes also work when PowerShell 5.1 reads this file without a UTF-8 BOM.
  $checkmark = [char]0x2713
  $ellipsis = [char]0x2026
  # Windows PowerShell 5.1 still defaults to TLS 1.0, which GitHub refuses. OR the bit in so a
  # newer protocol already enabled in this process stays enabled.
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

  $repo   = 'valarhq/valar-code-cli'
  # As SYSTEM (an MDM's deployment tool) the default is machine-wide: Program Files, on the machine
  # PATH, writable by administrators only, where `valar setup` run as SYSTEM accepts it. SYSTEM's own
  # profile is no user's to run valar from.
  $system = [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
  # A valar an earlier rollout put on the machine PATH under Program Files is upgraded where it is,
  # so the machine never holds two copies at once.
  $machineCopy = if ($system -and -not $env:VALAR_PREFIX) {
    [Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';' |
      ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') } |
      Where-Object { $_ -and $_.StartsWith($env:ProgramFiles, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path (Join-Path $_ 'valar.exe')) } |
      Select-Object -First 1
  }
  $prefix = if ($env:VALAR_PREFIX) { $env:VALAR_PREFIX } elseif ($machineCopy) { $machineCopy } elseif ($system) { Join-Path $env:ProgramFiles 'Valar' } else { Join-Path $env:USERPROFILE '.local\bin' }
  $prefix = $prefix.TrimEnd('\')
  # From the environment, not [RuntimeInformation]::OSArchitecture: that .NET call can bind to
  # a facade and return null in Windows PowerShell 5.1. PROCESSOR_ARCHITEW6432 is set when an
  # emulated PowerShell runs on a different native architecture.
  $archRaw = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
  $arch   = switch ($archRaw) {
    'ARM64'  { 'arm64' }
    'AMD64'  { 'amd64' }
    default  { throw "install.ps1: unsupported architecture '$archRaw'" }
  }

  $hostedList = if ($env:VALAR_DOWNLOAD_URL) { @($env:VALAR_DOWNLOAD_URL -split '\s+' | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('/') }) } else { @('https://api.valarhq.ai/cli/latest', 'https://app.valarhq.ai/cli/latest') }
  $version = $env:VALAR_VERSION
  $asset = "valar-windows-$arch.exe"

  $tmp = Join-Path ([IO.Path]::GetTempPath()) "valar-install-$PID"
  New-Item -ItemType Directory -Force $tmp | Out-Null
  try {
    # Downloads checksums + binary from $base and verifies them; throws, saying why, on any failure.
    # Returns the verified binary's path. Nothing is installed until one source verifies.
    function Get-Verified([string]$base, [string]$ver) {
      function Get-Asset([string]$name, [switch]$Optional) {
        $out = Join-Path $tmp $name
        Remove-Item $out -Force -ErrorAction SilentlyContinue
        try {
          Invoke-WebRequest "$base/$name" -OutFile $out -UseBasicParsing
        } catch {
          if ($Optional) { return $null }
          throw "release $ver has no asset '$name' at $base ($($_.Exception.Message))"
        }
        return $out
      }

      # checksums first: a missing entry is found before the binary is transferred.
      $checksums = Get-Asset 'checksums.txt'
      $want = $null
      foreach ($line in Get-Content $checksums) {
        if ($line -match "^([0-9a-fA-F]{64})\s+\*?(?:.*[\\/])?$([regex]::Escape($asset))$") { $want = $Matches[1].ToLower(); break }
      }
      if (-not $want) { throw "no checksum entry for $asset in checksums.txt" }

      # ---- download + verify SHA256 (mandatory, fails closed) ----
      $bin_tmp = Get-Asset $asset
      $got = (Get-FileHash $bin_tmp -Algorithm SHA256).Hash.ToLower()
      if ($got -ne $want) { throw "SHA256 verification FAILED for $asset (want $want, got $got)" }
      Write-Host "$checkmark Checksum verified"

      # ---- verify cosign signature (optional) ----
      $bundle = $null
      if (Get-Command cosign -ErrorAction SilentlyContinue) { $bundle = Get-Asset 'checksums.txt.bundle' -Optional }
      if ($bundle) {
        $identity = "https://github.com/valarhq/valar-monorepo/.github/workflows/release-valar-code.yml@refs/tags/$ver"
        # cosign reports on stderr even on success; under $ErrorActionPreference=Stop a merged
        # stderr line is a terminating error, so the call runs with Continue and is judged by
        # its exit code alone.
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $cosignOut = & cosign verify-blob --certificate-identity $identity `
            --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' `
            --bundle $bundle $checksums 2>&1
        $cosignRc = $LASTEXITCODE
        $ErrorActionPreference = $prev
        if ($cosignRc -ne 0) { throw "cosign signature verification FAILED`n$($cosignOut -join "`n")" }
        Write-Host "$checkmark Provenance verified"
      }
      return $bin_tmp
    }

    # ---- resolve the release + download ----
    # Valar's hosted copies first, in order: each release.json names the latest release. Used when
    # no version is pinned, or when the pinned one is the latest. Anything else, or a failure on
    # every hosted copy, is the GitHub release (one API call there when the version is still
    # unknown; none when pinned, as install.sh).
    $bin_tmp = $null
    $pinned = $version
    $tried = $false
    if ($hostedList -notcontains 'github') {
      foreach ($hosted in $hostedList) {
        $hostedVersion = $null
        try { $hostedVersion = (Invoke-RestMethod "$hosted/release.json" -UseBasicParsing).tag_name } catch { }
        if ($hostedVersion -and ((-not $pinned) -or $pinned -eq $hostedVersion)) {
          $version = $hostedVersion
          $tried = $true
          Write-Host "Downloading valar for windows-$($arch)$ellipsis"
          try {
            $bin_tmp = Get-Verified $hosted $version
            break
          } catch {
            Write-Host "    $($_.Exception.Message)"
          }
        }
      }
      if (-not $bin_tmp) {
        $version = $pinned
        if ($tried) { Write-Host "==> falling back to the GitHub release" }
      }
    }
    if (-not $bin_tmp) {
      if (-not $version) {
        $headers = @{ 'User-Agent' = 'valar-install.ps1'; 'Accept' = 'application/vnd.github+json' }
        if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
        try {
          $version = (Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -Headers $headers).tag_name
        } catch {
          throw "install.ps1: could not resolve a release version ($($_.Exception.Message)); set VALAR_VERSION, or GITHUB_TOKEN to lift the API rate limit"
        }
      }
      Write-Host "Downloading valar for windows-$($arch)$ellipsis (GitHub)"
      # Release downloads are unmetered, unlike the API (install.sh uses the same URLs).
      try {
        $bin_tmp = Get-Verified "https://github.com/$repo/releases/download/$version" $version
      } catch {
        throw "install.ps1: $($_.Exception.Message)"
      }
    }

    # ---- install (always overwrites $prefix\valar.exe with the resolved version) ----
    New-Item -ItemType Directory -Force $prefix | Out-Null
    $bin = Join-Path $prefix 'valar.exe'
    # Stage next to the destination so the final rename never crosses volumes.
    $staged = "$bin.new"
    Move-Item $bin_tmp $staged -Force
    # A running exe can't be overwritten but can be renamed aside - the same dance as
    # `valar upgrade`. A stale aside still held by a running process gets a fresh name.
    $old = "$bin.old"
    Remove-Item $old -Force -ErrorAction SilentlyContinue
    if (Test-Path $old) { $old = "$bin.old-$PID" }
    $moved = $false
    if (Test-Path $bin) { Move-Item $bin $old -Force; $moved = $true }
    try {
      Move-Item $staged $bin -Force
    } catch {
      if ($moved) { Move-Item $old $bin -Force } # put the previous binary back
      throw
    }
    Remove-Item $old -Force -ErrorAction SilentlyContinue
    # Integrity was verified above; drop the mark-of-the-web so the first run isn't blocked.
    Unblock-File $bin -ErrorAction SilentlyContinue
    # A move keeps the temp folder's access list, which can deny users running it: take the
    # install folder's instead.
    if ($system) { & icacls $bin /reset /Q | Out-Null }
  } finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }

  # ---- PATH (user scope; the machine's as SYSTEM) ----
  # Straight to the registry rather than [Environment]::SetEnvironmentVariable: that API
  # expands %VAR% entries and writes the value back as REG_SZ, silently flattening the
  # default REG_EXPAND_SZ user Path. Read unexpanded, append, write back with the same kind.
  $scope = if ($system) { 'Machine' } else { 'User' }
  $key = if ($system) {
    [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
  } else {
    [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
  }
  try {
    $userPath = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $kind = if ($userPath) { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
    $present = ($userPath -split ';' | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') }) -contains $prefix
    if (-not $present) {
      $key.SetValue('Path', (($userPath.TrimEnd(';') + ";$prefix").TrimStart(';')), $kind)
      # Registry writes do not notify running shells; a user-scope set/delete through .NET does
      # (WM_SETTINGCHANGE), so touch a scratch variable to broadcast.
      [Environment]::SetEnvironmentVariable('VALAR_INSTALL_PATH_UPDATED', '1', $scope)
      [Environment]::SetEnvironmentVariable('VALAR_INSTALL_PATH_UPDATED', $null, $scope)
    }
  } finally {
    $key.Close()
  }
  if (($env:Path -split ';' | ForEach-Object { $_.TrimEnd('\') }) -notcontains $prefix) { $env:Path += ";$prefix" }

  # ---- report ----
  # A valar.exe that does not run is a failed install, never a warning: a deployment tool reads the
  # exit code alone, and an antivirus that took the new file, or an App Control or AppLocker policy
  # that refuses this folder, leaves nothing that works.
  $new_version = ''
  $runError = ''
  try {
    $new_version = (& $bin --version 2>&1) -join ''
    if ($LASTEXITCODE -ne 0) { $runError = "it exited $LASTEXITCODE"; $new_version = '' }
  } catch { $new_version = ''; $runError = $_.Exception.Message }
  if (-not $new_version) {
    if (-not (Test-Path -LiteralPath $bin)) {
      throw "install.ps1: $bin was removed right after it was installed, most likely by antivirus (Microsoft Defender quarantines a new program it does not know). Allow it there and run this again, or install valar with its Windows package (the MSI)."
    }
    throw "install.ps1: $bin is in place but does not run ($runError). An App Control for Business or AppLocker policy that does not allow $prefix refuses it this way: install valar with its Windows package (the MSI), which runs from Program Files, or ask your administrator."
  }
  Write-Host "$checkmark Installed valar"
  $onPath = Get-Command valar -ErrorAction SilentlyContinue
  if ($onPath -and $onPath.Source -and ($onPath.Source -ne $bin)) {
    Write-Warning "install.ps1: 'valar' on your PATH resolves to $($onPath.Source), not $bin - the earlier entry shadows this install; remove it or put $prefix first"
  }

  # ---- set up ----
  # A release without `valar setup` ends here, as before. The check is judged by its exit code alone:
  # under Stop, Windows PowerShell 5.1 turns a redirected stderr line into a terminating error.
  $hasSetup = $false
  if ($new_version) {
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $bin setup --help *> $null
    $hasSetup = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $prevEap
  }
  $console = -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
  if ($hasSetup -and ($env:VALAR_NO_SETUP -eq '1' -or -not $console)) {
    Write-Host "    next: valar setup"
  } elseif ($hasSetup) {
    # The release just installed is the one to keep, so setup does not look for a newer one.
    $setupArgs = @('setup', '--no-upgrade')
    Write-Host ""
    # Started on this console itself, so setup's input and output are the console whatever this
    # script's own output is attached to.
    $p = Start-Process -FilePath $bin -ArgumentList $setupArgs -NoNewWindow -PassThru
    $null = $p.Handle # keeps ExitCode readable once the process has ended
    $p.WaitForExit()
    $global:LASTEXITCODE = $p.ExitCode
    # A throw, never exit: under irm | iex, exit would close the window.
    if ($p.ExitCode -ne 0) { throw "install.ps1: valar setup exited $($p.ExitCode)" }
  }
}
