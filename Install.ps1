#Requires -Version 5.1
<#
.SYNOPSIS
  Build and install InnTRACE into a local prefix.

.DESCRIPTION
  This is the developer/local installer.  For a managed Linux deployment with
  SysV init or systemd, use bin/deploy.sh instead.

  The InnTRACE collector itself needs Linux, /dev/shm mounted as tmpfs,
  Ruby 3.1+, and the SQLite CLI.  On Windows this script installs the source
  tree and the portable native pieces so they can be inspected or built with a
  POSIX toolchain; it does not make the collector service runnable on Windows.

.PARAMETER Prefix
  Install prefix.  Defaults to %LOCALAPPDATA%\InnTRACE.

.PARAMETER BuildDir
  CMake build directory.  Defaults to .\build.

.PARAMETER NoBrowser
  Do not install third_party/browser.

.PARAMETER BuildBrowser
  Build Lightpanda before installing it.  This is supported under Linux or
  WSL only; it needs Zig, Rust, make, curl, and network access.

.PARAMETER Fuzzers
  Build the libFuzzer harnesses.  This needs Clang and libruby headers and is
  supported on Linux or macOS.

.PARAMETER NoApp
  Do not install the Ruby/Python application tree.

.PARAMETER NoTex82
  Do not build the bundled TeX82 report engine.

.PARAMETER Tex82
  Try to build TeX82 on Windows with a MinGW/MSYS2 toolchain.

.PARAMETER Venv
  Create share/inntrace/.venv and install bin/requirements-mcp.txt.

.EXAMPLE
  .\Install.ps1 -Prefix C:\InnTRACE

.EXAMPLE
  .\Install.ps1 -NoBrowser -NoTex82
#>
[CmdletBinding()]
param(
    [string]$Prefix = $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'InnTRACE' } else { Join-Path $HOME 'InnTRACE' }),
    [string]$BuildDir = (Join-Path $PSScriptRoot 'build'),
    [switch]$NoBrowser,
    [switch]$BuildBrowser,
    [switch]$Fuzzers,
    [switch]$NoApp,
    [switch]$NoTex82,
    [switch]$Tex82,
    [switch]$Venv,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$onWindows = ($env:OS -eq 'Windows_NT')

function ConvertTo-OnOff([bool]$Value) {
    if ($Value) { return 'ON' }
    return 'OFF'
}

function Resolve-FullPath([string]$Path) {
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

if ($Help) {
    Get-Help $PSCommandPath -Detailed
    return
}

if ($Venv -and $NoApp) {
    throw '-Venv needs the application tree; remove -NoApp.'
}
if ($BuildBrowser -and $NoBrowser) {
    throw '-BuildBrowser conflicts with -NoBrowser.'
}

$Prefix = Resolve-FullPath $Prefix
$BuildDir = Resolve-FullPath $BuildDir

$cmake = Get-Command cmake -ErrorAction SilentlyContinue
if (-not $cmake) {
    throw 'CMake 3.20 or later is required. Install CMake and add it to PATH.'
}
$cmakeVersion = ((& cmake --version | Select-Object -First 1) -replace '^cmake version\s+', '').Trim()
$parsedVersion = $null
if (-not [version]::TryParse($cmakeVersion, [ref]$parsedVersion)) {
    Write-Warning "Could not parse the CMake version; continuing with $cmakeVersion."
} elseif ($parsedVersion -lt [version]'3.20') {
    throw "CMake 3.20 or later is required (found $cmakeVersion)."
}

if (-not $NoApp -and -not (Get-Command ruby -ErrorAction SilentlyContinue)) {
    throw 'Ruby is required to install the application tree. Use -NoApp to omit it.'
}

$browserDir = Join-Path $PSScriptRoot 'third_party/browser'
if (-not $NoBrowser) {
    if (-not (Test-Path (Join-Path $browserDir 'README.md'))) {
        $git = Get-Command git -ErrorAction SilentlyContinue
        if (-not $git) {
            throw 'third_party/browser is missing. Clone it with git or pass -NoBrowser.'
        }
        Write-Host 'Initializing third_party/browser submodule'
        & git -C $PSScriptRoot submodule update --init --depth 1 third_party/browser
        if ($LASTEXITCODE -ne 0) {
            throw 'git submodule update failed for third_party/browser.'
        }
    }
}

if ($BuildBrowser) {
    if ($onWindows) {
        throw 'Building Lightpanda is supported under Linux or WSL. Run ./install.sh --build-browser there, or omit -BuildBrowser to install the source tree only.'
    }
    foreach ($command in @('cc', 'make', 'pkg-config', 'zig', 'curl', 'cargo')) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            throw "Building the browser needs $command."
        }
    }
    Write-Host 'Building Lightpanda (this downloads a V8 archive and may take several minutes)'
    & make -C $browserDir download-v8
    if ($LASTEXITCODE -ne 0) { throw 'Lightpanda V8 download failed.' }
    & make -C $browserDir build
    if ($LASTEXITCODE -ne 0) { throw 'Lightpanda build failed.' }
    $binary = Join-Path $browserDir 'zig-out/bin/lightpanda'
    if (-not (Test-Path $binary)) {
        throw 'The Lightpanda build did not produce zig-out/bin/lightpanda.'
    }
}

