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
| `-SourceDir <path>` | `%USERPROFILE%\source\repos\eduVPN` | Where to clone the eduVPN source code. An existing clone stays at its own version. |
| `-SkipSource` | off | Do not clone the eduVPN source code. |
| `-SkipVS2022` | off | Never install the Visual Studio 2022 Build Tools. |

## What it installs

| Component | Notes |
| --- | --- |
| .NET Framework 3.5 | Needed by WiX. A Windows feature up to 25H2, a separate installer from 26H1. |
| Visual Studio 2026 Community | .NET and C++ desktop workloads, x64/x86 and ARM64 tools, Spectre-mitigated libraries, Windows 11 SDK, CMake and Python 3. Git too, if it is not installed yet. |
| Go | Latest stable release. |
| WiX Toolset 3.14.1 | WiX 4 and later do not work with eduVPN. |
| vcpkg | Latest version of its `master` branch. Also sets `VCPKG_ROOT` and the MSBuild integration for your account. |
| eduVPN source code | A pinned commit, including submodules. |
| Visual Studio 2022 Build Tools | Needed by OpenVPN, see below. |

## Security

- **Only the installers run as administrator.** vcpkg, Git and the source code are handled with
  your normal rights, in your own user folder. The script refuses to start as administrator, so
  accounts that are always elevated, such as the built-in Administrator, cannot use it.
- **Every installer is checked before it runs as administrator:**

  | Download | Check |
  | --- | --- |
  | Visual Studio, .NET Framework 3.5 | Microsoft signature |
  | Go | Google signature, and the hash from go.dev |
  | WiX | Hash fixed in the script |

- **Installers cannot be swapped after the check.** They are downloaded to, and unpacked in, a
  folder that only administrators can change.
- **The eduVPN source code is pinned** to one commit, which also fixes the commit of each submodule.
  Later changes on Codeberg do not reach your build until you choose them.

What this does not protect against:

- **vcpkg is not pinned or checked.** The script takes the newest state of the `master` branch from GitHub
  over HTTPS and runs vcpkg's own `bootstrap-vcpkg.bat`, which does not verify the `vcpkg.exe` it
  downloads. This happens without administrator rights, but vcpkg does build libraries that end up
  in eduVPN.
- **Pinning is not a review.** It keeps the source code from changing, but does not show that it is safe.
- **Malware that already runs in your account.** If that account is an administrator, Windows does
  not treat the UAC prompt as a hard security boundary. For stronger separation, build with a
  standard account and enter a separate administrator's password at the prompt.

### Updating the eduVPN source code

Look at what changed before you use it. In the source folder, without administrator rights:

```bat
git fetch origin
git log -p --submodule=log HEAD..origin/master
git checkout --detach <commit you reviewed>
git submodule update --init --recursive
```

This shows only the titles of the changes in submodules; review those in the submodule itself.
Then run `nmake clean cleandeps builddeps`. To change the version for new
installations, update `$SourceCommit` at the top of the script.

### Updating vcpkg

vcpkg decides which versions of OpenSSL and other libraries are built, so do not let it get old,
especially for releases. The script does not update an existing vcpkg folder. To do that, run this
in a normal command prompt:

```bat
cd /d "%VCPKG_ROOT%"
git clean -fdx
git pull
bootstrap-vcpkg.bat -disableMetrics
```

These are the steps from the eduVPN documentation. `git clean -fdx` deletes everything in the vcpkg
folder that is not part of vcpkg itself. Then rebuild the dependencies with
`nmake cleandeps builddeps` in the eduVPN source folder.

**Why `master` and not the latest official release:** on 29 December 2026, `master` had OpenSSL 3.5.10,
which is supported until April 2030. The latest release, 2026.10.16, still builds OpenSSL 3.6.5, the
last version of a branch that is no longer supported. If `git pull` says that you are not on a branch,
run `git switch master` first.

## Differences from the eduVPN documentation

- **Visual Studio 2022 Build Tools.** The documentation only lists Visual Studio 2026, but the
  CMake presets in the OpenVPN submodule use the `Visual Studio 17 2022` generator. The script
  installs the 2022 tools too, unless an existing clone in `-SourceDir` no longer needs them.
- **.NET Framework 4.8 and 4.8.1 targeting packs** are added, because the C# projects target them.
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

Code signing, Minisign and VirusTotal submission are not set up. The eduVPN documentation
describes how to do that.

## Troubleshooting

- **Visual Studio setup fails or components are missing:** look at the `dd_*.log` files in the
  folder that the administrator window mentions.
- **CMake cannot find Visual Studio 17 2022:** run the script again without `-SkipVS2022`.
- **The build uses the wrong vcpkg:** remove *vcpkg package manager* in the Visual Studio Installer.
- **`go`, `git` or `VCPKG_ROOT` is not found:** open a new command prompt, so that it picks up the
  changed environment.
