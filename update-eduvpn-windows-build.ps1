<#
.SYNOPSIS
    Updates the software that the eduVPN Windows client is built with.

.DESCRIPTION
    Companion of setup-eduvpn-windows-build.ps1. Run it regularly, and before every release, from a
    normal PowerShell window, NOT as administrator. Close Visual Studio first. It has two parts:

    Updates (as administrator, after one UAC prompt):
      - Visual Studio 2026, and 2022 if it is installed (compilers, Windows SDK, CMake, MSBuild)
      - Git for Windows
      - Go (latest stable)
      - Python 3 (latest stable)
      - Minisign

    Everything else (as you, without administrator rights):
      - vcpkg, which decides the version of OpenSSL and other libraries
      - The eduVPN source code: only reports new changes, unless you give -SourceCommit
      - Windows and WiX: only reports whether updates are available

    It first compares versions, and downloads and installs only what is out of date. If Visual Studio,
    Git, Go, Python and Minisign are all up to date, there is no administrator prompt.

    If one update fails, the others still run, and the script ends with an error. Updates only reach eduVPN when you rebuild it with
    its dependencies; if all went well, the script shows the commands for that.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\update-eduvpn-windows-build.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\update-eduvpn-windows-build.ps1 -SourceCommit <full commit hash that you reviewed>
#>
[CmdletBinding()]
param(
    # The vcpkg folder. Default: VCPKG_ROOT, or else the default of the setup script.
    [string]$VcpkgDir,

    # The folder with the eduVPN source code.
    [string]$SourceDir = (Join-Path $env:USERPROFILE 'source\repos\eduVPN'),

    # Move the eduVPN source code to this commit. Review the changes first.
    [ValidatePattern('^([0-9a-fA-F]{40})?$')]
    [string]$SourceCommit,

    # Internal: used by the script when it starts its administrator part.
    [switch]$MachineSetup
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Makes Invoke-WebRequest much faster in PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$VsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$GoExe = Join-Path $env:ProgramFiles 'Go\bin\go.exe'
$MinisignDir = Join-Path $env:ProgramFiles 'Minisign'

$script:RebootNeeded = $false
$script:Failed = @()
$script:Attention = @()
$script:Updated = $false


# --- Helpers (from the setup script; Get-ElevatedCommand differs) -----------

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
    param([Parameter(Mandatory = $true)][string]$ScriptPath)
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
    if ($hash -ne '@HASH@') { throw 'The update script was changed while it was running.' }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
    & ([scriptblock]::Create($text)) -MachineSetup
}
catch {
    Write-Host "ERROR: $_" -ForegroundColor Red
    $null = Read-Host 'Press Enter to close this window'
    exit 1
}
'@
    return $command.Replace('@PATH@', $ScriptPath.Replace("'", "''")).Replace('@HASH@', $hash)
}

# --- Updates ----------------------------------------------------------------

function Invoke-Update {
    # Runs one update. A failure is remembered, so that the other updates still run.
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    Write-Step $Name
    try { & $Action }
    catch {
        Write-Host "FAILED: $_" -ForegroundColor Red
        $script:Failed += $Name
    }
}

function Add-Attention([string]$Text) {
    # Something the user has to look at. Repeated at the end.
    Write-Warning $Text
    $script:Attention += $Text
}

function Get-LatestGo {
    $releases = Invoke-RestMethod -Uri 'https://go.dev/dl/?mode=json' -UseBasicParsing
    return $releases | Where-Object { $_.stable } | Select-Object -First 1
}

function Get-VisualStudioUpdate {
    # Returns the Visual Studio installations that are out of date.
    if (-not (Test-Path -LiteralPath $VsWhere)) { throw 'Visual Studio is not installed.' }
    $json = (& $VsWhere -products '*' -version '[17.0,19.0)' -format json -utf8) -join "`n"
    $instances = @($json | ConvertFrom-Json | ForEach-Object { $_ })
    if ($instances.Count -eq 0) { throw 'Visual Studio 2026 is not installed.' }

    foreach ($instance in $instances) {
        $latest = $null
        try {
            # Every installation knows the address where its own update channel lists the latest version.
            $content = (Invoke-WebRequest -Uri $instance.channelUri -UseBasicParsing).Content
            if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
            if ($content -match '"buildVersion"\s*:\s*"([0-9]+(\.[0-9]+){1,3})"') { $latest = [version]$Matches[1] }
        }
        catch { Write-Host "Could not read the update channel: $_" }

        $label = "$($instance.displayName) $($instance.installationVersion)"
        if (-not $latest) { Write-Host "${label}: latest version unknown, updating to be sure"; $instance }
        elseif ([version]$instance.installationVersion -lt $latest) { Write-Host "${label}: $latest is available"; $instance }
        else { Write-Host "${label}: up to date" }
    }
}

