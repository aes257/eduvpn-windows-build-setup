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
- An administrator password or account for the UAC prompt. The account you build with does not
  have to be an administrator itself.
- An internet connection and plenty of free disk space: two Visual Studio versions may be installed.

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
| `-SourceDir <path>` | `%USERPROFILE%\source\repos\eduVPN` | Where to clone the eduVPN source code. An existing clone is left unchanged. |
| `-SkipSource` | off | Do not clone the eduVPN source code. |
| `-SkipVS2022` | off | Never install the Visual Studio 2022 Build Tools. |
| `-AllowElevated` | off | Run everything as administrator. Only for accounts that are always elevated, such as the built-in Administrator. |

## What it installs

| Component | Notes |
| --- | --- |
| .NET Framework 3.5 | Needed by WiX. A Windows feature up to 25H2, a separate installer from 26H1. |
| Visual Studio 2026 Community | .NET and C++ desktop workloads, x64/x86 and ARM64 tools, Spectre-mitigated libraries, Windows 11 SDK, CMake and Python 3. Git too, if it is not installed yet. |
| Go | Latest stable release. |
| WiX Toolset 3.14.1 | WiX 4 and later do not work with eduVPN. |
| vcpkg | A pinned version. Also sets `VCPKG_ROOT` and the MSBuild integration for your account. |
| eduVPN source code | Including submodules. |
| Visual Studio 2022 Build Tools | Only if OpenVPN needs them, see below. |

## Security

- **Only the installers run as administrator.** vcpkg, Git and the source code are handled with
  your normal rights, in your own user folder.
- **Every downloaded program is checked before it runs:**

  | Download | Check |
  | --- | --- |
  | Visual Studio, .NET Framework 3.5 | Microsoft signature |
  | Go | Google signature, and the hash from go.dev |
  | WiX | Hash fixed in the script |
  | `vcpkg.exe` | Microsoft signature, and a hash fixed in the script |

- **Installers cannot be swapped after the check.** They are downloaded to, and unpacked in, a
  folder that only administrators can change.
- **vcpkg is pinned** to one commit. An existing vcpkg folder is not updated.

What this does not protect against: malware that already runs in your account. If that account is
an administrator, Windows does not treat the UAC prompt as a hard security boundary. For stronger
separation, build with a standard account and enter a separate administrator's password at the
prompt. The eduVPN source code is the latest version from Codeberg and is not pinned.

### Updating vcpkg

vcpkg decides which versions of OpenSSL and other libraries are built, so do not let it get old,
especially for releases. To update an installation, run this in the vcpkg folder:

```bat
git fetch
git checkout <newer release tag or commit>
bootstrap-vcpkg.bat -disableMetrics
```

Note that `bootstrap-vcpkg.bat` does not check its download. To change the version for new
installations, update `$VcpkgCommit`, `$VcpkgToolUrl` and
`$VcpkgToolSha256` together at the top of the script.

## Differences from the eduVPN documentation

- **Visual Studio 2022 Build Tools.** The documentation only lists Visual Studio 2026, but the
  CMake presets in the OpenVPN submodule use the `Visual Studio 17 2022` generator. The script
  reads those presets and installs the 2022 tools only if they are needed, or if it cannot check.
- **.NET Framework 4.8 and 4.8.1 targeting packs** are added, because the C# projects target them.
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

To debug the clients, run `nmake register` from the same prompt started as administrator. See the
eduVPN documentation for the details.

## Not included

Code signing, Minisign and VirusTotal submission are not set up. The eduVPN documentation
describes how to do that.

## Troubleshooting

- **Visual Studio setup fails or components are missing:** look at the `dd_*.log` files in the
  folder that the administrator window mentions.
- **CMake cannot find Visual Studio 17 2022:** run the script again without `-SkipVS2022`.
- **The build uses the wrong vcpkg:** remove *vcpkg package manager* in the Visual Studio Installer.
- **`go`, `git` or `VCPKG_ROOT` is not found:** open a new command prompt, so that it picks up the
  changed environment.
