﻿$connectionFile = Join-Path $PSScriptRoot '..\data\windows-connection.json'
$localBoard = 'http://127.0.0.1:8765/'
$discoveryPort = 8766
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

function Get-LocalPasscode {
    $cfgPath = Join-Path $PSScriptRoot '..\data\config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cfg.passcode) { return [string]$cfg.passcode }
        } catch {}
    }
    return ''
}

function Find-PythonHostCommand {
    $python = Get-Command pythonw.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($python) { return @{ Path = $python.Source; Prefix = '' } }
    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($python) { return @{ Path = $python.Source; Prefix = '' } }
    $python = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($python) { return @{ Path = $python.Source; Prefix = '-3 ' } }
    return $null
}

function Find-PythonCliCommand {
    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($python) { return @{ Path = $python.Source; Args = @() } }
    $python = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($python) { return @{ Path = $python.Source; Args = @('-3') } }
    return $null
}

function Stop-BoardServer {
    if ($script:ownedServer -and -not $script:ownedServer.HasExited) {
        try {
            $script:ownedServer.Kill()
            $script:ownedServer.WaitForExit(1500) | Out-Null
        } catch {}
    }
    $script:ownedServer = $null
    # Also gracefully stop externally started local server.py if listening on loopback
    if (Get-BoardHealth $script:localBoard) {
        $key = Get-LocalPasscode
        $headers = @{}
        if ($key) { $headers['X-Board-Key'] = $key }
        try {
            Invoke-RestMethod -Uri ([Uri]::new([Uri]$script:localBoard, '/api/shutdown')) -Method Post -Headers $headers -TimeoutSec 1 | Out-Null
        } catch {}
    }
}

