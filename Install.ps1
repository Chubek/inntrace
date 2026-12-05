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

.PARAMETER Gui
  Install the native Glimmer DSL for LibUI desktop GUI gems from
  third_party/LibUI (tag v0.1.2). This does not add Electron, Qt, or a web view.
  The collector service still requires Linux.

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
    [switch]$Gui,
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

function Install-GuiDependencies([string]$LibuiDir, [bool]$OnWindows) {
    $guiOk = $false
    $guiTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("inntrace-gui-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $guiTmp -Force | Out-Null
    try {
        $vendorDir = Join-Path $LibuiDir 'vendor'
        New-Item -ItemType Directory -Path $vendorDir -Force | Out-Null
        $expected = if ($OnWindows) { 'libui.dll' } elseif ($IsMacOS) { 'libui.dylib' } else { 'libui.so' }

        if (-not (Test-Path (Join-Path $vendorDir $expected))) {
            Write-Host 'Provisioning the pinned LibUI 0.1.2 native library'
            $gemPath = (& ruby -e 'spec = Gem::Specification.find_by_name("libui", "0.1.2"); print spec.full_gem_path' 2>$null | Select-Object -First 1)
            if ($LASTEXITCODE -eq 0 -and $gemPath -and (Test-Path (Join-Path $gemPath "vendor/$expected"))) {
                Copy-Item (Join-Path $gemPath "vendor/$expected") (Join-Path $vendorDir $expected) -Force
            }
        }

        if (-not (Test-Path (Join-Path $vendorDir $expected))) {
            Write-Warning 'Downloading the libui 0.1.2 gem to seed the native library.'
            Push-Location $guiTmp
            try {
                & gem fetch libui -v 0.1.2 | Out-Null
                $fetchOk = $LASTEXITCODE -eq 0
                if ($fetchOk) {
                    & gem unpack libui-0.1.2.gem | Out-Null
                    $fetchOk = $LASTEXITCODE -eq 0
                }
                if ($fetchOk) {
                    foreach ($name in @('libui.so', 'libui.dylib', 'libui.dll')) {
                        $source = Join-Path $guiTmp "libui-0.1.2/vendor/$name"
                        $target = Join-Path $vendorDir $name
                        if ((Test-Path $source) -and -not (Test-Path $target)) {
                            Copy-Item $source $target -Force
                        }
                    }
                }
            } finally {
                Pop-Location
            }
        }

        $built = $false
        if (Test-Path (Join-Path $vendorDir $expected)) {
            Write-Host 'Building LibUI from third_party/LibUI'
            $gemFile = Join-Path $guiTmp 'libui-0.1.2.gem'
            Push-Location $LibuiDir
            try {
                & gem build libui.gemspec --output $gemFile | Out-Null
                $built = ($LASTEXITCODE -eq 0) -and (Test-Path $gemFile)
            } finally {
                Pop-Location
            }
            if ($built) {
                & gem install --local $gemFile --user-install --no-document
                if ($LASTEXITCODE -ne 0) {
                    Write-Warning 'Local LibUI gem install failed; trying RubyGems libui 0.1.2.'
                    & gem install --user-install --no-document libui -v 0.1.2 | Out-Null
                }
            }
        }
        if (-not $built) {
            Write-Warning 'Local LibUI native library unavailable; installing RubyGems libui 0.1.2.'
            & gem install --user-install --no-document libui -v 0.1.2 | Out-Null
        }

        & gem install --user-install --no-document glimmer-dsl-libui -v '0.13.1' | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Pinned glimmer-dsl-libui 0.13.1 unavailable; installing the current release.'
            & gem install --user-install --no-document glimmer-dsl-libui | Out-Null
        }
        & gem list -i csv | Out-Null
        if ($LASTEXITCODE -ne 0) {
            & gem install --user-install --no-document csv | Out-Null
        }

        & ruby -e 'require "libui"; require "glimmer-dsl-libui"' | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $guiOk = $true
            Write-Host 'GUI gems verified (libui and glimmer-dsl-libui load).'
        } else {
            Write-Warning 'GUI gems could not be verified. See docs/gui-install.md.'
        }
    } catch {
        Write-Warning "GUI dependency installation failed: $($_.Exception.Message)"
    } finally {
        Remove-Item -Recurse -Force $guiTmp -ErrorAction SilentlyContinue
    }
    return $guiOk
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
if ($Gui -and $NoApp) {
    throw '-Gui needs the application tree; remove -NoApp.'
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
if ($Gui) {
    if (-not (Get-Command gem -ErrorAction SilentlyContinue)) {
        throw '-Gui needs RubyGems (gem) on PATH.'
    }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw '-Gui needs git to initialize third_party/LibUI.'
    }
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

$libuiDir = Join-Path $PSScriptRoot 'third_party/LibUI'
$libuiVersionFile = Join-Path $libuiDir 'lib/libui/version.rb'
if ($Gui) {
    if (-not (Test-Path $libuiVersionFile)) {
        Write-Host 'Initializing third_party/LibUI submodule'
        & git -C $PSScriptRoot submodule update --init --depth 1 third_party/LibUI
        if ($LASTEXITCODE -ne 0) {
            throw 'git submodule update failed for third_party/LibUI.'
        }
    }
    if (-not (Test-Path $libuiVersionFile)) {
        throw 'third_party/LibUI is missing. Run: git submodule update --init third_party/LibUI'
    }
    $libuiVersion = $null
    if ((Get-Content -Raw $libuiVersionFile) -match "VERSION\s*=\s*['""]([^'""]+)['""]") {
        $libuiVersion = $Matches[1]
    }
    if ($libuiVersion -ne '0.1.2') {
        Write-Host "third_party/LibUI is $($libuiVersion); checking out tag v0.1.2"
        & git -C $libuiDir fetch --depth 1 origin refs/tags/v0.1.2:refs/tags/v0.1.2 2>$null
        & git -C $libuiDir checkout --detach v0.1.2
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not check out third_party/LibUI tag v0.1.2.'
        }
        if ((Get-Content -Raw $libuiVersionFile) -match "VERSION\s*=\s*['""]([^'""]+)['""]") {
            $libuiVersion = $Matches[1]
        }
    }
    if ($libuiVersion -ne '0.1.2') {
        throw "third_party/LibUI must be tag v0.1.2 for glimmer-dsl-libui (found $libuiVersion)."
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
    "-DINNTRACE_INSTALL_BROWSER=$(ConvertTo-OnOff (-not $NoBrowser))",
    "-DINNTRACE_INSTALL_GUI=$(ConvertTo-OnOff ([bool]$Gui))"
)

& cmake @arguments
if ($LASTEXITCODE -ne 0) { throw 'CMake configure failed.' }

& cmake --build $BuildDir --config Release --parallel
if ($LASTEXITCODE -ne 0) { throw 'CMake build failed.' }

& cmake --install $BuildDir --config Release
if ($LASTEXITCODE -ne 0) { throw 'CMake install failed.' }

$appRoot = Join-Path $Prefix 'share/inntrace'
if ($Gui) {
    $script:GuiInstallOk = Install-GuiDependencies $libuiDir $onWindows
}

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
    if ($Gui) {
        Write-Host '  GUI:          ruby inntrace.rb gui (Glimmer DSL for LibUI)'
        if ($script:GuiInstallOk) {
            Write-Host '  GUI gems:     installed for the invoking user'
        } else {
            Write-Host '  GUI gems:     NOT verified; see docs/gui-install.md'
        }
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
