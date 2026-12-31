<#
.SYNOPSIS
    Installs the prerequisites for building the eduVPN Windows client on a clean x64 Windows 11.

.DESCRIPTION
    Automates the "Pre-requisites" section of:
    https://codeberg.org/eduVPN/windows/src/branch/master/doc/Development.md

    Run it from a normal PowerShell window, NOT as administrator. It has two parts:

    Installers (as administrator, after one UAC prompt):
      - .NET Framework 3.5 (needed by WiX)
      - Visual Studio 2026 Community with the required workloads and components
      - Go (latest stable)
      - WiX Toolset 3.14.1
      - Python 3 (latest stable, for OpenVPN)
      - Minisign, latest release (every nmake command needs it, also without a signing key)

    Everything else (as you, without administrator rights):
      - vcpkg, latest version of its master branch, with VCPKG_ROOT and MSBuild integration
      - The eduVPN source code with its submodules, at a pinned commit

    The script can be run again: whatever is already in place is skipped.
    Code signing, a Minisign key and VirusTotal are not set up.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1 -SourceDir D:\src\eduVPN
#>
[CmdletBinding()]
param(
    # Where to clone vcpkg. Must not contain spaces (pkcs11-helper fails to build otherwise).
    # Use a folder that other users of this computer cannot write to.
    [string]$VcpkgDir = (Join-Path $env:USERPROFILE 'vcpkg'),

    # Where to clone the eduVPN source code.
    [string]$SourceDir = (Join-Path $env:USERPROFILE 'source\repos\eduVPN'),

    # Do not clone the eduVPN source code.
    [switch]$SkipSource,

    # Internal: used by the script when it starts its administrator part.
    [switch]$MachineSetup,
    [switch]$InstallVS2022
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Makes Invoke-WebRequest much faster in PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# The eduVPN source code is pinned to a commit, which also fixes the commit of every submodule.
# Review the changes before updating this.
$SourceUrl = 'https://codeberg.org/eduVPN/windows.git'
$SourceCommit = 'e1af84e554ff2d428cd8df88442176c8ee1488d6'   # master, 2026-11-12

$VcpkgUrl = 'https://github.com/microsoft/vcpkg.git'

$WixUrl = 'https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314.exe'
$WixSha256 = '6BF6D03D6923D9EF827AE1D943B90B42B8EBB1B0F68EF6D55F868FA34C738A29'

$MinisignDir = Join-Path $env:ProgramFiles 'Minisign'

$VsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$GoExe = Join-Path $env:ProgramFiles 'Go\bin\go.exe'

# Recommended components are deliberately not all included: they contain Visual Studio's
# own copy of vcpkg, which can take precedence over VCPKG_ROOT in the developer prompt.
$VS2026Components = @(
    'Microsoft.VisualStudio.Workload.ManagedDesktop'
    'Microsoft.VisualStudio.Workload.NativeDesktop'
    'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
    'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
    'Microsoft.VisualStudio.Component.VC.Tools.ARM64EC'
    'Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre'
    'Microsoft.VisualStudio.Component.VC.Runtimes.ARM64.Spectre'
    'Microsoft.VisualStudio.Component.VC.CMake.Project'
    'Microsoft.VisualStudio.Component.Windows11SDK.26100'
    # Not in the documentation, but the C# projects target 4.8 and (for ARM64) 4.8.1.
    'Microsoft.Net.Component.4.8.TargetingPack'
    'Microsoft.Net.Component.4.8.1.TargetingPack'
    'Microsoft.Net.Component.4.8.1.SDK'
)
$VS2022Components = @(
    'Microsoft.VisualStudio.Workload.VCTools'
    'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
    'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
    'Microsoft.VisualStudio.Component.VC.Runtimes.x86.x64.Spectre'
    'Microsoft.VisualStudio.Component.VC.Runtimes.ARM64.Spectre'
    'Microsoft.VisualStudio.Component.Windows11SDK.26100'
)

$script:RebootNeeded = $false


# --- Helpers ----------------------------------------------------------------

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "==> $Text" -ForegroundColor Cyan
}