function Update-VisualStudio {
    foreach ($instance in @(Get-VisualStudioUpdate)) {
        $major = ([version]$instance.installationVersion).Major
        $edition = ($instance.productId -split '\.')[-1].ToLowerInvariant()
        $channel = if ($major -eq 18) { 'stable' } else { 'release' }

        $file = Get-Download -Url "https://aka.ms/vs/$major/$channel/vs_$edition.exe" `
            -FileName "vs_${major}_$edition.exe" -Signer 'Microsoft Corporation'
        # First the installer itself, then Visual Studio, as Microsoft documents it.
        Invoke-Installer -File $file -Arguments '--update --quiet --wait'
        Write-Host 'This can be a large download and take a long time.'
        Invoke-Installer -File $file -Arguments ('update --wait --passive --norestart --installPath "{0}"' -f $instance.installationPath)
    }
}

function Get-InstalledGitVersion {
    # git.exe in the cmd folder is only a launcher without version information, so use the version
    # that the installer registered. It is written as in the name of the installer, such as 2.56.1.2.
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\GitForWindows' -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['CurrentVersion']) { return [string]$key.CurrentVersion }
    return ''
}

function Get-GitUpdate {
    # Returns the installer of the latest Git for Windows, or nothing if that is installed.
    if (-not (Get-Git)) { throw 'Git for Windows is not installed.' }
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -UseBasicParsing
    $asset = $release.assets | Where-Object { $_.name -match '^Git-[0-9.]+-64-bit\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw "No installer found in $($release.tag_name)." }
    $latest = $asset.name -replace '^Git-|-64-bit\.exe$'
    $installed = Get-InstalledGitVersion
    if ($installed -eq $latest) { Write-Host "Git for Windows ${installed}: up to date"; return }
    Write-Host "Git for Windows ${installed}: $latest is available"
    return $asset
}

function Update-Git {
    $asset = Get-GitUpdate
    if (-not $asset) { return }
    # The hash comes from the same site as the file, so the signature is what really counts.
    $file = Get-Download -Url $asset.browser_download_url -FileName 'git.exe' `
        -Sha256 ($asset.digest -replace '^sha256:') -Signer 'Johannes Schindelin'
    Invoke-Installer -File $file -Arguments '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
}

function Get-GoUpdate {
    # Returns the latest Go release, or nothing if that is installed.
    $release = Get-LatestGo
    $installed = 'Go: not installed'
    if (Test-Path -LiteralPath $GoExe) { $installed = [string](& $GoExe version) }
    if ($installed -match "\b$([regex]::Escape($release.version))(\s|$)") { Write-Host "${installed}: up to date"; return }
    Write-Host "${installed}: $($release.version) is available"
    return $release
}

function Update-Go {
    $release = Get-GoUpdate
    if (-not $release) { return }
    $msi = $release.files |
        Where-Object { $_.os -eq 'windows' -and $_.arch -eq 'amd64' -and $_.kind -eq 'installer' } |
        Select-Object -First 1
    $file = Get-Download -Url "https://go.dev/dl/$($msi.filename)" -FileName 'go.msi' `
        -Sha256 $msi.sha256 -Signer 'Google LLC'
    Invoke-Installer -File (Join-Path $env:SystemRoot 'System32\msiexec.exe') `
        -Arguments "/i `"$file`" /passive /norestart"
}

# The next functions, up to Install-Minisign, are the same as in the setup script.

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

function Test-MachineUpdate {
    # Tells whether the administrator part has anything to do. If a check fails, the answer is yes:
    # the administrator part checks again and reports the problem.
    $needed = $false
    foreach ($check in { Get-VisualStudioUpdate }, { Get-GitUpdate }, { Get-GoUpdate }, { Get-PythonUpdate }, { Get-MinisignUpdate }) {
        try { if (@(& $check).Count -gt 0) { $needed = $true } }
        catch { Write-Host "Check failed: $_"; $needed = $true }
    }
    return $needed
}

function Test-VcpkgTool([string]$Path, [string]$Tag) {
    # Tells whether this is the right version of vcpkg.exe, with a valid Microsoft signature.
    # The signature comes first, so that an unchecked program is never started.
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') { return $false }
    return ((& $Path version) -join ' ') -match "\b$([regex]::Escape($Tag))-"
}

function Update-Vcpkg {
    param([Parameter(Mandatory = $true)][string]$Git)
    if (-not (Test-Path -LiteralPath (Join-Path $VcpkgDir '.git'))) { throw "vcpkg was not found in $VcpkgDir." }

    # Cleaning up deletes everything that is not part of vcpkg, also files that Git ignores. So make
    # sure that this really is Microsoft's vcpkg, and stop if someone put work there.
    $origin = [string](& $Git -C $VcpkgDir remote get-url origin)
    if ($origin -notmatch '^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)microsoft/vcpkg(\.git)?/?$') {
        throw "$VcpkgDir is not a clone of https://github.com/microsoft/vcpkg (origin: $origin). Nothing was changed. Give the right folder with -VcpkgDir."
    }
    $branch = [string](& $Git -C $VcpkgDir branch --show-current)
    if ($branch -and $branch -ne 'master') { throw "$VcpkgDir is on branch $branch instead of master. Nothing was changed." }
    $changes = @(& $Git -C $VcpkgDir status --porcelain)
    if ($LASTEXITCODE -ne 0) { throw "git status failed in $VcpkgDir." }
    if ($changes.Count -gt 0) { throw "$VcpkgDir contains changes of your own. Move or undo them first: $($changes -join '; ')" }

    $before = [string](& $Git -C $VcpkgDir rev-parse HEAD)
    # Earlier versions of the setup script installed a fixed version instead of the branch.
    if (-not $branch) { Invoke-Native $Git @('-C', $VcpkgDir, 'switch', 'master') }
    Invoke-Native $Git @('-C', $VcpkgDir, 'pull', '--ff-only', 'origin', 'master')
    $after = [string](& $Git -C $VcpkgDir rev-parse HEAD)

    # Replaces bootstrap-vcpkg.bat, which runs its download without checking it.
    $metadata = Get-Content -LiteralPath (Join-Path $VcpkgDir 'scripts\vcpkg-tool-metadata.txt') -Raw
    if ($metadata -notmatch '(?m)^VCPKG_TOOL_RELEASE_TAG=([0-9A-Za-z.-]+)\s*$') { throw 'Could not find which vcpkg.exe belongs to this version.' }
    $tag = $Matches[1]
    $exe = Join-Path $VcpkgDir 'vcpkg.exe'
    if ($before -eq $after -and (Test-VcpkgTool -Path $exe -Tag $tag)) {
        Write-Host "vcpkg.exe ${tag}: up to date"
    }
    else { Install-VcpkgTool -Git $Git -Path $exe -Tag $tag -Clean ($before -ne $after) }

    $port = Get-Content -LiteralPath (Join-Path $VcpkgDir 'ports\openssl\vcpkg.json') -Raw | ConvertFrom-Json
    $version = [string]($port.PSObject.Properties | Where-Object { $_.Name -like 'version*' } | Select-Object -First 1).Value
    Assert-OpenSslSupported -Version $version
}

function Install-VcpkgTool {
    param(
        [Parameter(Mandatory = $true)][string]$Git,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][bool]$Clean
    )
    $WorkDir = Join-Path $env:TEMP ('eduvpn-update-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $WorkDir
    try {
        $file = Get-Download -Url "https://github.com/microsoft/vcpkg-tool/releases/download/$Tag/vcpkg.exe" `
            -FileName 'vcpkg.exe' -Signer 'Microsoft Corporation'
        if ($Clean) { Invoke-Native $Git @('-C', $VcpkgDir, 'clean', '-fdxq') }
        Move-Item -LiteralPath $file -Destination $Path -Force
    }
    catch {
        # Do not leave an unchecked or outdated vcpkg.exe behind for the next build.
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw
    }
    finally {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $null = New-Item -ItemType File -Path (Join-Path $VcpkgDir 'vcpkg.disable-metrics') -Force
    $script:Updated = $true
}

function Assert-OpenSslSupported {
    # Fails if this OpenSSL series no longer gets security fixes, or if that cannot be determined.
    param([Parameter(Mandatory = $true)][string]$Version)
    $policy = 'See https://openssl-library.org/policies/releasestrat/'
    if ($Version -notmatch '^(\d+\.\d+)\.') { throw "Unexpected OpenSSL version in vcpkg: $Version. $policy" }
    $series = $Matches[1]
    try { $all = Invoke-RestMethod -Uri 'https://endoflife.date/api/openssl.json' -UseBasicParsing }
    catch { throw "vcpkg builds OpenSSL $Version, but could not check whether that is still supported: $_ $policy" }
    $entry = $all | Where-Object { $_.cycle -eq $series } | Select-Object -First 1
    $end = [DateTime]::MinValue
    if (-not $entry -or -not [DateTime]::TryParseExact([string]$entry.eol, 'yyyy-MM-dd',
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$end)) {
        throw "vcpkg builds OpenSSL $Version, but no end date is known for $series. $policy"
    }
    if ($end -le [DateTime]::Today) {
        throw "vcpkg builds OpenSSL $Version, which has not been supported since $($entry.eol). Do not release eduVPN with it. $policy"
    }
    Write-Host "vcpkg builds OpenSSL $Version, supported until $($entry.eol)."
}

function Update-Source {
    param([Parameter(Mandatory = $true)][string]$Git)
    if (-not (Test-Path -LiteralPath (Join-Path $SourceDir '.git'))) { throw "The eduVPN source code was not found in $SourceDir." }
    Invoke-Native $Git @('-C', $SourceDir, 'fetch', '--tags', 'origin')

    if ($SourceCommit -and $SourceCommit -ne [string](& $Git -C $SourceDir rev-parse HEAD)) {
        # Git refuses this if it would overwrite local changes.
        Invoke-Native $Git @('-C', $SourceDir, '-c', 'advice.detachedHead=false', 'checkout', '--detach', $SourceCommit)
        Invoke-Native $Git @('-C', $SourceDir, 'submodule', 'sync', '--recursive')
        Invoke-Native $Git @('-C', $SourceDir, 'submodule', 'update', '--init', '--recursive')
        $script:Updated = $true
    }

    Write-Host "Current version: $(& $Git -C $SourceDir log -1 '--format=%h, %cd, %s' --date=short)"
    $new = @(& $Git -C $SourceDir log '--format=%h %cd %s' --date=short 'HEAD..origin/master')
    if ($LASTEXITCODE -ne 0) { throw 'Could not compare with origin/master.' }
    if ($new.Count -gt 0) {
        $new | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
        if ($new.Count -gt 20) { Write-Host "  ... and $($new.Count - 20) more" }
        $latest = [string](& $Git -C $SourceDir rev-parse origin/master)
        Add-Attention "The eduVPN source code is $($new.Count) change(s) behind. Review them, then run this script with -SourceCommit $latest"
    }
    else { Write-Host 'No newer changes on master.' }

    # WireGuard is built with its own copy of Go, whose version is part of the source code.
    $build = Join-Path $SourceDir 'wireguard-windows\build.bat'
    if ((Test-Path -LiteralPath $build) -and
        (Get-Content -LiteralPath $build -Raw) -match '/dl/(go[0-9.]+)\.windows-') {
        $pinned = $Matches[1]
        $latestGo = (Get-LatestGo).version
        if ($pinned -ne $latestGo) {
            Add-Attention "This eduVPN source code builds WireGuard with $pinned, while $latestGo is available. Only newer source code changes that."
        }
    }
}

function Test-WindowsUpdate {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'").Updates
    if ($found.Count -eq 0) { Write-Host 'No updates waiting.'; return }
    foreach ($update in $found) { Write-Host "  $($update.Title)" }
    Add-Attention "$($found.Count) Windows update(s) are waiting. Install them in Settings > Windows Update."
}

function Test-WixRelease {
    # WiX 3 is at the end of its life, so a new release is unlikely, but it would be a security fix.
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/wixtoolset/wix3/releases/latest' -UseBasicParsing
    if ($release.tag_name -eq 'wix3141rtm') { Write-Host '3.14.1 is still the latest version of WiX 3.' }
    else { Add-Attention "There is a newer WiX 3 release: $($release.html_url)" }
}


# --- Administrator part -----------------------------------------------------

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal $identity
$isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if ($MachineSetup) {
    if (-not $isElevated) { throw 'The administrator part was started without administrator rights.' }

    # Get-ElevatedCommand has already limited where programs and modules are found.
    Set-Location -LiteralPath ([Environment]::SystemDirectory)

    $WorkDir = New-ProtectedDirectory
    # Installers unpack themselves in the temp folder, so protect that too.
    $env:TEMP = $WorkDir
    $env:TMP = $WorkDir

    Invoke-Update 'Visual Studio' { Update-VisualStudio }
    Invoke-Update 'Git for Windows' { Update-Git }
    Invoke-Update 'Go' { Update-Go }
    Invoke-Update 'Python' { Install-Python }
    Invoke-Update 'Minisign' { Install-Minisign }

    if ($script:Failed.Count -gt 0) {
        Write-Host "The downloads and log files are kept in $WorkDir (administrators only)."
        throw "These updates failed: $($script:Failed -join ', '). See the messages above."
    }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($script:RebootNeeded) { exit 3010 }
    exit 0
}


# --- User part --------------------------------------------------------------

if ($isElevated) {
    throw 'Run this script from a normal PowerShell window, not as administrator. It asks for administrator rights when it needs them.'
}
if (Get-Process -Name 'devenv' -ErrorAction SilentlyContinue) {
    throw 'Close Visual Studio first, and run this script again.'
}
if (-not $VcpkgDir) { $VcpkgDir = [Environment]::GetEnvironmentVariable('VCPKG_ROOT', 'User') }
if (-not $VcpkgDir) { $VcpkgDir = Join-Path $env:USERPROFILE 'vcpkg' }

Invoke-Update 'Visual Studio, Git, Go, Python and Minisign' {
    if (-not (Test-MachineUpdate)) { return }
    Write-Host 'Updating. A new window opens after the administrator prompt.'
    $script:Updated = $true
    $command = Get-ElevatedCommand -ScriptPath $PSCommandPath
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $process = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded" -Verb RunAs -PassThru
    $null = $process.Handle   # Without this, ExitCode can be empty in PowerShell 5.1
    $process.WaitForExit()
    if ($process.ExitCode -eq 3010) { $script:RebootNeeded = $true }
    elseif ($process.ExitCode -ne 0) { throw 'Not all updates succeeded. See the message in the administrator window.' }
    Write-Host 'Finished.'
}

$git = Get-Git
Invoke-Update 'vcpkg' {
    if (-not $git) { throw 'Git for Windows was not found.' }
    Update-Vcpkg -Git $git
}
Invoke-Update 'eduVPN source code' {
    if (-not $git) { throw 'Git for Windows was not found.' }
    Update-Source -Git $git
}
Invoke-Update 'WiX Toolset (check only)' { Test-WixRelease }
Invoke-Update 'Windows (check only)' { Test-WindowsUpdate }


# --- Summary ----------------------------------------------------------------

Write-Step 'Result'
foreach ($text in $script:Attention) { Write-Host "  [TODO] $text" -ForegroundColor Yellow }
if ($script:RebootNeeded) { Write-Host '  [TODO] Restart Windows before building.' -ForegroundColor Yellow }
foreach ($name in $script:Failed) { Write-Host "  [FAIL] $name" -ForegroundColor Red }

Write-Host ''
if ($script:Failed.Count -gt 0) {
    throw "Do not build yet. Not everything was updated: $($script:Failed -join ', '). Solve this and run the script again."
}
if (-not $script:Updated) {
    Write-Host 'Everything was already up to date. If you have not rebuilt since the last update, do so now.'
}
Write-Host 'Updates only reach eduVPN when you rebuild it with its dependencies. In a NEW'
Write-Host '"x64 Native Tools Command Prompt" for Visual Studio 2026, without administrator rights:'
Write-Host "  cd /d `"$SourceDir`""
Write-Host '  nmake clean cleandeps'
Write-Host '  nmake builddeps'
Write-Host '  nmake setup'
