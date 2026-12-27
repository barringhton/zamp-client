[CmdletBinding()]
param(
    [switch]$SkipLauncher,
    [string]$OutputDir,
    [switch]$Package
)
$ErrorActionPreference = 'Stop'
if ($Package -and $SkipLauncher) { throw 'A release requires both the launcher and the DLL.' }
$mp = Split-Path -Parent $PSScriptRoot
$game = Split-Path -Parent $mp
if (-not $OutputDir) { $OutputDir = $game }
$out = [IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)).FullName
$vcvars = 'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars32.bat'
if (-not (Test-Path -LiteralPath $vcvars)) {
    $locator = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $locator) {
        $vs = & $locator -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vs) { $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars32.bat' }
    }
}
if (-not (Test-Path -LiteralPath $vcvars)) { throw "vcvars32.bat not found at $vcvars" }
if (-not (Test-Path -LiteralPath "$game\lua51.dll")) { throw "Missing $game\lua51.dll" }

# Import the VS environment in this script's process. Pass paths directly to
# the tools so installations with non-ASCII names don't need an ANSI batch file.
$vars = & $env:ComSpec /d /c "call `"$vcvars`" >nul && set"
if ($LASTEXITCODE -ne 0) { throw 'Visual Studio environment setup failed' }
foreach ($line in $vars) {
    if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process') }
}

Push-Location -LiteralPath $PSScriptRoot
try {
    & cl.exe /nologo /O2 /MT /W3 compile_bc.c /Fe:compile_bc.exe
    if ($LASTEXITCODE -ne 0) { throw "Lua compiler build failed ($LASTEXITCODE)" }
    & .\compile_bc.exe "$game\lua51.dll" "$mp\game\moonloader" "$PSScriptRoot\zamp_blobs.h" "$mp\launcher\BootStub.cs"
    if ($LASTEXITCODE -ne 0) { throw "Lua build failed ($LASTEXITCODE)" }
    & rc.exe /nologo /fo zamp.res version.rc
    if ($LASTEXITCODE -ne 0) { throw "Version resource build failed ($LASTEXITCODE)" }
    & cl.exe /nologo /O2 /MT /LD /W3 zamp_dll.c "/Fe:$out\zamp.dll" /link zamp.res user32.lib winhttp.lib /IMPLIB:zamp.lib /OPT:REF /OPT:ICF
    if ($LASTEXITCODE -ne 0) { throw "DLL build failed ($LASTEXITCODE)" }
    & "$PSScriptRoot\verify_modules.ps1" -Dll "$out\zamp.dll"
    Get-Item -LiteralPath "$out\zamp.dll" | Select-Object Name, Length, LastWriteTime
} finally {
    Pop-Location
}

if (-not $SkipLauncher) {
    $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    & $csc /nologo /target:winexe "/win32icon:$mp\launcher\Zamp.ico" "/out:$out\zamp.exe" `
        /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:System.Management.dll `
        /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll `
        "$mp\launcher\ZampLauncher.cs" "$mp\launcher\GpuSelect.cs" "$mp\launcher\MapSwitch.cs" `
        "$mp\launcher\ScmPatch.cs" "$mp\launcher\NativeScript.cs" "$mp\launcher\BootStub.cs"
    if ($LASTEXITCODE -ne 0) { throw "Launcher build failed ($LASTEXITCODE)" }
    Get-Item -LiteralPath "$out\zamp.exe" | Select-Object Name, Length, LastWriteTime
}

if ($Package) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $base = $mp
    if (-not (Test-Path -LiteralPath "$base\data\script\main.scm")) { $base = "$mp\backup\release-inputs" }
    $files = [ordered]@{
        'zamp.dll' = "$out\zamp.dll"
        'zamp.exe' = "$out\zamp.exe"
        'data/peds.ide' = "$base\data\peds.ide"
        'data/script/main.scm' = "$base\data\script\main.scm"
    }
    [IO.Directory]::CreateDirectory("$mp\dist") | Out-Null
    $target = "$mp\dist\zamp-client.zip"
    $temp = "$target.$([guid]::NewGuid().ToString('N')).tmp"
    $zip = [IO.Compression.ZipFile]::Open($temp,[IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $files.GetEnumerator()) {
            $entry = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $file.Value, $file.Key, [IO.Compression.CompressionLevel]::Optimal)
            if ($entry.LastWriteTime.Year -eq 1980) { $entry.LastWriteTime = [DateTimeOffset]::Now }
        }
    } finally { $zip.Dispose() }
    Move-Item -LiteralPath $temp -Destination $target -Force
    Get-Item -LiteralPath $target | Select-Object Name, Length, LastWriteTime
}