function Start-BoardServer {
    if (-not (Get-BoardHealth $script:localBoard)) {
        $py = Find-PythonHostCommand
        if (-not $py) { throw '请先安装 Python 3，再将本机设为主机。' }
        $server = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\server.py')).Path
        $previousBind = $env:PASTE_BOARD_HOST
        $previousPort = $env:PASTE_BOARD_PORT
        $previousKey = $env:PASTE_BOARD_PASSCODE
        try {
            $env:PASTE_BOARD_HOST = '0.0.0.0'
            $env:PASTE_BOARD_PORT = '8765'
            $env:PASTE_BOARD_PASSCODE = $null
            $script:ownedServer = Start-Process -FilePath $py.Path -ArgumentList ($py.Prefix + '"' + $server + '"') `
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
    $key = [Uri]::EscapeDataString((Get-LocalPasscode))
    [Uri]($script:localBoard + '?key=' + $key)
}

function Find-LanBoardPeers {
    # Pure .NET UDP discovery so even Windows clients without Python can auto-discover LAN hosts
    $found = @{}
    $udp = $null
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.EnableBroadcast = $true
        $udp.Client.ReceiveTimeout = 250
        $probe = [System.Text.Encoding]::UTF8.GetBytes('{"service":"lan-paste-board","type":"discover"}')
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Broadcast, $script:discoveryPort)
        [void]$udp.Send($probe, $probe.Length, $ep)
        $deadline = [DateTime]::UtcNow.AddMilliseconds(800)
        while ([DateTime]::UtcNow -lt $deadline) {
            try {
                $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
                $bytes = $udp.Receive([ref]$remote)
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                $pkt = $text | ConvertFrom-Json
                if ($pkt.service -eq 'lan-paste-board' -and $pkt.type -eq 'beacon') {
                    $ip = if ($pkt.ip) { [string]$pkt.ip } else { $remote.Address.ToString() }
                    $port = if ($pkt.port) { [int]$pkt.port } else { 8765 }
                    $found["${ip}:${port}"] = [PSCustomObject]@{
                        host = [string]$pkt.host
                        platform = if ($pkt.platform) { [string]$pkt.platform } else { 'Host' }
                        ip = $ip
                        port = $port
                        url = "http://${ip}:${port}/"
                    }
                }
            } catch [System.Net.Sockets.SocketException] {
                break
            } catch {}
        }
    } catch {} finally {
        if ($udp) { $udp.Close() }
    }
    return @($found.Values | Sort-Object host, ip)
}

function Invoke-TakeoverHost([string]$SourceUrl, [string]$SourceKey) {
    $server = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\server.py')).Path
    $pyCli = Find-PythonCliCommand

    # 1. Sync messages & files from remote host if provided
    if ($SourceUrl -and $pyCli) {
        $srcUri = ConvertTo-BoardUri $SourceUrl
        if ($srcUri -and $srcUri.Host -notin '127.0.0.1', 'localhost') {
            $syncArgs = @()
            $syncArgs += $pyCli.Args
            $syncArgs += @($server, '--sync-from', $srcUri.AbsoluteUri)
            if ($SourceKey) { $syncArgs += @('--key', $SourceKey) }
            try {
                & $pyCli.Path @syncArgs 2>$null | Out-Null
            } catch {}
        }
    }

    # 2. Start local host server
    $localUri = Start-BoardServer
    $selected = @{ mode = 'host' }
    Save-BoardConnection $selected
    $script:connection = $selected

    # 3. Notify old host so all other clients & browsers auto-follow to this Windows host
    if ($SourceUrl) {
        $srcUri = ConvertTo-BoardUri $SourceUrl
        if ($srcUri -and $srcUri.Host -notin '127.0.0.1', 'localhost') {
            try {
                $localKey = Get-LocalPasscode
                $who = Invoke-RestMethod -Uri ($script:localBoard + 'api/whoami?key=' + [Uri]::EscapeDataString($localKey)) -TimeoutSec 2
                if ($who.windows_url -and $who.lan_ip -ne '127.0.0.1') {
                    $headers = @{ 'Content-Type' = 'application/json' }
                    $k = $SourceKey
                    if (-not $k -and $srcUri.Query) {
                        $q = [System.Web.HttpUtility]::ParseQueryString($srcUri.Query)
                        $k = $q['key']
                    }
                    if ($k) { $headers['X-Board-Key'] = $k }
                    $body = (@{ url = $who.windows_url; host = $env:COMPUTERNAME; platform = 'Windows' } | ConvertTo-Json -Compress)
                    $handoffUri = [Uri]::new($srcUri, '/api/handoff')
                    Invoke-RestMethod -Uri $handoffUri -Method Post -Headers $headers -Body $body -TimeoutSec 3 | Out-Null
                }
            } catch {}
        }
    }

    return $localUri
}

function Switch-BoardClient([string]$TargetUrl) {
    $target = ConvertTo-BoardUri $TargetUrl
    if (-not $target) { return $null }
    $selected = @{ mode = 'client'; address = $target.AbsoluteUri }
    Save-BoardConnection $selected
    $script:connection = $selected
    Stop-BoardServer
    return $target
}

function Get-BoardRole {
    if ($script:connection -and $script:connection.mode -eq 'host') { return 'host' }
    return 'client'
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
    $peers = Find-LanBoardPeers
    $form = New-Object Windows.Forms.Form
    $form.Text = "I’s hole · 连接设置"
    $form.Font = [Drawing.Font]::new('Microsoft YaHei UI', 10)
    $form.ClientSize = [Drawing.Size]::new(445, 290)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.StartPosition = if ($Owner) { 'CenterParent' } else { 'CenterScreen' }

    $hostChoice = New-Object Windows.Forms.RadioButton
    $hostChoice.Text = if ($script:connection.mode -eq 'client') { '接管为主机（同步当前记录并通知其他设备切换）' } else { '作为主机' }
    $hostChoice.SetBounds(20, 16, 405, 24)
    $help = New-Object Windows.Forms.Label
    $help.Text = '在本机保存共享内容，并生成供其他设备加入的连接地址。'
    $help.SetBounds(41, 42, 385, 22)

    $clientChoice = New-Object Windows.Forms.RadioButton
    $clientChoice.Text = '连接主机'
    $clientChoice.SetBounds(20, 72, 386, 24)

    $addressLabel = New-Object Windows.Forms.Label
    $addressLabel.Text = '主机地址（可粘贴完整链接，或在下方点选已发现主机）'
    $addressLabel.SetBounds(41, 99, 385, 22)

    $address = New-Object Windows.Forms.TextBox
    $address.SetBounds(41, 124, 383, 28)
    if ($script:connection.mode -eq 'client') { $address.Text = $script:connection.address }
    elseif ($peers.Count -gt 0) { $address.Text = $peers[0].url }

    $peerBox = New-Object Windows.Forms.ListBox
    $peerBox.SetBounds(41, 158, 383, 66)
    foreach ($p in $peers) {
        [void]$peerBox.Items.Add("$($p.platform) · $($p.host) ($($p.ip):$($p.port))")
    }
    if ($peers.Count -eq 0) {
        [void]$peerBox.Items.Add('（未扫描到局域网在线主机，可直接粘贴地址）')
        $peerBox.Enabled = $false
    } else {
        $peerBox.Add_SelectedIndexChanged({
            $idx = $peerBox.SelectedIndex
            if ($idx -ge 0 -and $idx -lt $peers.Count) {
                $clientChoice.Checked = $true
                $address.Text = $peers[$idx].url
            }
        })
    }

    $buttons = New-Object Windows.Forms.FlowLayoutPanel
    $buttons.SetBounds(20, 236, 404, 37)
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
    $form.Controls.AddRange(@($hostChoice, $clientChoice, $help, $addressLabel, $address, $peerBox, $buttons))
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
                    if ($script:connection.mode -eq 'client' -and $script:connection.address) {
                        return Invoke-TakeoverHost $script:connection.address ''
                    }
                    $target = Start-BoardServer
                    $selected = @{ mode = 'host' }
                    Save-BoardConnection $selected
                    $script:connection = $selected
                    return $target
                } else {
                    $target = Switch-BoardClient $address.Text
                    if (-not $target) { throw '请输入有效的主机地址，例如 192.168.1.20:8765。' }
                    return $target
                }
            } catch {
                if ($script:connection.mode -ne 'host') { Stop-BoardServer }
                [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, "I’s hole", 'OK', 'Warning')
            }
        }
    } finally {
        $form.Dispose()
    }
}

function Invoke-BoardHostCommand([string]$Action, [string]$Arg1, [string]$Arg2, [Windows.Forms.IWin32Window]$Owner) {
    switch ($Action) {
        'openSettings' { return Open-BoardConnection $Owner }
        'switchHost' { return Switch-BoardClient $Arg1 }
        'takeoverHost' { return Invoke-TakeoverHost $Arg1 $Arg2 }
        default { return $null }
    }
}
