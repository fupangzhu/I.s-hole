param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.txt'),
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

$instanceName = if ($Preview) { 'GlassBoardWinPreview' } else { 'GlassBoardWin' }
$showSignal = New-Object System.Threading.EventWaitHandle(
    $false, [System.Threading.EventResetMode]::AutoReset, "Local\${instanceName}Show"
)
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\${instanceName}TraySingleton", [ref]$createdNew)
if (-not $createdNew) {
    [void]$showSignal.Set()
    $showSignal.Dispose()
    $mutex.Dispose()
    exit 0
}

try {
    . (Join-Path $PSScriptRoot 'Connection.ps1')
    $webView = Join-Path $PSScriptRoot 'WebView2'
    $core = Join-Path $webView 'Microsoft.Web.WebView2.Core.dll'
    $winForms = Join-Path $webView 'Microsoft.Web.WebView2.WinForms.dll'
    $backdrop = Join-Path $PSScriptRoot 'GlassBoardBackdrop.dll'
    $windowsBase = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'WPF\WindowsBase.dll'
    [void][Reflection.Assembly]::LoadFrom($core)
    [void][Reflection.Assembly]::LoadFrom($winForms)
    [void][Reflection.Assembly]::LoadFrom($backdrop)
    Add-Type -Path (Join-Path $PSScriptRoot 'GlassBoardHost.cs') -ReferencedAssemblies @(
        'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.dll',
        $windowsBase, $core, $winForms, $backdrop
    )
    [GlassBoardWinHost]::EnableDpiAwareness()
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $configure = $null
    $hostCommand = $null
    $roleProvider = $null
    if ($Preview) {
        $boardUri = [Uri]'https://ishole-preview.test/?key=preview'
    } else {
        try {
            $connection = Read-BoardConnection $ConfigPath
            $boardUri = switch ($connection.mode) {
                'host' { Start-BoardServer }
                'client' { ConvertTo-BoardUri $connection.address }
            }
        } catch {
            Write-Warning $_.Exception.Message
        }
        if (-not $boardUri) { $boardUri = Open-BoardConnection $null }
        if (-not $boardUri) { return }
        $configure = [Func[Windows.Forms.IWin32Window, Uri]]{ param($owner) Open-BoardConnection $owner }
        $hostCommand = [Func[string, string, string, Windows.Forms.IWin32Window, Uri]]{
            param($action, $arg1, $arg2, $owner)
            Invoke-BoardHostCommand $action $arg1 $arg2 $owner
        }
        $roleProvider = [Func[string]]{ Get-BoardRole }
    }
    $css = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'GlassBoard.css'))
    $script = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'GlassBoard.js'))
    $launcherIcon = Join-Path $PSScriptRoot 'IsHole.ico'
    $previewPage = $null
    if ($Preview) {
        $previewPage = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\index.html'))
        $script += "`n" + [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Preview.js'))
    }
    $ctx = [GlassBoardWinHost]::new($boardUri, $css, $script, $showSignal, $launcherIcon, $previewPage, $configure, $hostCommand, $roleProvider)
    [System.Windows.Forms.Application]::Run($ctx)
} finally {
    if (Get-Command Stop-BoardServer -ErrorAction SilentlyContinue) { Stop-BoardServer }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
    $showSignal.Dispose()
}
