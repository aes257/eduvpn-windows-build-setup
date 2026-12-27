<#
.SYNOPSIS
    Installs the prerequisites for building the eduVPN Windows client on a clean x64 Windows 11.

.DESCRIPTION
    Automates the "Pre-requisites" section of:
    https://codeberg.org/eduVPN/windows/src/branch/master/doc/Development.md

      1. .NET Framework 3.5 (needed by WiX)
      2. Visual Studio 2026 Community with the required workloads and components
      3. Go (latest stable)
      4. WiX Toolset 3.14.1
      5. vcpkg, including the VCPKG_ROOT variable and MSBuild integration
      6. The eduVPN source code with its submodules
      7. Visual Studio 2022 Build Tools, only if the OpenVPN submodule asks for them

    The script can be run again: whatever is already in place is skipped.
    Code signing, Minisign and VirusTotal are not set up.

    Run it from the account that will do the building, in a Windows PowerShell
    window started with "Run as administrator".

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1 -SourceDir D:\src\eduVPN
#>
[CmdletBinding()]
param(
    # Where to clone vcpkg. Must not contain spaces (pkcs11-helper fails to build otherwise).
    [ValidatePattern('^[A-Za-z]:\\\S+$')]
    [string]$VcpkgDir = 'C:\ProgramData\SDK\vcpkg',

    # Where to clone the eduVPN source code.
    [string]$SourceDir = (Join-Path $env:USERPROFILE 'source\repos\eduVPN'),

    # Do not clone the eduVPN source code.
    [switch]$SkipSource,

    # Never install the Visual Studio 2022 Build Tools.
    [switch]$SkipVS2022
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Makes Invoke-WebRequest much faster in PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$SourceUrl = 'https://codeberg.org/eduVPN/windows.git'
$VcpkgUrl = 'https://github.com/Microsoft/vcpkg.git'
$WixUrl = 'https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314.exe'
$WixSha256 = '6BF6D03D6923D9EF827AE1D943B90B42B8EBB1B0F68EF6D55F868FA34C738A29'
$VsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'

$script:RebootNeeded = $false


# --- Helpers ----------------------------------------------------------------

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "==> $Text" -ForegroundColor Cyan
}

function Get-Download {
    # Downloads a file and refuses it unless its hash or its Microsoft signature is right.
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$FileName,
        [string]$Sha256
    )
    $path = Join-Path $WorkDir $FileName
    Write-Host "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $path -UseBasicParsing

    if ($Sha256) {
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        if ($actual -ne $Sha256) {
            throw "SHA256 mismatch for ${FileName}: expected $Sha256, got $actual."
        }
    }
    else {
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($signature.Status -ne 'Valid' -or
            $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
            throw "$FileName does not have a valid Microsoft signature (status: $($signature.Status))."
        }
    }
    return $path
}

function Invoke-Installer {
    # Runs a GUI-subsystem installer, waits for it and checks its exit code.
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][string]$Arguments
    )
    Write-Host "Running $(Split-Path -Leaf $File) $Arguments"
    $process = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru
    $null = $process.Handle   # Without this, ExitCode can be empty in PowerShell 5.1
    $process.WaitForExit()
    switch ($process.ExitCode) {
        0 { }
        { $_ -in 1641, 3010 } { $script:RebootNeeded = $true }
        default { throw "$(Split-Path -Leaf $File) failed with exit code $($process.ExitCode)." }
    }
}

function Invoke-Native {
    # Runs a console program and checks its exit code.
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )
    & $File @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "$File $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }
}

function Update-SessionPath {
    # Picks up PATH changes made by installers.
    $env:Path = @(
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) -join ';'
}

function Get-Git {
    Update-SessionPath
    $command = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }
    $default = Join-Path $env:ProgramFiles 'Git\cmd\git.exe'
    if (Test-Path -LiteralPath $default) { return $default }
    return $null
}

function Grant-BuildUser([string]$Path) {
    # This script runs elevated, but building should not require elevation.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Invoke-Native icacls.exe @($Path, '/setowner', "*$sid", '/T', '/C', '/Q')
    Invoke-Native icacls.exe @($Path, '/grant', "*${sid}:(OI)(CI)M", '/Q')
}

