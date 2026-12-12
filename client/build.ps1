param([switch]$SkipLauncher)
$ErrorActionPreference = 'Stop'
$mp = Split-Path -Parent $PSScriptRoot
$game = Split-Path -Parent $mp
$vcvars = 'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars32.bat'
if (-not (Test-Path $vcvars)) { throw "vcvars32.bat not found at $vcvars" }

$cmd = @"
call "$vcvars" >nul
cd /d "$PSScriptRoot"
cl /nologo /O2 /MT /W3 compile_bc.c /Fe:compile_bc.exe || exit /b 1
compile_bc.exe "$game\lua51.dll" "$mp\game\moonloader" "$PSScriptRoot\zamp_blobs.h" "$mp\launcher\BootStub.cs" || exit /b 1
cl /nologo /O2 /MT /LD /W3 zamp_dll.c /Fe:"$game\zamp.dll" /link user32.lib /OPT:REF /OPT:ICF || exit /b 1
del /q compile_bc.obj zamp_dll.obj "$game\zamp.lib" "$game\zamp.exp" 2>nul
"@

$bat = Join-Path $env:TEMP 'zamp_build_dll.bat'
Set-Content $bat $cmd -Encoding ASCII
cmd.exe /c $bat
if ($LASTEXITCODE -ne 0) { throw "DLL build failed ($LASTEXITCODE)" }
Remove-Item $bat -Force -ErrorAction SilentlyContinue

if (-not $SkipLauncher) {
    $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    & $csc /nologo /target:winexe "/out:$game\zamp.exe" `
        /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:System.Management.dll `
        /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll `
        "$mp\launcher\ZampLauncher.cs" "$mp\launcher\GpuSelect.cs" "$mp\launcher\MapSwitch.cs" `
        "$mp\launcher\ScmPatch.cs" "$mp\launcher\BootStub.cs"
    if ($LASTEXITCODE -ne 0) { throw "Launcher build failed ($LASTEXITCODE)" }
}
Get-Item "$game\zamp.dll", "$game\zamp.exe" | Select-Object Name, Length, LastWriteTime