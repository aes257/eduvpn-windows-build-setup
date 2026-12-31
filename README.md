# eduVPN Windows build environment setup

Two PowerShell scripts for building the
[eduVPN client for Windows](https://codeberg.org/eduVPN/windows) on Windows 11:

- `setup-eduvpn-windows-build.ps1` prepares a clean machine.
- `update-eduvpn-windows-build.ps1` keeps it up to date, see [Keeping it safe](#keeping-it-safe).

The setup script automates the *Pre-requisites* section of the eduVPN
[development documentation](https://codeberg.org/eduVPN/windows/src/branch/master/doc/Development.md).
This is not an official eduVPN project.

> **Status:** both scripts pass a syntax check in PowerShell 7.7.1, and their functions were
> tested with stand-ins on macOS. They have not yet been run on Windows. Try them in a virtual
> machine first, and take a snapshot before you start.

## Requirements

- Windows 11, x64. Windows on ARM is not supported by the script.
- An administrator password or account for the UAC prompt. The account you build with does not
  have to be an administrator itself.
- An internet connection and plenty of free disk space for Visual Studio.

## Usage

1. Download `setup-eduvpn-windows-build.ps1`.
2. Open a normal Windows PowerShell window, **not** as administrator.
3. Go to the folder with the script and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1
   ```

4. Approve the administrator prompt. A second window opens for the installers.
5. Restart Windows if the script asks for it.

The script ends with a list showing what is in place and what is missing. It can be run again
after a failure or a restart: finished steps are skipped.

The Visual Studio installers run without asking questions, so running the script means you accept
the license terms of the software it installs.

### Options

| Option | Default | Purpose |
| --- | --- | --- |
| `-VcpkgDir <path>` | `%USERPROFILE%\vcpkg` | Where to install vcpkg. The path must not contain spaces, and other users should not be able to write to it. |
| `-SourceDir <path>` | `%USERPROFILE%\source\repos\eduVPN` | Where to clone the eduVPN source code. An existing clone stays at its own version. |
| `-SkipSource` | off | Do not clone the eduVPN source code. |

## What it installs

| Component | Notes |
| --- | --- |
| .NET Framework 3.5 | Needed by WiX. A Windows feature up to 25H2, a separate installer from 26H1. |
| Visual Studio 2026 Community | .NET and C++ desktop workloads, x64/x86 and ARM64 tools, Spectre-mitigated libraries, Windows 11 SDK and CMake. Git too, if it is not installed yet. |
| Go | Latest stable release. |
| WiX Toolset 3.14.1 | WiX 4 and later do not work with eduVPN. |
| Python 3 | Latest stable version, for all users and on the `PATH`. OpenVPN's build needs it. |
| Minisign | Latest official release, in `C:\Program Files\Minisign`, which is added to the `PATH` of the computer. The eduVPN documentation only mentions it for signing, but without it every `nmake` command stops, `nmake builddeps` included. |
| vcpkg | Latest version of its `master` branch. Also sets `VCPKG_ROOT` and the MSBuild integration for your account. |
| eduVPN source code | A pinned commit, including submodules. |

## Security

- **Only the installers run as administrator.** vcpkg, Git and the source code are handled with
  your normal rights, in your own user folder. The script refuses to start as administrator, so
  accounts that are always elevated, such as the built-in Administrator, cannot use it.
- **Every download for the administrator part is checked first:**

  | Download | Check |
  | --- | --- |
  | Visual Studio, .NET Framework 3.5 | Microsoft signature |
  | Go | Google signature, and the hash from go.dev |
  | Python | Python Software Foundation signature, and the hash from python.org |
  | WiX | Hash fixed in the script |
  | Minisign | Hash from GitHub, the same site as the download. This detects a damaged file, but not a tampered release. The script never runs Minisign as administrator. |

- **Installers cannot be swapped after the check.** They are downloaded to, and unpacked in, a
  folder that only administrators can change.
- **The eduVPN source code is pinned** to one commit, which also fixes the commit of each submodule.
  Later changes on Codeberg do not reach your build until you choose them.

What this does not protect against:

- **vcpkg is not pinned or checked during setup.** The setup script takes the newest state of the `master` branch from GitHub
  over HTTPS and runs vcpkg's own `bootstrap-vcpkg.bat`, which does not verify the `vcpkg.exe` it
  downloads. This happens without administrator rights, but vcpkg does build libraries that end up
  in eduVPN.
- **Pinning is not a review.** It keeps the source code from changing, but does not show that it is safe.
- **Malware that already runs in your account.** If that account is an administrator, Windows does
  not treat the UAC prompt as a hard security boundary. For stronger separation, build with a
  standard account and enter a separate administrator's password at the prompt.

## Keeping it safe

Run the update script at least once a month, and before every release. Close Visual Studio, open a
normal PowerShell window, **not** as administrator, and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\update-eduvpn-windows-build.ps1
```

| Component | Why it matters | What the script does |
| --- | --- | --- |
| vcpkg | Decides the version of OpenSSL and other libraries **inside eduVPN** | Updates it to the newest `master`, and fails if its OpenSSL series is end-of-life |
| Go | Its standard library, including TLS, ends up **inside eduVPN** | Updates to the latest stable release |
| eduVPN source code | Contains OpenVPN, WireGuard and eduvpn-common, and pins the Go version for WireGuard | Reports new changes; updates only with `-SourceCommit` |
| Visual Studio 2026 (and 2022, if installed) | Its compilers and runtime libraries end up **inside eduVPN** | Updates every installed edition, also ones you use for other work |
| Git for Windows | Processes downloaded source code | Updates to the latest release |
| Python 3 | Runs scripts during the OpenVPN build | Updates to the latest stable version |
| Minisign | Signs releases, and runs with every `nmake` command | Updates to the latest release |
| Windows, with .NET Framework | Protects the build computer itself | Reports waiting updates; install them in Settings |
| WiX 3.14.1 | Builds the installers | Reports a newer version 3; none is expected, because WiX 3 is no longer developed |

The script first compares versions, and downloads and installs only what is out of date. If Visual
Studio, Git, Go, Python and Minisign are all up to date, there is no administrator prompt.

The same security rules apply as for the setup script: Visual Studio, Git, Go and Python are updated as
administrator after a signature check, and Minisign after a hash check. The rest runs without
administrator rights. The update script
also downloads `vcpkg.exe` itself and requires a valid Microsoft signature, instead of running
`bootstrap-vcpkg.bat`. If one update fails, the others still run. The script then ends with a list of
what failed, and does not show the build commands: solve the problem and run it again before you build.

The end-of-life dates for OpenSSL come from [endoflife.date](https://endoflife.date/openssl), a
community website. If it cannot be reached, or does not know the version, the vcpkg update counts as failed.

**Always rebuild afterwards.** An update does not change what you built earlier:

```bat
nmake clean cleandeps
nmake builddeps
nmake setup
```

| Option | Default | Purpose |
| --- | --- | --- |
| `-VcpkgDir <path>` | `VCPKG_ROOT` | The vcpkg folder. Everything in it that is not part of vcpkg is deleted when there is an update. The script stops without changing anything if the folder is not a clone of Microsoft's vcpkg repository, is on another branch, or contains changes of your own. |
| `-SourceDir <path>` | `%USERPROFILE%\source\repos\eduVPN` | The eduVPN source code. |
| `-SourceCommit <hash>` | none | Move the source code to this commit. |

The script cannot update everything. Some tools are pinned inside the eduVPN source code, such as
`nuget.exe`, the LLVM compiler and the NuGet packages. Only a newer version of the source code
updates those. Also check once a year whether your Windows version is still supported.

### Updating the eduVPN source code

The source code is not updated automatically, so that you can look at the changes first. In the
source folder:

```bat
git log -p --submodule=log HEAD..origin/master
```

This shows only the titles of the changes in submodules; review those in the submodule itself. Then
run the update script with `-SourceCommit` and the full hash of the commit you reviewed. If you used
`nmake register`, run `nmake unregister` before that.

For new installations, update `$SourceCommit` at the top of the setup script.

### vcpkg and OpenSSL

**Why `master` and not the latest official release:** on 29 December 2026, `master` had OpenSSL 3.5.10,
which is supported until April 2030. The latest release, 2026.10.16, still builds OpenSSL 3.6.5, the
last version of a branch that is no longer supported.

## Differences from the eduVPN documentation

- **.NET Framework 4.8 and 4.8.1 targeting packs** are added, because the C# projects target them.
- **Python** is the latest stable version from python.org. The documentation selects the Python in Visual
  Studio, but that is version 3.9, which is no longer supported, and it is not on the `PATH`. A new
  3.x version is installed next to an older one, which you can remove in Windows Settings.
- **The source code** is pinned instead of the latest version.
- **vcpkg** goes in your user folder instead of `C:\ProgramData`, where other users of the computer
  could create the folder first.
- **Visual Studio's own vcpkg** is not selected, because it can take precedence over `VCPKG_ROOT`.

## Building eduVPN

Open a new *x64 Native Tools Command Prompt* for Visual Studio 2026:

```bat
cd /d "%USERPROFILE%\source\repos\eduVPN"
nmake builddeps
nmake setup
```

The MSI packages and EXE installers end up in `bin\Setup`.

None of this needs administrator rights.

### Testing and debugging

The eduVPN documentation uses `nmake register`, which must run as administrator. Avoid it on a computer
you use for other things:

- It runs the build itself as administrator.
- It installs services that start with Windows and run from the source folder. Any program in your
  account can replace those files, and so get full control of the computer.

Safer ways:

- **To test:** build with `nmake setup` as a normal user and install the MSI from `bin\Setup`. Its
  installation still needs administrator rights, but the build does not, and the services run
  from `Program Files`.
- **To debug with `nmake register`:** do it in a virtual machine without personal data or signing
  keys, and take a snapshot first. Run `nmake builddeps` as a normal user beforehand, so that less
  runs as administrator. Afterwards, run `nmake unregister` or go back to the snapshot.

## Not included

Code signing, a Minisign key and VirusTotal submission are not set up. The eduVPN documentation
describes how to do that.

**Creating a Minisign key:** use `minisign -G -E`, not `minisign -G` as the eduVPN documentation says.
Since version 2, `-G` alone creates a new type of key in `minisign2.key`. The eduVPN build looks for
`minisign.key`, and older versions of Minisign cannot verify the new signatures.

## Troubleshooting

- **Visual Studio setup fails or components are missing:** look at the `dd_*.log` files in the
  folder that the administrator window mentions.
- **CMake cannot find Visual Studio 17 2022:** the script installs only Visual Studio 2026, as the
  eduVPN documentation says, but the CMake presets in the OpenVPN submodule name the
  `Visual Studio 17 2022` generator. To install the 2022 Build Tools as well, change
  `$needs2022 = $false` in the script to `$needs2022 = (Test-NeedsVS2022)` and run it again.
- **The build uses the wrong vcpkg:** remove *vcpkg package manager* in the Visual Studio Installer.
- **`go`, `git`, `python`, `minisign` or `VCPKG_ROOT` is not found:** open a new command prompt, so that it picks up the
  changed environment.