function Get-Download {
    # Downloads a file to $WorkDir and checks its hash, its signature, or both.
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$FileName,
        [string]$Sha256,
        [string]$Signer
    )
    if (-not $Sha256 -and -not $Signer) { throw "No way to check $FileName was given." }
    $path = Join-Path $WorkDir $FileName
    Write-Host "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $path -UseBasicParsing

    if ($Sha256) {
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        if ($actual -ne $Sha256) {
            throw "SHA256 mismatch for ${FileName}: expected $Sha256, got $actual."
        }
    }
    if ($Signer) {
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($signature.Status -ne 'Valid' -or
            $signature.SignerCertificate.Subject -notmatch "(^|, )O=$([regex]::Escape($Signer))(,|$)") {
            throw "$FileName is not validly signed by $Signer (status: $($signature.Status))."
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

function Get-Git {
    # Only trusts the location that the Git for Windows installer registered machine-wide,
    # not whatever git.exe comes first on the PATH.
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\GitForWindows' -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['InstallPath']) {
        $git = Join-Path $key.InstallPath 'cmd\git.exe'
        if (Test-Path -LiteralPath $git) { return $git }
    }
    return $null
}

function Test-Net35 {
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v3.5' -ErrorAction SilentlyContinue
    return [bool]($key -and $key.PSObject.Properties['Install'] -and $key.Install -eq 1)
}

function Test-Wix {
    $dir = [Environment]::GetEnvironmentVariable('WIX', 'Machine')
    return [bool]($dir -and $dir -match 'v3\.14' -and (Test-Path -LiteralPath (Join-Path $dir 'bin\candle.exe')))
}

function Test-NeedsVS2022 {
    # The documentation only mentions Visual Studio 2026, but the CMake presets in the OpenVPN
    # submodule can name the "Visual Studio 17 2022" generator, which needs a 2022 installation.
    # The pinned source code needs it, so the answer is yes unless a local clone says otherwise.
    $presets = Join-Path $SourceDir 'openvpn\CMakePresets.json'
    if (-not (Test-Path -LiteralPath $presets)) { return $true }
    $text = Get-Content -LiteralPath $presets -Raw
    if ($text -notmatch '"configurePresets"') {
        Write-Warning "Unexpected contents of $presets, assuming that OpenVPN needs Visual Studio 2022."
        return $true
    }
    return $text -match '"generator"\s*:\s*"Visual Studio 17 2022"'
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

    $bootstrapper = Get-Download -Url $Url -FileName $FileName -Signer 'Microsoft Corporation'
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

function New-ProtectedDirectory {
    # Creates a folder that only administrators can change, so that programs without
    # administrator rights cannot replace an installer after it was checked.
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $admins = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $security.SetOwner($admins)
    foreach ($sid in $admins, (New-Object Security.Principal.SecurityIdentifier 'S-1-5-18')) {
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule `
            $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    $path = Join-Path $env:ProgramFiles ('eduvpn-setup-' + [Guid]::NewGuid().ToString('N'))
    # Sets the permissions while creating the folder, which leaves no gap.
    $null = [IO.Directory]::CreateDirectory($path, $security)
    return $path
}

function Get-ElevatedCommand {
    # Builds the command for the administrator part. It reads this script once, checks that it
    # is still the same file, and runs what it read. Changing the file meanwhile has no effect.
    #
    # PowerShell also looks for modules in the user's Documents folder, even for basic commands such
    # as Join-Path. So the very first thing is to limit where programs and modules are found. Until
    # then, use only .NET and no commands. The locations come from Windows itself, because a normal
    # user can change environment variables.
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][bool]$WithVS2022
    )
    $hash = (Get-FileHash -LiteralPath $ScriptPath -Algorithm SHA256).Hash
    $command = @'
$system32 = [Environment]::SystemDirectory
$env:PSModulePath = "$system32\WindowsPowerShell\v1.0\Modules"
$env:SystemRoot = [IO.Path]::GetDirectoryName($system32)
$env:Path = "$system32;$env:SystemRoot;$system32\Wbem;$system32\WindowsPowerShell\v1.0"
$env:ProgramFiles = [Environment]::GetFolderPath('ProgramFiles')
${env:ProgramFiles(x86)} = [Environment]::GetFolderPath('ProgramFilesX86')
$ErrorActionPreference = 'Stop'
try {
    $bytes = [IO.File]::ReadAllBytes('@PATH@')
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)) -replace '-'
    if ($hash -ne '@HASH@') { throw 'The setup script was changed while it was running.' }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
    & ([scriptblock]::Create($text)) -MachineSetup -InstallVS2022:@VS2022@
}
catch {
    Write-Host "ERROR: $_" -ForegroundColor Red
    $null = Read-Host 'Press Enter to close this window'
    exit 1
}
'@
    return $command.Replace('@PATH@', $ScriptPath.Replace("'", "''")).Replace('@HASH@', $hash).Replace(
        '@VS2022@', $(if ($WithVS2022) { '$true' } else { '$false' }))
}

function Add-ToPathValue {
    # Returns the PATH value with the folder added at the end, or unchanged if it is already there.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value,
        [Parameter(Mandatory = $true)][string]$Directory
    )
    $present = $Value -split ';' | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') }
    if ($present -contains $Directory.TrimEnd('\')) { return $Value }
    return (($Value.TrimEnd(';') + ';' + $Directory).TrimStart(';'))
}

function Add-MachinePath([string]$Directory) {
    # Edits the registry, because SetEnvironmentVariable would replace %SystemRoot% and the like
    # in the existing PATH by fixed folders.
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
    try {
        $old = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if (-not $old) { throw 'Could not read the PATH of this computer.' }
        $new = Add-ToPathValue -Value $old -Directory $Directory
        if ($new -cne $old) { $key.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString) }
    }
    finally { $key.Close() }
    # Removing a variable that does not exist changes nothing, but tells Windows to read PATH again.
    [Environment]::SetEnvironmentVariable('EDUVPN_SETUP_REFRESH', $null, 'Machine')
}

function Get-InstalledPython {
    # Returns the version and folder of the newest Python 3 that is installed for all users.
    Get-ChildItem 'HKLM:\SOFTWARE\Python\PythonCore' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match '^3\.\d+$' } |
        ForEach-Object {
            $version = [string]$_.GetValue('Version')
            $install = $_.OpenSubKey('InstallPath')
            if ($install) {
                $folder = [string]$install.GetValue('')
                if ($version -match '^3\.\d+\.\d+$' -and $folder -and (Test-Path -LiteralPath (Join-Path $folder 'python.exe'))) {
                    New-Object PSObject -Property @{ Version = [version]$version; Folder = $folder }
                }
            }
        } | Sort-Object Version -Descending | Select-Object -First 1
}

function Get-PythonUpdate {
    # Returns the installer of the latest stable Python 3, or nothing if that is installed.
    $all = Invoke-RestMethod -UseBasicParsing `
        -Uri 'https://www.python.org/api/v2/downloads/release/?is_published=true&pre_release=false&version=3'
    $releases = $all | ForEach-Object { $_ } | Where-Object { $_.name -match '^Python 3\.\d+\.\d+$' } |
        Sort-Object { [version]($_.name -replace '^Python ') } -Descending
    foreach ($release in $releases) {
        $id = ($release.resource_uri.TrimEnd('/') -split '/')[-1]
        $files = Invoke-RestMethod -UseBasicParsing -Uri "https://www.python.org/api/v2/downloads/release_file/?release=$id"
        $file = $files | ForEach-Object { $_ } | Where-Object { $_.url -match '/python-[0-9.]+-amd64\.exe$' } | Select-Object -First 1
        # Python is replacing this kind of installer by an install manager for one user. Until this
        # script supports that, use the newest version that still has an installer.
        if ($file) { break }
        Write-Warning "$($release.name) has no installer for all users, trying an older version."
    }
    if (-not $file) { throw 'No Python installer found on python.org.' }

    $latest = [version]($release.name -replace '^Python ')
    $installed = Get-InstalledPython
    if ($installed -and $installed.Version -ge $latest) { Write-Host "Python $($installed.Version): up to date"; return }
    $label = if ($installed) { $installed.Version } else { '(not installed for all users)' }
    Write-Host "Python ${label}: $latest is available"
    return $file
}

function Install-Python {
    # The OpenVPN build runs python.exe, so it must be on the PATH. The Python that comes with Visual
    # Studio is not, and it is version 3.9, which no longer gets security fixes.
    $update = Get-PythonUpdate
    if ($update) {
        # The hash comes from the same site as the file, so the signature is what really counts.
        $file = Get-Download -Url $update.url -FileName 'python.exe' -Sha256 $update.sha256_sum -Signer 'Python Software Foundation'
        Invoke-Installer -File $file -Arguments '/quiet InstallAllUsers=1 PrependPath=1 Include_test=0'
    }
    $installed = Get-InstalledPython
    if (-not $installed) { throw 'Python was not found after installing it.' }
    # Only needed if Python was installed earlier without this option.
    Add-MachinePath $installed.Folder
}

function Get-MinisignUpdate {
    # Returns the latest Minisign release, or nothing if that is installed.
    #
    # The version is kept in a file, because the administrator part should not run minisign.exe:
    # it has no publisher signature that can be checked.
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/jedisct1/minisign/releases/latest' -UseBasicParsing
    $versionFile = Join-Path $MinisignDir 'version.txt'
    $installed = '(unknown version or not installed)'
    if ((Test-Path -LiteralPath (Join-Path $MinisignDir 'minisign.exe')) -and (Test-Path -LiteralPath $versionFile)) {
        $installed = ([string](Get-Content -LiteralPath $versionFile -Raw)).Trim()
    }
    if ($installed -eq $release.tag_name) { Write-Host "Minisign ${installed}: up to date"; return }
    Write-Host "Minisign ${installed}: $($release.tag_name) is available"
    return $release
}

function Install-Minisign {
    # The eduVPN Makefile starts minisign.exe for every target, so nmake stops if it is not there.
    $release = Get-MinisignUpdate
    if ($release) {
        $asset = $release.assets | Where-Object { $_.name -match '^minisign-[0-9.]+-win64\.zip$' } | Select-Object -First 1
        if (-not $asset) { throw "No Windows version found in Minisign $($release.tag_name)." }
        # The hash comes from the same site as the file. It detects a damaged download, but does not
        # prove who made it.
        $file = Get-Download -Url $asset.browser_download_url -FileName 'minisign.zip' -Sha256 ($asset.digest -replace '^sha256:')
        $unpacked = Join-Path $WorkDir 'minisign'
        Expand-Archive -LiteralPath $file -DestinationPath $unpacked
        $new = Get-ChildItem -LiteralPath $unpacked -Recurse -Filter 'minisign.exe' |
            Where-Object { $_.Directory.Name -eq 'x86_64' } | Select-Object -First 1
        if (-not $new) { throw "minisign.exe for x64 was not found in $($asset.name)." }
        $null = New-Item -ItemType Directory -Path $MinisignDir -Force
        # Copy and not move, so that the file gets the permissions of Program Files.
        Copy-Item -LiteralPath $new.FullName -Destination (Join-Path $MinisignDir 'minisign.exe') -Force
        Set-Content -LiteralPath (Join-Path $MinisignDir 'version.txt') -Value $release.tag_name -Encoding ASCII
        Write-Host "Installed Minisign $($release.tag_name) in $MinisignDir"
    }
    Add-MachinePath $MinisignDir
}

function Install-MachineSoftware {
    # The administrator part. It must not run anything from a folder that a normal user can change.
    Write-Step '.NET Framework 3.5'
    if (Test-Net35) {
        Write-Host 'Already installed.'
    }
    elseif ([Environment]::OSVersion.Version.Build -ge 28000) {
        # Windows 11 26H1 and later no longer offer it as a Windows feature.
        $file = Get-Download -Url 'https://go.microsoft.com/fwlink/?LinkID=2337635' `
            -FileName 'DotNet35Setup.exe' -Signer 'Microsoft Corporation'
        Invoke-Installer -File $file -Arguments '/quiet'
    }
    else {
        $result = Enable-WindowsOptionalFeature -Online -FeatureName NetFx3 -All -NoRestart
        if ($result.RestartNeeded) { $script:RebootNeeded = $true }
    }

    Write-Step 'Visual Studio 2026 Community'
    $components = $VS2026Components
    if (-not (Get-Git)) { $components += 'Microsoft.VisualStudio.Component.Git' }
    Install-VisualStudio -Major 18 -Product 'Microsoft.VisualStudio.Product.Community' `
        -Url 'https://aka.ms/vs/18/stable/vs_community.exe' -FileName 'vs_community.exe' `
        -Components $components

    if ($InstallVS2022) {
        Write-Step 'Visual Studio 2022 Build Tools (for OpenVPN)'
        Install-VisualStudio -Major 17 -Product 'Microsoft.VisualStudio.Product.BuildTools' `
            -Url 'https://aka.ms/vs/17/release/vs_buildtools.exe' -FileName 'vs_buildtools.exe' `
            -Components $VS2022Components
    }

    Write-Step 'Go'
    $releases = Invoke-RestMethod -Uri 'https://go.dev/dl/?mode=json' -UseBasicParsing
    $release = $releases | Where-Object { $_.stable } | Select-Object -First 1
    $goVersion = ''
    if (Test-Path -LiteralPath $GoExe) { $goVersion = [string](& $GoExe version) }
    if ($goVersion -match "\b$([regex]::Escape($release.version))\b") {
        Write-Host "Already installed: $goVersion"
    }
    else {
        $msi = $release.files |
            Where-Object { $_.os -eq 'windows' -and $_.arch -eq 'amd64' -and $_.kind -eq 'installer' } |
            Select-Object -First 1
        # The hash comes from the same site as the file, so the signature is what really counts.
        $file = Get-Download -Url "https://go.dev/dl/$($msi.filename)" -FileName 'go.msi' `
            -Sha256 $msi.sha256 -Signer 'Google LLC'
        Invoke-Installer -File (Join-Path $env:SystemRoot 'System32\msiexec.exe') `
            -Arguments "/i `"$file`" /passive /norestart"
    }

    Write-Step 'WiX Toolset 3.14.1'
    if (Test-Wix) {
        Write-Host 'Already installed.'
    }
    else {
        $file = Get-Download -Url $WixUrl -FileName 'wix314.exe' -Sha256 $WixSha256
        Invoke-Installer -File $file -Arguments '/install /quiet /norestart'
    }

    Write-Step 'Python'
    Install-Python

    Write-Step 'Minisign'
    Install-Minisign
}

function Install-Vcpkg {
    param([Parameter(Mandatory = $true)][string]$Git)
    if (Test-Path -LiteralPath (Join-Path $VcpkgDir '.git')) {
        Write-Host "Already present, version left unchanged: $VcpkgDir"
    }
    else {
        # The master branch, so that the update steps in the eduVPN documentation (git pull) work.
        Invoke-Native $Git @('clone', '--branch', 'master', $VcpkgUrl, $VcpkgDir)
    }
    $exe = Join-Path $VcpkgDir 'vcpkg.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        # Downloads the vcpkg.exe that belongs to this version.
        Invoke-Native (Join-Path $VcpkgDir 'bootstrap-vcpkg.bat') @('-disableMetrics')
    }
    Invoke-Native $exe @('integrate', 'install')
    [Environment]::SetEnvironmentVariable('VCPKG_ROOT', $VcpkgDir, 'User')
}

function Get-EmptySubmodule {
    # Returns the submodules without files. After an interrupted download, Git can consider an empty
    # submodule up to date, so its own status is not enough.
    param([Parameter(Mandatory = $true)][string]$Git)
    foreach ($line in @(& $Git -C $SourceDir config --file .gitmodules --get-regexp 'path$')) {
        $path = ($line -split ' ', 2)[1]
        $files = Get-ChildItem -LiteralPath (Join-Path $SourceDir $path) -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne '.git' }
        if (-not $files) { $path }
    }
}

function Install-Source {
    param([Parameter(Mandatory = $true)][string]$Git)
    if (Test-Path -LiteralPath (Join-Path $SourceDir '.git')) {
        $head = [string](& $Git -C $SourceDir rev-parse HEAD)
        if ($head -ne $SourceCommit) {
            Write-Warning "$SourceDir is left unchanged. It is not at the commit this script pins ($SourceCommit)."
            return
        }
        Write-Host "Already present: $SourceDir"
    }
    else {
        Invoke-Native $Git @('clone', '--no-checkout', $SourceUrl, $SourceDir)
        Invoke-Native $Git @('-C', $SourceDir, '-c', 'advice.detachedHead=false', 'checkout', '--detach', $SourceCommit)
    }
    # Also completes an earlier run that was interrupted here. Without --force, Git can leave them
    # empty. Nothing is overwritten, because this only touches submodules without files.
    $empty = @(Get-EmptySubmodule -Git $Git)
    if ($empty.Count -gt 0) {
        Invoke-Native $Git (@('-C', $SourceDir, 'submodule', 'update', '--init', '--recursive', '--force', '--') + $empty)
    }
}


# --- Checks before starting -------------------------------------------------

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal $identity
$isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw "This script needs 64-bit PowerShell on x64 Windows (found: $env:PROCESSOR_ARCHITECTURE)."
}
if ([Environment]::OSVersion.Version.Build -lt 22000) {
    throw "This script is meant for Windows 11 (found build $([Environment]::OSVersion.Version.Build))."
}


