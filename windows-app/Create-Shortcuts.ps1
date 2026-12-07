$ErrorActionPreference = 'Stop'

$name = 'I' + [char]0x2019 + 's hole'
$launcher = Join-Path $PSScriptRoot 'IsHole.vbs'
$icon = Join-Path $PSScriptRoot 'IsHole.ico'
$wscript = Join-Path ([Environment]::SystemDirectory) 'wscript.exe'
$desktop = [Environment]::GetFolderPath('DesktopDirectory')
$programs = [Environment]::GetFolderPath('Programs')
$shell = New-Object -ComObject WScript.Shell

foreach ($folder in @($desktop, $programs)) {
    $path = Join-Path $folder "$name.lnk"
    $shortcut = $shell.CreateShortcut($path)
    $shortcut.TargetPath = $wscript
    $shortcut.Arguments = '//nologo "' + $launcher + '"'
    $shortcut.WorkingDirectory = $PSScriptRoot
    $shortcut.IconLocation = "$icon,0"
    $shortcut.Description = $name
    if ($folder -eq $desktop) {
        $shortcut.Hotkey = 'CTRL+ALT+G'
    }
    $shortcut.Save()
}
