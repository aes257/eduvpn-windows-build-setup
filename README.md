# eduVPN Windows build environment setup

A PowerShell script that prepares a clean Windows 11 machine for building the
[eduVPN client for Windows](https://codeberg.org/eduVPN/windows).

It automates the *Pre-requisites* section of the eduVPN
[development documentation](https://codeberg.org/eduVPN/windows/src/branch/master/doc/Development.md).
This is not an official eduVPN project.

> **Status:** the script passes a syntax check in PowerShell 7.7.1, and its helper functions
> were tested with stand-ins on macOS. It has not yet been run on Windows. Try it in a virtual
> machine first, and take a snapshot before you start.

## Requirements

- Windows 11, x64. Windows on ARM is not supported by the script.
- An administrator account, and that same account should do the building.
- An internet connection and plenty of free disk space: two Visual Studio versions may be installed.

## Usage

1. Download `setup-eduvpn-windows-build.ps1`.
2. Open Windows PowerShell with **Run as administrator**.
3. Go to the folder with the script and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\setup-eduvpn-windows-build.ps1
   ```

4. Restart Windows if the script asks for it.

The script ends with a list showing what is in place and what is missing. It can be run again
after a failure or a restart: finished steps are skipped, except that vcpkg is updated.

The Visual Studio installers run without asking questions, so running the script means you accept
the license terms of the software it installs.

### Options

| Option | Default | Purpose |
| --- | --- | --- |
| `-VcpkgDir <path>` | `C:\ProgramData\SDK\vcpkg` | Where to install vcpkg. The path must not contain spaces. |
| `-SourceDir <path>` | `%USERPROFILE%\source\repos\eduVPN` | Where to clone the eduVPN source code. An existing clone is left unchanged. |
| `-SkipSource` | off | Do not clone the eduVPN source code. |
| `-SkipVS2022` | off | Never install the Visual Studio 2022 Build Tools. |

## What it installs

| Component | Notes |
| --- | --- |
| .NET Framework 3.5 | Needed by WiX. A Windows feature up to 25H2, a separate installer from 26H1. |
| Visual Studio 2026 Community | .NET and C++ desktop workloads, x64/x86 and ARM64 tools, Spectre-mitigated libraries, Windows 11 SDK, CMake and Python 3. Git too, if it is not installed yet. |
| Go | Latest stable release. |
| WiX Toolset 3.14.1 | WiX 4 and later do not work with eduVPN. |
| vcpkg | Also sets `VCPKG_ROOT` for the whole machine and enables the MSBuild integration. |
| eduVPN source code | Including submodules. |
| Visual Studio 2022 Build Tools | Only if OpenVPN needs them, see below. |

Installers are checked before they run: Go and WiX by SHA-256 hash, Microsoft installers by their
digital signature.

### Differences from the eduVPN documentation

- **Visual Studio 2022 Build Tools.** The documentation only lists Visual Studio 2026, but the
  CMake presets in the OpenVPN submodule use the `Visual Studio 17 2022` generator. The script
  reads those presets and installs the 2022 tools only if they are needed. With `-SkipSource` and
  no existing clone it cannot check, so it installs them.
- **.NET Framework 4.8 and 4.8.1 targeting packs** are added, because the C# projects target them.
- **Visual Studio's own vcpkg** is not selected, because it can take precedence over `VCPKG_ROOT`.

## Building eduVPN

Open a new *x64 Native Tools Command Prompt* for Visual Studio 2026:

```bat
cd /d "%USERPROFILE%\source\repos\eduVPN"
nmake builddeps
nmake setup
```

The MSI packages and EXE installers end up in `bin\Setup`.

To debug the clients, run `nmake register` from the same prompt started as administrator. See the
eduVPN documentation for the details.

## Not included

Code signing, Minisign and VirusTotal submission are not set up. The eduVPN documentation
describes how to do that.

## Troubleshooting

- **Visual Studio setup fails or components are missing:** look at the `dd_*.log` files in `%TEMP%`.
- **CMake cannot find Visual Studio 17 2022:** run the script again without `-SkipVS2022`.
- **The build uses the wrong vcpkg:** remove *vcpkg package manager* in the Visual Studio Installer.
- **`go`, `git` or `VCPKG_ROOT` is not found:** open a new command prompt, so that it picks up the
  changed environment.