# --- Administrator part -----------------------------------------------------

if ($MachineSetup) {
    if (-not $isElevated) { throw 'The administrator part was started without administrator rights.' }

    # Get-ElevatedCommand has already limited where programs and modules are found.
    Set-Location -LiteralPath ([Environment]::SystemDirectory)

    $WorkDir = New-ProtectedDirectory
    # Installers unpack themselves in the temp folder, so protect that too.
    $env:TEMP = $WorkDir
    $env:TMP = $WorkDir
    try {
        Install-MachineSoftware
    }
    catch {
        Write-Host "The downloads and log files are kept in $WorkDir (administrators only)."
        throw
    }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($script:RebootNeeded) { exit 3010 }
    exit 0
}


# --- User part --------------------------------------------------------------

if ($isElevated) {
    throw 'Run this script from a normal PowerShell window, not as administrator. It asks for administrator rights when it needs them. If this account is always elevated, use a standard account instead.'
}
if ($VcpkgDir -notmatch '^[A-Za-z]:\\\S+$') {
    throw "The vcpkg folder must be a full path without spaces (now: $VcpkgDir). Choose another one with -VcpkgDir."
}

# The Visual Studio 2022 Build Tools are not installed. To turn that on again, for example if CMake
# reports that it cannot find "Visual Studio 17 2022", replace $false by (Test-NeedsVS2022).
# $needs2022 = (Test-NeedsVS2022)
$needs2022 = $false

