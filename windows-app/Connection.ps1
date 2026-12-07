$connectionFile = Join-Path $PSScriptRoot '..\data\windows-connection.json'
$localBoard = 'http://127.0.0.1:8765/'
$ownedServer = $null

function ConvertTo-BoardUri([string]$Address) {
    $address = $Address.Trim()
    if ($address -and $address -notmatch '^[a-z][a-z0-9+.-]*://') {
        if ($address -match '^(?:\[[^\]]+\]|[^:/?#]+)(?:[/?#]|$)') {
            $address = $address.Insert($Matches[0].TrimEnd('/', '?', '#').Length, ':8765')
        }
        $address = 'http://' + $address
    }
    $uri = $null
    if ([Uri]::TryCreate($address, [UriKind]::Absolute, [ref]$uri) -and
        $uri.Scheme -in 'http', 'https' -and $uri.Host -and -not $uri.UserInfo) {
        $uri
    }
}

function Get-BoardHealth([string]$Address) {
    try {
        $health = Invoke-RestMethod -Uri ([Uri]::new([Uri]$Address, '/health')) -TimeoutSec 1 -MaximumRedirection 0
        if ($health.ok -and $health.service -eq 'lan-paste-board') { $health }
    } catch {
        return $null
    }
}

function Stop-BoardServer {
    if ($script:ownedServer -and -not $script:ownedServer.HasExited) {
        $script:ownedServer.Kill()
        $script:ownedServer.WaitForExit()
    }
    $script:ownedServer = $null
}

