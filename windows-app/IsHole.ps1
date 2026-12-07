param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.txt'),
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

if ($Preview) {
    $targetUrl = 'https://ishole-preview.test/?key=preview'
} else {
    $targetUrl = Get-Content -LiteralPath $ConfigPath -Encoding UTF8 |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_.StartsWith('URL=') } |
        ForEach-Object { $_.Substring(4).Trim() } |
        Select-Object -Last 1
}

$boardUri = $null
if (-not [Uri]::TryCreate($targetUrl, [UriKind]::Absolute, [ref]$boardUri) -or
    $boardUri.Scheme -notin 'http', 'https') {
    throw 'config.txt needs a valid HTTP or HTTPS URL= entry.'
}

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
    $css = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'GlassBoard.css'))
    $script = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'GlassBoard.js'))
    $launcherIcon = Join-Path $PSScriptRoot 'IsHole.ico'
    $previewPage = $null
    if ($Preview) {
        $previewPage = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\index.html'))
        $script += "`n" + [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Preview.js'))
    }
    $ctx = New-Object GlassBoardWinHost($boardUri, $css, $script, $showSignal, $launcherIcon, $previewPage)
    [System.Windows.Forms.Application]::Run($ctx)
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
    $showSignal.Dispose()
}
