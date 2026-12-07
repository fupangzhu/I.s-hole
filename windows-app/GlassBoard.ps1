param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.txt')
)

& (Join-Path $PSScriptRoot 'IsHole.ps1') -ConfigPath $ConfigPath