function Find-VisualStudio {
    # Returns the installation path of a matching Visual Studio instance, or nothing.
    param(
        [Parameter(Mandatory = $true)][int]$Major,
        [string]$Product = '*',
        [string[]]$Requires = @()
    )
    if (-not (Test-Path -LiteralPath $VsWhere)) { return }
    $arguments = @('-products', $Product, '-version', "[$Major.0,$($Major + 1).0)",
        '-latest', '-property', 'installationPath')
    if ($Requires.Count -gt 0) { $arguments += @('-requires') + $Requires }
    & $VsWhere @arguments | Select-Object -First 1
}

function Install-VisualStudio {
    param(
        [Parameter(Mandatory = $true)][int]$Major,
        [Parameter(Mandatory = $true)][string]$Product,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][string[]]$Components
    )
    $found = Find-VisualStudio -Major $Major -Requires $Components
    if ($found) {
        Write-Host "Already installed with all required components: $found"
        return
    }

    $bootstrapper = Get-Download -Url $Url -FileName $FileName
    $arguments = (($Components | ForEach-Object { "--add $_" }) -join ' ') + ' --passive --norestart --wait'
    $existing = Find-VisualStudio -Major $Major -Product $Product
    if ($existing) {
        Write-Host "Adding missing components to $existing"
        $arguments = "modify --installPath `"$existing`" $arguments"
    }
    Write-Host 'This is a large download and can take a long time.'
    Invoke-Installer -File $bootstrapper -Arguments $arguments

    if (-not (Find-VisualStudio -Major $Major -Requires $Components)) {
        throw "Visual Studio setup finished, but components are missing. See the dd_*.log files in $env:TEMP."
    }
}


# --- Checks before starting -------------------------------------------------

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal $identity
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script in a PowerShell window started with "Run as administrator".'
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw "This script needs 64-bit PowerShell on x64 Windows (found: $env:PROCESSOR_ARCHITECTURE)."
}
$build = [Environment]::OSVersion.Version.Build
if ($build -lt 22000) {
    throw "This script is meant for Windows 11 (found build $build)."
}
$loggedOn = (Get-CimInstance Win32_ComputerSystem).UserName
if ($loggedOn -and $loggedOn -ne $identity.Name) {
    Write-Warning "Running as $($identity.Name), but $loggedOn is logged on. The source code, permissions and vcpkg integration will be set up for $($identity.Name)."
}

$WorkDir = Join-Path $env:TEMP ('eduvpn-setup-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $WorkDir

try {
    # --- 1. .NET Framework 3.5 ----------------------------------------------

    Write-Step '.NET Framework 3.5'
    $net35 = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v3.5' -ErrorAction SilentlyContinue
    if ($net35 -and $net35.PSObject.Properties['Install'] -and $net35.Install -eq 1) {
        Write-Host 'Already installed.'
    }
    elseif ($build -ge 28000) {
        # Windows 11 26H1 and later no longer offer it as a Windows feature.
        $file = Get-Download -Url 'https://go.microsoft.com/fwlink/?LinkID=2337635' -FileName 'DotNet35Setup.exe'
        Invoke-Installer -File $file -Arguments '/quiet'
    }
    else {
        $result = Enable-WindowsOptionalFeature -Online -FeatureName NetFx3 -All -NoRestart
        if ($result.RestartNeeded) { $script:RebootNeeded = $true }
    }


    # --- 2. Visual Studio 2026 ----------------------------------------------

    Write-Step 'Visual Studio 2026 Community'
    # Recommended components are deliberately not all included: they contain Visual Studio's
    # own copy of vcpkg, which can take precedence over VCPKG_ROOT in the developer prompt.
    $components = @(
        'Microsoft.VisualStudio.Workload.ManagedDesktop'
        'Microsoft.VisualStudio.Workload.NativeDesktop'
        'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
        'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
        'Microsoft.VisualStudio.Component.VC.Tools.ARM64EC'
        'Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre'
        'Microsoft.VisualStudio.Component.VC.Runtimes.ARM64.Spectre'
        'Microsoft.VisualStudio.Component.VC.CMake.Project'
        'Microsoft.VisualStudio.Component.Windows11SDK.26100'
        'Component.CPython39.x64'
        # Not in the documentation, but the C# projects target 4.8 and (for ARM64) 4.8.1.
        'Microsoft.Net.Component.4.8.TargetingPack'
        'Microsoft.Net.Component.4.8.1.TargetingPack'
        'Microsoft.Net.Component.4.8.1.SDK'
    )
    if (-not (Get-Git)) { $components += 'Microsoft.VisualStudio.Component.Git' }
    Install-VisualStudio -Major 18 -Product 'Microsoft.VisualStudio.Product.Community' `
        -Url 'https://aka.ms/vs/18/stable/vs_community.exe' -FileName 'vs_community.exe' `
        -Components $components

    $vsPath = Find-VisualStudio -Major 18 -Requires $components
    if (Test-Path -LiteralPath (Join-Path $vsPath 'VC\vcpkg\vcpkg.exe')) {
        Write-Warning "Visual Studio's own vcpkg is installed too. If the build picks the wrong one, remove 'vcpkg package manager' in the Visual Studio Installer."
    }
    $git = Get-Git
    if (-not $git) { throw 'Git was not found after installing Visual Studio.' }


    # --- 3. Go --------------------------------------------------------------

    Write-Step 'Go'
    $releases = Invoke-RestMethod -Uri 'https://go.dev/dl/?mode=json' -UseBasicParsing
    $release = $releases | Where-Object { $_.stable } | Select-Object -First 1
    $goExe = Join-Path $env:ProgramFiles 'Go\bin\go.exe'
    $goVersion = ''
    if (Test-Path -LiteralPath $goExe) { $goVersion = [string](& $goExe version) }
    if ($goVersion -match "\b$([regex]::Escape($release.version))\b") {
        Write-Host "Already installed: $goVersion"
    }
    else {
        $msi = $release.files |
            Where-Object { $_.os -eq 'windows' -and $_.arch -eq 'amd64' -and $_.kind -eq 'installer' } |
            Select-Object -First 1
        $file = Get-Download -Url "https://go.dev/dl/$($msi.filename)" -FileName $msi.filename -Sha256 $msi.sha256
        Invoke-Installer -File (Join-Path $env:SystemRoot 'System32\msiexec.exe') `
            -Arguments "/i `"$file`" /passive /norestart"
    }


    # --- 4. WiX Toolset 3.14 ------------------------------------------------

    Write-Step 'WiX Toolset 3.14.1'
    $wixDir = [Environment]::GetEnvironmentVariable('WIX', 'Machine')
    if ($wixDir -and $wixDir -match 'v3\.14' -and (Test-Path -LiteralPath (Join-Path $wixDir 'bin\candle.exe'))) {
        Write-Host "Already installed: $wixDir"
    }
    else {
        $file = Get-Download -Url $WixUrl -FileName 'wix314.exe' -Sha256 $WixSha256
        Invoke-Installer -File $file -Arguments '/install /quiet /norestart'
    }


    # --- 5. vcpkg -----------------------------------------------------------

    Write-Step 'vcpkg'
    if (Test-Path -LiteralPath (Join-Path $VcpkgDir '.git')) {
        Invoke-Native $git @('-C', $VcpkgDir, 'pull', '--ff-only')
    }
    else {
        Invoke-Native $git @('clone', $VcpkgUrl, $VcpkgDir)
    }
    Invoke-Native (Join-Path $VcpkgDir 'bootstrap-vcpkg.bat') @('-disableMetrics')
    Invoke-Native (Join-Path $VcpkgDir 'vcpkg.exe') @('integrate', 'install')
    [Environment]::SetEnvironmentVariable('VCPKG_ROOT', $VcpkgDir, 'Machine')
    $env:VCPKG_ROOT = $VcpkgDir
    Grant-BuildUser $VcpkgDir


    # --- 6. eduVPN source code ----------------------------------------------

    if (-not $SkipSource) {
        Write-Step 'eduVPN source code'
        if (Test-Path -LiteralPath (Join-Path $SourceDir '.git')) {
            Write-Host "Already present, left unchanged: $SourceDir"
        }
        else {
            Invoke-Native $git @('clone', '--recurse-submodules', $SourceUrl, $SourceDir)
            Grant-BuildUser $SourceDir
        }
    }


    # --- 7. Visual Studio 2022 Build Tools ----------------------------------

    # The documentation only mentions Visual Studio 2026, but the CMake presets in the OpenVPN
    # submodule can name the "Visual Studio 17 2022" generator, which needs a 2022 installation.
    # Without the source code to check, assume that they do.
    $needs2022 = $true
    $presets = Join-Path $SourceDir 'openvpn\CMakePresets.json'
    if (Test-Path -LiteralPath $presets) {
        $needs2022 = (Get-Content -LiteralPath $presets -Raw) -match '"generator"\s*:\s*"Visual Studio 17 2022"'
    }
    if ($needs2022 -and $SkipVS2022) {
        Write-Warning 'OpenVPN may need Visual Studio 2022, which is skipped because of -SkipVS2022.'
    }
    elseif ($needs2022) {
        Write-Step 'Visual Studio 2022 Build Tools (for OpenVPN)'
        Install-VisualStudio -Major 17 -Product 'Microsoft.VisualStudio.Product.BuildTools' `
            -Url 'https://aka.ms/vs/17/release/vs_buildtools.exe' -FileName 'vs_buildtools.exe' `
            -Components @(
                'Microsoft.VisualStudio.Workload.VCTools'
                'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
                'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
                'Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre'
                'Microsoft.VisualStudio.Component.VC.Runtimes.ARM64.Spectre'
                'Microsoft.VisualStudio.Component.Windows11SDK.26100'
            )
    }


    # --- Summary ------------------------------------------------------------

    Write-Step 'Checking the result'
    Update-SessionPath
    $wixDir = [Environment]::GetEnvironmentVariable('WIX', 'Machine')
    $net35 = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v3.5' -ErrorAction SilentlyContinue
    $checks = [ordered]@{
        '.NET Framework 3.5' = [bool]($net35 -and $net35.PSObject.Properties['Install'] -and $net35.Install -eq 1)
        'Visual Studio 2026' = [bool](Find-VisualStudio -Major 18 -Requires $components)
        'Git'                = [bool](Get-Git)
        'Go'                 = Test-Path -LiteralPath $goExe
        'WiX Toolset'        = [bool]($wixDir -and (Test-Path -LiteralPath (Join-Path $wixDir 'bin\candle.exe')))
        'vcpkg'              = Test-Path -LiteralPath (Join-Path $VcpkgDir 'vcpkg.exe')
    }
    if (-not $SkipSource) {
        $checks['eduVPN source code'] = (Test-Path -LiteralPath (Join-Path $SourceDir 'Makefile')) -and (Test-Path -LiteralPath $presets)
    }
    if ($needs2022 -and -not $SkipVS2022) {
        $checks['Visual Studio 2022 Build Tools'] = [bool](Find-VisualStudio -Major 17)
    }
    $missing = @()
    foreach ($name in $checks.Keys) {
        if ($checks[$name]) { Write-Host "  [ OK ] $name" -ForegroundColor Green }
        else { Write-Host "  [MISS] $name" -ForegroundColor Red; $missing += $name }
    }

    if ($script:RebootNeeded) {
        Write-Host ''
        Write-Warning 'Restart Windows before building.'
    }
    if ($missing.Count -gt 0) {
        throw "Not everything is in place: $($missing -join ', '). If a restart is pending, restart and run this script again."
    }

    Write-Host ''
    Write-Host 'Done. Open a NEW "x64 Native Tools Command Prompt" for Visual Studio 2026 and run:'
    if (-not $SkipSource) { Write-Host "  cd /d `"$SourceDir`"" }
    Write-Host '  nmake builddeps'
    Write-Host '  nmake setup        (MSI packages and EXE installer, in bin\Setup)'
    Write-Host 'For debugging, run "nmake register" from the same prompt started as administrator.'
}
finally {
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