if ($Fuzzers) {
    if ($onWindows) {
        throw 'The libFuzzer harnesses require Clang and libruby. Build them under WSL/Linux with ./fuzz/build.sh or ./install.sh --fuzzers.'
    }
    if (-not (Get-Command clang -ErrorAction SilentlyContinue)) {
        throw '-Fuzzers needs clang with libFuzzer.'
    }
    if (-not $env:CC) { $env:CC = 'clang' }
}

$buildTex82 = -not $NoTex82
if ($buildTex82 -and $onWindows -and -not $Tex82) {
    Write-Warning 'TeX82.c uses POSIX headers; disabling the TeX82 build on Windows. Pass -Tex82 to try with MinGW/MSYS2.'
    $buildTex82 = $false
}

$arguments = @(
    '-S', $PSScriptRoot,
    '-B', $BuildDir,
    '-DCMAKE_BUILD_TYPE=Release',
    "-DCMAKE_INSTALL_PREFIX=$Prefix",
    "-DINNTRACE_BUILD_TEX82=$(ConvertTo-OnOff $buildTex82)",
    "-DINNTRACE_BUILD_FUZZERS=$(ConvertTo-OnOff ([bool]$Fuzzers))",
    "-DINNTRACE_INSTALL_APPLICATION=$(ConvertTo-OnOff (-not $NoApp))",
    "-DINNTRACE_INSTALL_BROWSER=$(ConvertTo-OnOff (-not $NoBrowser))"
)

& cmake @arguments
if ($LASTEXITCODE -ne 0) { throw 'CMake configure failed.' }

& cmake --build $BuildDir --config Release --parallel
if ($LASTEXITCODE -ne 0) { throw 'CMake build failed.' }

& cmake --install $BuildDir --config Release
if ($LASTEXITCODE -ne 0) { throw 'CMake install failed.' }

$appRoot = Join-Path $Prefix 'share/inntrace'
if ($Venv) {
    $python = Get-Command python -ErrorAction SilentlyContinue
    if (-not $python) {
        $python = Get-Command python3 -ErrorAction SilentlyContinue
    }
    if (-not $python) {
        throw '-Venv needs python with the venv module.'
    }
    $venv = Join-Path $appRoot '.venv'
    Write-Host "Creating $venv"
    & $python.Source -m venv $venv
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the Python virtual environment.' }
    $venvPython = if ($onWindows) {
        Join-Path $venv 'Scripts/python.exe'
    } else {
        Join-Path $venv 'bin/python'
    }
    & $venvPython -m pip --disable-pip-version-check install --quiet -r (Join-Path $appRoot 'bin/requirements-mcp.txt')
    if ($LASTEXITCODE -ne 0) { throw 'Could not install bin/requirements-mcp.txt.' }
}

Write-Host ''
Write-Host "InnTRACE installed under $Prefix"
if (-not $NoApp) {
    Write-Host "  application:  $appRoot"
    if ($buildTex82) {
        $tex = if ($onWindows) { Join-Path $appRoot 'bin/tex82.exe' } else { Join-Path $appRoot 'bin/tex82' }
        Write-Host "  tex82:        $tex"
    }
    if ($Venv) {
        Write-Host "  Python venv:  $(Join-Path $appRoot '.venv')"
    }
}
if (-not $NoBrowser) {
    Write-Host "  browser:      $(Join-Path $appRoot 'third_party/browser')"
    $lightpanda = Join-Path $appRoot 'third_party/browser/zig-out/bin/lightpanda'
    if (Test-Path $lightpanda) {
        Write-Host "  lightpanda:   $lightpanda"
    } else {
        Write-Host '  lightpanda:   not built (build third_party/browser with Zig and Rust)'
    }
}
Write-Host ''
Write-Warning 'The collector requires Linux with /dev/shm mounted as tmpfs. For a managed deployment, use bin/deploy.sh; see docs/deployment.md.'