Write-Step 'Installers (a new window opens after the administrator prompt)'
$command = Get-ElevatedCommand -ScriptPath $PSCommandPath -WithVS2022 $needs2022
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$process = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded" -Verb RunAs -PassThru
$null = $process.Handle   # Without this, ExitCode can be empty in PowerShell 5.1
$process.WaitForExit()
if ($process.ExitCode -eq 3010) { $script:RebootNeeded = $true }
elseif ($process.ExitCode -ne 0) { throw 'The administrator part failed. See the message in its window.' }
Write-Host 'Finished.'

$git = Get-Git
if (-not $git) { throw 'Git for Windows was not found after installing Visual Studio.' }

Write-Step 'vcpkg'
Install-Vcpkg -Git $git

if (-not $SkipSource) {
    Write-Step 'eduVPN source code'
    Install-Source -Git $git
}


# --- Summary ----------------------------------------------------------------

Write-Step 'Checking the result'
$vsPath = Find-VisualStudio -Major 18 -Requires $VS2026Components
$checks = [ordered]@{
    '.NET Framework 3.5' = Test-Net35
    'Visual Studio 2026' = [bool]$vsPath
    'Git'                = [bool](Get-Git)
    'Go'                 = Test-Path -LiteralPath $GoExe
    'WiX Toolset'        = Test-Wix
    'Python'             = [bool](Get-InstalledPython)
    'Minisign'           = Test-Path -LiteralPath (Join-Path $MinisignDir 'minisign.exe')
    'vcpkg'              = Test-Path -LiteralPath (Join-Path $VcpkgDir 'vcpkg.exe')
}
if (-not $SkipSource) {
    $checks['eduVPN source code'] = (Test-Path -LiteralPath (Join-Path $SourceDir 'Makefile')) -and
        @(Get-EmptySubmodule -Git $git).Count -eq 0
}
if ($needs2022) {
    $checks['Visual Studio 2022 Build Tools'] = [bool](Find-VisualStudio -Major 17 -Requires $VS2022Components)
}
$missing = @()
foreach ($name in $checks.Keys) {
    if ($checks[$name]) { Write-Host "  [ OK ] $name" -ForegroundColor Green }
    else { Write-Host "  [MISS] $name" -ForegroundColor Red; $missing += $name }
}

if ($vsPath -and (Test-Path -LiteralPath (Join-Path $vsPath 'VC\vcpkg\vcpkg.exe'))) {
    Write-Warning "Visual Studio's own vcpkg is installed too. If the build picks the wrong one, remove 'vcpkg package manager' in the Visual Studio Installer."
}
if ($script:RebootNeeded) { Write-Warning 'Restart Windows before building.' }
if ($missing.Count -gt 0) {
    throw "Not everything is in place: $($missing -join ', '). If a restart is pending, restart and run this script again."
}

Write-Host ''
Write-Host 'Done. Open a NEW "x64 Native Tools Command Prompt" for Visual Studio 2026 and run:'
if (-not $SkipSource) { Write-Host "  cd /d `"$SourceDir`"" }
Write-Host '  nmake builddeps'
Write-Host '  nmake setup        (MSI packages and EXE installer, in bin\Setup)'
Write-Host 'Run these without administrator rights. Use "nmake register" only in a virtual machine: it runs'
Write-Host 'the build as administrator and installs services that run from the source folder. See the README.'
