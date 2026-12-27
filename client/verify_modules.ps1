[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Dll,
    [string]$ModuleDir = "$PSScriptRoot\..\game\moonloader\zamp"
)
$ErrorActionPreference = 'Stop'

# The release DLL registers each embedded module by a NUL-terminated name.
# Check the linked file independently of the compiler and any cached headers.
$modules = @(Get-ChildItem -LiteralPath $ModuleDir -Filter '*.lua' -File)
if ($modules.Count -eq 0) { throw "No ZAMP modules in $ModuleDir" }
$image = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Dll).Path))
$missing = foreach ($module in $modules) {
    $name = 'zamp.' + $module.BaseName
    if ($image.IndexOf($name + [char]0, [StringComparison]::Ordinal) -lt 0) { $name }
}
if ($missing) {
    throw "Incomplete zamp.dll. Rebuild compile_bc.c and the client. Missing modules: $($missing -join ', ')"
}
Write-Host "Verified $($modules.Count) Lua modules in $Dll"