function Start-BoardServer {
    if (-not (Get-BoardHealth $script:localBoard)) {
        $python = Get-Command pythonw.exe -CommandType Application -ErrorAction SilentlyContinue
        $prefix = ''
        if (-not $python) {
            $python = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue
            $prefix = '-3 '
        }
        if (-not $python) { throw '请先安装 Python 3，再将本机设为主机。' }
        $server = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\server.py')).Path
        $previousBind = $env:PASTE_BOARD_HOST
        $previousPort = $env:PASTE_BOARD_PORT
        $previousKey = $env:PASTE_BOARD_PASSCODE
        try {
            $env:PASTE_BOARD_HOST = '0.0.0.0'
            $env:PASTE_BOARD_PORT = '8765'
            $env:PASTE_BOARD_PASSCODE = $null
            $script:ownedServer = Start-Process -FilePath $python.Source -ArgumentList ($prefix + '"' + $server + '"') `
                -WorkingDirectory (Split-Path -Parent $server) -WindowStyle Hidden -PassThru
        } finally {
            $env:PASTE_BOARD_HOST = $previousBind
            $env:PASTE_BOARD_PORT = $previousPort
            $env:PASTE_BOARD_PASSCODE = $previousKey
        }
        for ($attempt = 0; $attempt -lt 20 -and -not $script:ownedServer.HasExited; $attempt++) {
            Start-Sleep -Milliseconds 250
            if (Get-BoardHealth $script:localBoard) { break }
        }
    }
    $health = Get-BoardHealth $script:localBoard
    if (-not $health) { throw '主机启动失败。请检查 8765 端口是否被占用。' }
    if ($health.bind_host -ne '0.0.0.0') {
        throw '8765 端口上已有一个仅本机可访问的服务。请退出旧服务后重试。'
    }
    $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\data\config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $key = [Uri]::EscapeDataString($config.passcode)
    [Uri]($script:localBoard + '?key=' + $key)
}

function Read-BoardConnection([string]$LegacyConfigPath) {
    if (Test-Path -LiteralPath $script:connectionFile) {
        return Get-Content -LiteralPath $script:connectionFile -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    if (Test-Path -LiteralPath $LegacyConfigPath) {
        $entry = Get-Content -LiteralPath $LegacyConfigPath -Encoding UTF8 |
            ForEach-Object { $_.Trim() } | Where-Object { $_.StartsWith('URL=') } | Select-Object -Last 1
        if ($entry) { return @{ mode = 'client'; address = $entry.Substring(4).Trim() } }
    }
}

function Save-BoardConnection($Connection) {
    $parent = Split-Path -Parent $script:connectionFile
    [void](New-Item -ItemType Directory -Path $parent -Force)
    $temporary = $script:connectionFile + '.tmp'
    $Connection | ConvertTo-Json | Set-Content -LiteralPath $temporary -Encoding UTF8
    if ([IO.File]::Exists($script:connectionFile)) {
        [IO.File]::Replace($temporary, $script:connectionFile, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($temporary, $script:connectionFile)
    }
}

function Open-BoardConnection([Windows.Forms.IWin32Window]$Owner) {
    $form = New-Object Windows.Forms.Form
    $form.Text = "I’s hole · 连接设置"
    $form.Font = [Drawing.Font]::new('Microsoft YaHei UI', 10)
    $form.ClientSize = [Drawing.Size]::new(435, 231)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.StartPosition = if ($Owner) { 'CenterParent' } else { 'CenterScreen' }
    $hostChoice = New-Object Windows.Forms.RadioButton
    $hostChoice.Text = '作为主机'
    $hostChoice.SetBounds(20, 18, 386, 24)
    $clientChoice = New-Object Windows.Forms.RadioButton
    $clientChoice.Text = '连接主机'
    $clientChoice.SetBounds(20, 75, 386, 24)
    $help = New-Object Windows.Forms.Label
    $help.Text = '在本机保存共享内容，并生成连接地址。'
    $help.SetBounds(41, 45, 373, 23)
    $addressLabel = New-Object Windows.Forms.Label
    $addressLabel.Text = '主机地址（可直接粘贴主机分享的完整链接）'
    $addressLabel.SetBounds(41, 104, 373, 24)
    $address = New-Object Windows.Forms.TextBox
    $address.SetBounds(41, 130, 373, 28)
    if ($script:connection.mode -eq 'client') { $address.Text = $script:connection.address }
    $buttons = New-Object Windows.Forms.FlowLayoutPanel
    $buttons.SetBounds(18, 177, 399, 37)
    $buttons.FlowDirection = 'RightToLeft'
    $save = New-Object Windows.Forms.Button
    $save.Text = '继续'
    $save.Size = [Drawing.Size]::new(88, 30)
    $save.DialogResult = 'OK'
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Size = $save.Size
    $cancel.DialogResult = 'Cancel'
    $buttons.Controls.AddRange(@($save, $cancel))
    $form.Controls.AddRange(@($hostChoice, $clientChoice, $help, $addressLabel, $address, $buttons))
    $form.AcceptButton = $save
    $form.CancelButton = $cancel
    $clientChoice.Checked = $script:connection.mode -eq 'client'
    $hostChoice.Checked = -not $clientChoice.Checked
    $address.Enabled = $clientChoice.Checked
    $clientChoice.Add_CheckedChanged({ $address.Enabled = $clientChoice.Checked })

    try {
        while ($form.ShowDialog($Owner) -eq 'OK') {
            try {
                if ($hostChoice.Checked) {
                    $target = Start-BoardServer
                    $selected = @{ mode = 'host' }
                } else {
                    $target = ConvertTo-BoardUri $address.Text
                    if (-not $target) { throw '请输入有效的主机地址，例如 192.168.1.20:8765。' }
                    $selected = @{ mode = 'client'; address = $target.AbsoluteUri }
                }
                Save-BoardConnection $selected
                $script:connection = $selected
                if ($selected.mode -eq 'client') { Stop-BoardServer }
                return $target
            } catch {
                if ($script:connection.mode -ne 'host') { Stop-BoardServer }
                [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, "I’s hole", 'OK', 'Warning')
            }
        }
    } finally {
        $form.Dispose()
    }
}
