# Azure VM Deck - list, start, stop, restart and connect to Azure VMs (uses Azure CLI)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
$script:Version = '1.1.0'
trap {
    try { Add-Content -Path (Join-Path $env:LOCALAPPDATA 'AzureVmDeck\error.log') -Value ("{0}  {1}" -f (Get-Date), $_) } catch { }
    [System.Windows.Forms.MessageBox]::Show("Azure VM Deck hit an error:`n`n$_", 'Azure VM Deck', 'OK', 'Error') | Out-Null
    continue
}

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class DeckNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}

[ComImport, Guid("336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
public interface IMsTscAxEvents {
    [DispId(1)] void OnConnecting();
    [DispId(2)] void OnConnected();
    [DispId(3)] void OnLoginComplete();
    [DispId(4)] void OnDisconnected(int discReason);
}

[ClassInterface(ClassInterfaceType.None)]
public class DeckRdpSink : IMsTscAxEvents {
    public volatile int Reason;
    public volatile bool LoggedOn;
    public void OnConnecting() { }
    public void OnConnected() { }
    public void OnLoginComplete() { LoggedOn = true; }
    public void OnDisconnected(int discReason) { Reason = discReason; }
}

[ComImport, Guid("302D8188-0052-4807-806A-362B628F9AC5"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMsRdpExtendedSettings {
    void put_Property([MarshalAs(UnmanagedType.BStr)] string name, [In] ref object value);
    [return: MarshalAs(UnmanagedType.Struct)] object get_Property([MarshalAs(UnmanagedType.BStr)] string name);
}

public class DeckRdpHost : AxHost {
    public DeckRdpSink Sink = new DeckRdpSink();
    public string SinkError;
    private ConnectionPointCookie cookie;
    public DeckRdpHost(string clsid) : base(clsid) { }
    public object Ocx { get { return GetOcx(); } }
    protected override void CreateSink() {
        try { cookie = new ConnectionPointCookie(GetOcx(), Sink, typeof(IMsTscAxEvents)); }
        catch (Exception e) { SinkError = e.Message; }
    }
    protected override void DetachSink() {
        try { if (cookie != null) { cookie.Disconnect(); cookie = null; } } catch { }
    }
    public bool SetExtended(string name, object value) {
        try { IMsRdpExtendedSettings x = (IMsRdpExtendedSettings)GetOcx(); x.put_Property(name, ref value); return true; }
        catch { return false; }
    }
}
"@
[void][DeckNative]::SetProcessDPIAware()

# ---------------- State ----------------
$script:AppDir   = Join-Path $env:LOCALAPPDATA 'AzureVmDeck'
$script:RdpDir   = Join-Path $script:AppDir 'rdp'
$script:SetPath  = Join-Path $script:AppDir 'settings.json'
$script:FavPath  = Join-Path $script:AppDir 'favorites.json'
$script:Favs     = New-Object 'System.Collections.Generic.HashSet[string]'
$script:AskedSignIn = $false
$script:CredPath = Join-Path $script:AppDir 'credentials.json'
$script:ScalePct = 100
New-Item -ItemType Directory -Force -Path $script:RdpDir | Out-Null
$script:Settings  = @{}
$script:Vms       = [ordered]@{}
$script:NewVms    = $null
$script:Pending   = 0
$script:LoadErrs  = @()
$script:Loading   = $false
$script:FastUntil = Get-Date
$script:Jobs      = New-Object System.Collections.ArrayList
$script:Sessions  = New-Object System.Collections.ArrayList
$script:LoginProc = $null

$script:Pool = [runspacefactory]::CreateRunspacePool(1, 6)
$script:Pool.Open()

# ---------------- Helpers ----------------
function Log([string]$m) {
    $line = (Get-Date -Format 'HH:mm:ss') + '  ' + $m
    $script:LogBox.AppendText($line + "`r`n")
    $script:StatusLabel.Text = $m
}

function Start-Bg([scriptblock]$Work, $Arg, [scriptblock]$Done, $Ctx) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $script:Pool
    [void]$ps.AddScript($Work.ToString()).AddArgument($Arg)
    $h = $ps.BeginInvoke()
    [void]$script:Jobs.Add([pscustomobject]@{ PS = $ps; H = $h; Done = $Done; Ctx = $Ctx })
}

function Load-Settings {
    $script:Settings = @{}
    if (Test-Path $script:SetPath) {
        try {
            $o = Get-Content -Raw -Path $script:SetPath | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) {
                $script:Settings[$p.Name] = @{ Auth = $p.Value.Auth; User = $p.Value.User; Host = $p.Value.Host }
            }
        } catch { }
    }
}
function Load-Favs {
    if (Test-Path $script:FavPath) {
        try { foreach ($id in @((Get-Content -Raw -Path $script:FavPath | ConvertFrom-Json) | ForEach-Object { $_ })) { [void]$script:Favs.Add([string]$id) } } catch { }
    }
}
function Save-Favs { ConvertTo-Json -InputObject @($script:Favs) | Set-Content -Path $script:FavPath -Encoding UTF8 }
function Toggle-Fav([string]$key) {
    if ($script:Favs.Contains($key)) { [void]$script:Favs.Remove($key) } else { [void]$script:Favs.Add($key) }
    Save-Favs
}
function Save-Settings { $script:Settings | ConvertTo-Json -Depth 4 | Set-Content -Path $script:SetPath -Encoding UTF8 }

function Get-Login($vm) {
    $key = $vm.id.ToLower()
    if ($script:Settings.ContainsKey($key)) { return $script:Settings[$key] }
    $auth = 'Local'
    if ($vm.os -eq 'Linux') { $auth = 'SSH' }
    elseif (@($vm.ext) -match 'AADLoginForWindows') { $auth = 'Entra' }
    return @{ Auth = $auth; User = ''; Host = '' }
}

function Get-SelectedVms {
    $list = @()
    foreach ($r in $script:Grid.SelectedRows) { if ($r.Tag -and $script:Vms.Contains($r.Tag)) { $list += $script:Vms[$r.Tag] } }
    return $list
}

# ---------------- Loading VMs ----------------
$script:ListSubsWork = {
    param($a)
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { return @{ Error = 'Azure CLI (az) not found.' } }
    $raw = az account list --all --query "[?state=='Enabled'].{id:id, name:name, user:user.name, tenant:tenantId}" -o json 2>$null | Out-String
    if (-not $raw.Trim()) { return @{ Subs = @() } }
    return @{ Subs = @(($raw | ConvertFrom-Json) | ForEach-Object { $_ }) }
}

$script:SubVmsWork = {
    param($s)
    $q = "[].{id:id, name:name, rg:resourceGroup, loc:location, size:hardwareProfile.vmSize, os:storageProfile.osDisk.osType, power:powerState, pip:publicIps, priv:privateIps, fqdn:fqdns, comp:osProfile.computerName, admin:osProfile.adminUsername, ext:resources[].id}"
    $out = az vm list -d --subscription $s.id --query $q -o json 2>&1
    $ok = ($LASTEXITCODE -eq 0)
    $txt = ($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err = ($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join ' '
    if (-not $ok) { return @{ Sub = $s; Error = $err } }
    $vms = @()
    if ($txt.Trim()) { $vms = @(($txt | ConvertFrom-Json) | ForEach-Object { $_ }) }
    return @{ Sub = $s; Vms = $vms }
}

function Refresh-Vms {
    if ($script:Loading) { return }
    $script:Loading = $true
    $script:RefreshBtn.Enabled = $false
    Log 'Loading subscriptions...'
    Start-Bg $script:ListSubsWork $null {
        param($r, $ctx)
        if ($r.Error) { $script:Loading = $false; $script:RefreshBtn.Enabled = $true; Log $r.Error; return }
        $subs = @($r.Subs)
        if ($subs.Count -eq 0) {
            $script:Loading = $false; $script:RefreshBtn.Enabled = $true
            $script:Vms = [ordered]@{}; Fill-Grid
            Log 'Not signed in. Click Accounts to sign in to Azure.'
            if (-not $script:AskedSignIn) { $script:AskedSignIn = $true; [void]$script:Form.BeginInvoke([Action]{ Show-Accounts }) }
            return
        }
        $script:NewVms = [ordered]@{}; $script:LoadErrs = @(); $script:Pending = $subs.Count
        Log ("Loading VMs from {0} subscription(s)..." -f $subs.Count)
        foreach ($s in $subs) {
            Start-Bg $script:SubVmsWork $s {
                param($r2, $ctx2)
                if ($r2.Error) { $script:LoadErrs += ("{0} ({1}): {2}" -f $r2.Sub.name, $r2.Sub.user, $r2.Error) }
                else {
                    foreach ($v in $r2.Vms) {
                        $v | Add-Member -NotePropertyName subName -NotePropertyValue $r2.Sub.name -Force
                        $v | Add-Member -NotePropertyName user -NotePropertyValue $r2.Sub.user -Force
                        $script:NewVms[$v.id.ToLower()] = $v
                    }
                }
                $script:Pending--
                if ($script:Pending -le 0) {
                    $script:Vms = $script:NewVms
                    Fill-Grid
                    $script:Loading = $false; $script:RefreshBtn.Enabled = $true
                    foreach ($e in $script:LoadErrs) { Log ("Could not read " + $e) }
                    Log ("{0} VM(s) loaded{1}." -f $script:Vms.Count, $(if ($script:LoadErrs.Count) { " ($($script:LoadErrs.Count) subscription(s) failed - see Activity tab)" } else { '' }))
                }
            } $null
        }
    } $null
}

function Fill-Grid {
    $sel = @(); foreach ($r in $script:Grid.SelectedRows) { $sel += $r.Tag }
    $script:Grid.Rows.Clear()
    $filter = $script:SearchBox.Text.Trim()
    $onlyFav = $script:FavOnly.Checked
    $keys = @($script:Vms.Keys) | Sort-Object @{ Expression = { -not $script:Favs.Contains($_) } }, @{ Expression = { $script:Vms[$_].name } }
    foreach ($key in $keys) {
        $v = $script:Vms[$key]
        $isFav = $script:Favs.Contains($key)
        if ($onlyFav -and -not $isFav) { continue }
        if ($filter -and -not ("$($v.name) $($v.rg) $($v.subName) $($v.user) $($v.loc) $($v.os)" -like "*$filter*")) { continue }
        $login = Get-Login $v
        $state = if ($v.power) { $v.power -replace '^VM ', '' } else { 'unknown' }
        $ip = if ($v.pip) { $v.pip } else { $v.priv }
        $star = if ($isFav) { [string][char]0x2605 } else { [string][char]0x2606 }
        $i = $script:Grid.Rows.Add($star, $v.name, $state, $login.Auth, $ip, $v.os, $v.size, $v.rg, $v.loc, $v.subName, $v.user)
        $row = $script:Grid.Rows[$i]
        $row.Tag = $key
        if ($isFav) { $row.Cells[0].Style.ForeColor = [System.Drawing.Color]::Goldenrod }
        $color = switch -Regex ($state) { '^running' { 'ForestGreen' } 'deallocated|stopped' { 'Gray' } default { 'DarkOrange' } }
        $row.Cells[2].Style.ForeColor = [System.Drawing.Color]::$color
        if ($sel -contains $key) { $row.Selected = $true }
    }
    if ($sel.Count -eq 0) { $script:Grid.ClearSelection() }
    $script:CountLabel.Text = "{0} of {1} VMs shown" -f $script:Grid.Rows.Count, $script:Vms.Count
}

# ---------------- Power actions ----------------
function Invoke-VmAction([string]$verb, [string]$label) {
    $vms = @(Get-SelectedVms)
    if ($vms.Count -eq 0) { Log 'Select one or more VMs first.'; return }
    if ($verb -ne 'start') {
        $names = ($vms | ForEach-Object { $_.name }) -join ', '
        $msg = "$label`: $names ?`n`nAny open remote sessions to these VMs will end."
        if ([System.Windows.Forms.MessageBox]::Show($msg, 'Azure VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    }
    foreach ($v in $vms) {
        Log ("{0} {1}..." -f $label, $v.name)
        foreach ($r in $script:Grid.Rows) { if ($r.Tag -eq $v.id.ToLower()) { $r.Cells[2].Value = "$label requested"; $r.Cells[2].Style.ForeColor = [System.Drawing.Color]::DarkOrange } }
        Start-Bg {
            param($a)
            $o = az vm $a.Verb --ids $a.Id --no-wait 2>&1
            return @{ Ok = ($LASTEXITCODE -eq 0); Out = (($o | ForEach-Object { $_.ToString() }) -join ' ') }
        } @{ Verb = $verb; Id = $v.id } {
            param($r, $ctx)
            if ($r.Ok) { Log ("{0}: {1} accepted by Azure" -f $ctx.Name, $ctx.Label) }
            else { Log ("{0}: {1} failed - {2}" -f $ctx.Name, $ctx.Label, $r.Out) }
        } @{ Name = $v.name; Label = $label }
    }
    $script:FastUntil = (Get-Date).AddMinutes(5)
}

# ---------------- Login settings dialog ----------------
function Show-LoginSettings {
    $vms = @(Get-SelectedVms)
    if ($vms.Count -ne 1) { Log 'Select exactly one VM to change how you sign in to it.'; return }
    $v = $vms[0]; $cur = Get-Login $v
    $f = New-Dialog "Sign-in method - $($v.name)" 504 290
    $l1 = New-Object System.Windows.Forms.Label; $l1.Text = 'Sign in with:'; $l1.SetBounds(12, 16, 110, 20)
    $cb = New-Object System.Windows.Forms.ComboBox; $cb.DropDownStyle = 'DropDownList'; $cb.SetBounds(130, 12, 360, 24)
    $choices = [ordered]@{
        'Local' = 'Local account on the VM (.\username)'
        'Entra' = 'Microsoft Entra ID account (VM must be Entra-joined)'
        'Domain' = 'Domain account (DOMAIN\username)'
        'Ask'   = 'Ask every time (no username filled in)'
        'SSH'   = 'SSH (Linux VMs)'
    }
    foreach ($c in $choices.Values) { [void]$cb.Items.Add($c) }
    $cb.SelectedIndex = [array]::IndexOf(@($choices.Keys), $cur.Auth); if ($cb.SelectedIndex -lt 0) { $cb.SelectedIndex = 0 }
    $l2 = New-Object System.Windows.Forms.Label; $l2.Text = 'Username:'; $l2.SetBounds(12, 52, 110, 20)
    $tu = New-Object System.Windows.Forms.TextBox; $tu.Text = $cur.User; $tu.SetBounds(130, 48, 360, 24)
    $l3 = New-Object System.Windows.Forms.Label; $l3.Text = 'Address (optional):'; $l3.SetBounds(12, 88, 115, 20)
    $th = New-Object System.Windows.Forms.TextBox; $th.Text = $cur.Host; $th.SetBounds(130, 84, 360, 24)
    $help = New-Object System.Windows.Forms.Label; $help.SetBounds(12, 120, 478, 120)
    $upd = {
        $k = @($choices.Keys)[$cb.SelectedIndex]
        $tu.Enabled = ($k -in @('Local', 'Domain', 'SSH'))
        $help.Text = switch ($k) {
            'Local'  { "Uses an account that exists on the VM itself. Enter its username, or leave it blank and Windows asks. The app asks for the password and can remember it, encrypted, for your Windows account only." }
            'Entra'  { "Signs in with your Entra ID account (user@tenant). Connects by computer name ($($v.comp)), so the app adds a hosts entry the first time - Windows will ask for admin rights once. You need the 'Virtual Machine Administrator/User Login' role on the VM." }
            'Domain' { "For VMs joined to an Active Directory domain. Enter DOMAIN\username or user@domain." }
            'Ask'    { "Windows shows an empty sign-in box, so you can type any account each time." }
            'SSH'    { "Opens an SSH session in a separate window (Linux VMs). Uses ssh.exe built into Windows." }
        }
        $help.Text += "`n`nAddress: leave blank to use the VM's public IP (or private IP if it has none)."
    }
    $cb.add_SelectedIndexChanged($upd); & $upd
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Save'; $ok.SetBounds(314, 248, 85, 28); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(405, 248, 85, 28); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($l1, $cb, $l2, $tu, $l3, $th, $help, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    if ($f.ShowDialog($script:Form) -eq 'OK') {
        $script:Settings[$v.id.ToLower()] = @{ Auth = @($choices.Keys)[$cb.SelectedIndex]; User = $tu.Text.Trim(); Host = $th.Text.Trim() }
        Save-Settings; Fill-Grid
        Log ("Sign-in method for {0} saved." -f $v.name)
    }
}

# ---------------- Accounts ----------------
function Start-AzLogin([string]$tenant, [bool]$useCode) {
    $t = if ($tenant) { "--tenant '$tenant'" } else { '' }
    $c = if ($useCode) { '--use-device-code' } else { '' }
    $hint = if ($useCode) { 'Open the link below, enter the code, and sign in with your Azure account.' } else { 'A sign-in window or browser tab opens. Sign in with your Azure account.' }
    $cmd = @"
`$Host.UI.RawUI.WindowTitle = 'Azure VM Deck - sign in'
Write-Host '$hint' -ForegroundColor Yellow
az config set core.login_experience_v2=off -o none 2>`$null
az login $c $t --allow-no-subscriptions -o none
if (`$LASTEXITCODE -ne 0) { Read-Host 'Sign-in did not finish. Press Enter to close' }
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $script:LoginProc = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" -PassThru
    Log 'Sign-in started. The VM list refreshes when you finish.'
}

function Show-Accounts {
    $f = New-Dialog 'Azure accounts' 564 342
    $l0 = New-Object System.Windows.Forms.Label; $l0.Text = 'Signed in:'; $l0.SetBounds(12, 10, 360, 18)
    $lb = New-Object System.Windows.Forms.ListBox; $lb.SetBounds(12, 30, 370, 190)
    $users = @()
    if (Get-Command az -ErrorAction SilentlyContinue) {
        $raw = az account list --all --query "[].{u:user.name, n:name}" -o json 2>$null | Out-String
        if ($raw.Trim()) {
            $all = @(($raw | ConvertFrom-Json) | ForEach-Object { $_ })
            foreach ($g in ($all | Group-Object u)) {
                $users += $g.Name
                [void]$lb.Items.Add(("{0}   ({1} subscription(s))" -f $g.Name, $g.Count))
            }
        }
    }
    if ($users.Count -eq 0) { [void]$lb.Items.Add('(nobody is signed in yet)') }
    $l1 = New-Object System.Windows.Forms.Label; $l1.Text = 'Directory (optional) - only for another organization you are a guest in:'; $l1.SetBounds(12, 230, 370, 32)
    $tt = New-Object System.Windows.Forms.TextBox; $tt.SetBounds(12, 264, 370, 24)
    $b1 = New-Object System.Windows.Forms.Button; $b1.Text = 'Sign in'; $b1.SetBounds(396, 30, 156, 36)
    $b2 = New-Object System.Windows.Forms.Button; $b2.Text = 'Sign in with a code'; $b2.SetBounds(396, 72, 156, 32)
    $b3 = New-Object System.Windows.Forms.Button; $b3.Text = 'Sign out selected'; $b3.SetBounds(396, 110, 156, 32)
    $b4 = New-Object System.Windows.Forms.Button; $b4.Text = 'Close'; $b4.SetBounds(396, 298, 156, 32); $b4.DialogResult = 'Cancel'
    $note = New-Object System.Windows.Forms.Label; $note.SetBounds(396, 152, 160, 140)
    $note.Text = 'Use your work, school or personal Microsoft account. You see the VMs that account can access, like in the Azure portal. Several accounts can be signed in at once.'
    $b1.add_Click({ $x = $tt.Text.Trim(); $f.Close(); Start-AzLogin $x $false })
    $b2.add_Click({ $x = $tt.Text.Trim(); $f.Close(); Start-AzLogin $x $true })
    $b3.add_Click({
        if ($users.Count -eq 0 -or $lb.SelectedIndex -lt 0) { return }
        $u = $users[$lb.SelectedIndex]
        az logout --username $u 2>$null
        Log "Signed out $u"
        $f.Close(); Refresh-Vms
    })
    $f.Controls.AddRange(@($l0, $lb, $l1, $tt, $b1, $b2, $b3, $b4, $note)); $f.AcceptButton = $b1; $f.CancelButton = $b4
    [void]$f.ShowDialog($script:Form)
}

# ---------------- Remote sessions ----------------
function New-Dialog([string]$title, [int]$w, [int]$h) {
    $f = New-Object System.Windows.Forms.Form
    $f.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $f.AutoScaleMode = 'Dpi'
    $f.Text = $title; $f.ClientSize = New-Object System.Drawing.Size($w, $h); $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    return $f
}

function Ensure-HostsEntry([string]$name, [string]$ip) {
    $hosts = "$env:WINDIR\System32\drivers\etc\hosts"
    $esc = [regex]::Escape($name)
    $hit = Get-Content $hosts -ErrorAction SilentlyContinue | Where-Object { $_ -match "^\s*$([regex]::Escape($ip))\s+$esc\s*$" }
    if ($hit) { return $true }
    $cmd = @"
`$h = "`$env:WINDIR\System32\drivers\etc\hosts"
`$new = @(Get-Content `$h | Where-Object { `$_ -notmatch '\s$esc\s*`$' }) + "$ip`t$name"
for (`$i = 1; `$i -le 10; `$i++) { try { [IO.File]::WriteAllLines(`$h, [string[]]`$new); break } catch { Start-Sleep 2 } }
ipconfig /flushdns | Out-Null
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    try {
        Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList "-NoProfile -EncodedCommand $enc"
        Log "Hosts entry added: $name -> $ip"
        return $true
    } catch {
        Log 'Hosts entry not added (admin prompt was cancelled). Entra sign-in needs it.'
        return $false
    }
}

# Saved passwords: encrypted with Windows DPAPI, readable only by this Windows user on this PC
function Get-CredStore {
    $h = @{}
    if (Test-Path $script:CredPath) {
        try { $o = Get-Content -Raw $script:CredPath | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = @{ User = $p.Value.User; Pw = $p.Value.Pw } } } catch { }
    }
    return $h
}
function Save-Cred([string]$key, [string]$user, [string]$pw) {
    $h = Get-CredStore
    $h[$key] = @{ User = $user; Pw = (ConvertTo-SecureString $pw -AsPlainText -Force | ConvertFrom-SecureString) }
    $h | ConvertTo-Json -Depth 4 | Set-Content -Path $script:CredPath -Encoding UTF8
}
function Remove-Cred([string]$key) {
    $h = Get-CredStore
    if ($h.ContainsKey($key)) { $h.Remove($key); $h | ConvertTo-Json -Depth 4 | Set-Content -Path $script:CredPath -Encoding UTF8 }
}
function Get-SavedCred([string]$key) {
    $h = Get-CredStore
    if (-not $h.ContainsKey($key)) { return $null }
    try { $pw = [System.Net.NetworkCredential]::new('', (ConvertTo-SecureString $h[$key].Pw)).Password; return @{ User = $h[$key].User; Password = $pw } } catch { return $null }
}

function Show-CredPrompt([string]$vmName, [string]$hint, [string]$user, [bool]$fixedUser) {
    $f = New-Dialog "Sign in to $vmName" 420 210
    $l0 = New-Object System.Windows.Forms.Label; $l0.Text = $hint; $l0.SetBounds(12, 10, 396, 34)
    $l1 = New-Object System.Windows.Forms.Label; $l1.Text = 'Username:'; $l1.SetBounds(12, 54, 80, 20)
    $tu = New-Object System.Windows.Forms.TextBox; $tu.Text = $user; $tu.SetBounds(100, 50, 306, 24); $tu.ReadOnly = $fixedUser
    $l2 = New-Object System.Windows.Forms.Label; $l2.Text = 'Password:'; $l2.SetBounds(12, 88, 80, 20)
    $tp = New-Object System.Windows.Forms.TextBox; $tp.UseSystemPasswordChar = $true; $tp.SetBounds(100, 84, 306, 24)
    $cr = New-Object System.Windows.Forms.CheckBox; $cr.Text = 'Remember password on this PC'; $cr.SetBounds(100, 116, 300, 22)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Connect'; $ok.SetBounds(230, 168, 85, 30); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(321, 168, 85, 30); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($l0, $l1, $tu, $l2, $tp, $cr, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    $f.add_Shown({ if ($tu.Text) { $tp.Focus() } else { $tu.Focus() } })
    if ($f.ShowDialog($script:Form) -ne 'OK' -or -not $tu.Text.Trim()) { return $null }
    return @{ User = $tu.Text.Trim(); Password = $tp.Text; Remember = $cr.Checked }
}

function Get-RdpClsid {
    foreach ($c in @('{A0C63C30-F08D-4AB4-907C-34905D770C7D}', '{8B918B82-7985-4C24-89DF-C33AD2BBFBCD}', '{A3BC03A0-041D-42E3-AD22-882B7865C9C5}', '{A9D7038D-B5ED-472E-9C47-94BEA90A5910}')) {
        if (Test-Path "Registry::HKEY_CLASSES_ROOT\CLSID\$c\InprocServer32") { return $c }
    }
    return $null
}

function Get-Adv($ocx) {
    foreach ($n in 9, 8, 7, 6, 5, 4, 3, 2) { try { $a = $ocx."AdvancedSettings$n"; if ($a) { return $a } } catch { } }
    return $null
}
function Try-Do([scriptblock]$b) { try { & $b } catch { } }

function Connect-Vm {
    $vms = @(Get-SelectedVms)
    if ($vms.Count -eq 0) { Log 'Select a VM to connect to.'; return }
    foreach ($v in $vms) { Connect-OneVm $v $false }
}
function Connect-VmSeparate {
    foreach ($v in @(Get-SelectedVms)) { Connect-OneVm $v $true }
}

function Connect-OneVm($v, [bool]$separate) {
    if ($v.power -ne 'VM running') {
        $ans = [System.Windows.Forms.MessageBox]::Show("$($v.name) is $($v.power -replace '^VM ','').`n`nStart it now? Connect again once it shows running.", 'Azure VM Deck', 'YesNo', 'Question')
        if ($ans -eq 'Yes') {
            foreach ($r in $script:Grid.Rows) { $r.Selected = ($r.Tag -eq $v.id.ToLower()) }
            Invoke-VmAction 'start' 'Start'
        }
        return
    }
    $login = Get-Login $v
    $ip = if ($v.pip) { $v.pip } else { $v.priv }
    $addr = if ($login.Host) { $login.Host } else { $ip }
    if (-not $addr) { Log "$($v.name) has no IP address to connect to."; return }

    if ($login.Auth -eq 'SSH') {
        $u = if ($login.User) { "$($login.User)@" } else { '' }
        Start-Process powershell.exe -ArgumentList "-NoExit -Command ssh $u$addr"
        Log "SSH window opened for $($v.name)"
        return
    }
    if ($login.Auth -eq 'Entra') {
        if (-not $login.Host) { if (-not (Ensure-HostsEntry $v.comp $ip)) { return } }
        $addr = if ($login.Host) { $login.Host } else { $v.comp }
    }
    $clsid = Get-RdpClsid
    if ($separate -or -not $clsid) {
        if (-not $clsid) { Log 'The built-in Remote Desktop control was not found - opening a separate window.' }
        Connect-External $v $login $addr
        return
    }
    $creds = $null
    if ($login.Auth -ne 'Entra') {
        $creds = Get-Creds $v $login
        if (-not $creds) { return }
    }
    Open-Session $v $login $addr $creds $clsid
}

function Get-Creds($v, $login) {
    $key = $v.id.ToLower()
    if ($login.Auth -ne 'Ask') {
        $saved = Get-SavedCred $key
        if ($saved) { return $saved }
    }
    $hint = switch ($login.Auth) {
        'Local'  { 'Enter an account that exists on the VM itself.' }
        'Domain' { 'Enter your domain account as DOMAIN\username or user@domain.' }
        default  { 'Enter the account to sign in with.' }
    }
    $c = Show-CredPrompt $v.name $hint $login.User $false
    if (-not $c) { return $null }
    if ($c.Remember) { Save-Cred $key $c.User $c.Password }
    return $c
}

function Connect-External($v, $login, [string]$addr) {
    $lines = @('authentication level:i:2', 'screen mode id:i:1', 'dynamic resolution:i:1', 'redirectclipboard:i:1', "full address:s:$addr")
    switch ($login.Auth) {
        'Local'  { if ($login.User) { $lines += "username:s:.\$($login.User)" } }
        'Domain' { if ($login.User) { $lines += "username:s:$($login.User)" } }
        'Ask'    { $lines += 'prompt for credentials:i:1' }
        'Entra'  { $lines += 'enablerdsaadauth:i:1' }
    }
    $rdp = Join-Path $script:RdpDir ("{0}.rdp" -f $v.name)
    $lines | Set-Content -Path $rdp -Encoding ASCII
    Start-Process mstsc.exe -ArgumentList "`"$rdp`""
    Log ("Opened {0} in a separate Remote Desktop window." -f $v.name)
}

function Open-Session($v, $login, [string]$addr, $creds, [string]$clsid) {
    $page = New-Object System.Windows.Forms.TabPage; $page.Text = "$($v.name)   "
    $bar = New-Object System.Windows.Forms.FlowLayoutPanel; $bar.Dock = 'Top'; $bar.AutoSize = $true; $bar.Padding = New-Object System.Windows.Forms.Padding(2)
    $bRe = New-Object System.Windows.Forms.Button; $bRe.Text = 'Reconnect'; $bRe.AutoSize = $true; $bRe.Visible = $false
    $bSep = New-Object System.Windows.Forms.Button; $bSep.Text = 'Open in separate window'; $bSep.AutoSize = $true
    $bClose = New-Object System.Windows.Forms.Button; $bClose.Text = 'Disconnect'; $bClose.AutoSize = $true
    $st = New-Object System.Windows.Forms.Label; $st.AutoSize = $true; $st.Margin = New-Object System.Windows.Forms.Padding(10, 8, 3, 0); $st.Text = 'Connecting...'
    $bar.Controls.AddRange(@($bRe, $bSep, $bClose, $st))
    $panel = New-Object System.Windows.Forms.Panel; $panel.Dock = 'Fill'; $panel.BackColor = [System.Drawing.Color]::Black
    $page.Controls.Add($panel); $page.Controls.Add($bar)
    $script:Tabs.TabPages.Add($page); $script:Tabs.SelectedTab = $page

    $ax = New-Object DeckRdpHost($clsid)
    $ax.Dock = 'Fill'
    $panel.Controls.Add($ax)
    $ax.CreateControl()

    $s = [pscustomobject]@{ Name = $v.name; Vm = $v; Login = $login; Addr = $addr; Creds = $creds; Page = $page; Panel = $panel
                            Ax = $ax; Status = $st; Re = $bRe; LastState = -1; Closing = $false; ResizeAt = $null; Started = Get-Date }
    [void]$script:Sessions.Add($s)
    $bRe.Tag = $s; $bSep.Tag = $s; $bClose.Tag = $s; $panel.Tag = $s
    $bRe.add_Click({ param($sender, $e) Reconnect-Session $sender.Tag })
    $bSep.add_Click({ param($sender, $e) $x = $sender.Tag; Close-Session $x; Connect-External $x.Vm $x.Login $x.Addr })
    $bClose.add_Click({ param($sender, $e) Close-Session $sender.Tag })
    $panel.add_Resize({ param($sender, $e) if ($sender.Tag) { $sender.Tag.ResizeAt = (Get-Date).AddMilliseconds(700) } })

    if (-not $ax.Ocx) { Log 'The Remote Desktop control could not start - opening a separate window.'; Remove-Session $s 'could not start'; Connect-External $v $login $addr; return }
    if (-not (Start-RdpConnect $s)) { $x = $s; Remove-Session $x 'switched to a separate window'; Connect-External $v $login $addr }
}

function Start-RdpConnect($s) {
    $ocx = $s.Ax.Ocx
    $w = [Math]::Max(800, $s.Panel.ClientSize.Width) -band -4
    $h = [Math]::Max(600, $s.Panel.ClientSize.Height) -band -4
    $ocx.Server = $s.Addr
    $ocx.DesktopWidth = $w; $ocx.DesktopHeight = $h
    Try-Do { $ocx.ColorDepth = 32 }
    $adv = Get-Adv $ocx
    Try-Do { $adv.EnableCredSspSupport = $true }
    Try-Do { $adv.AuthenticationLevel = 2 }
    Try-Do { $adv.SmartSizing = $false }
    Try-Do { $adv.RedirectClipboard = $true }
    Try-Do { $adv.EnableAutoReconnect = $true }
    Try-Do { $adv.BitmapPersistence = 1 }
    Try-Do { $ocx.SecuredSettings3.KeyboardHookMode = 1 }
    $dev = if ($script:ScalePct -ge 200) { 180 } elseif ($script:ScalePct -ge 150) { 140 } else { 100 }
    [void]$s.Ax.SetExtended('DesktopScaleFactor', [uint32]$script:ScalePct)
    [void]$s.Ax.SetExtended('DeviceScaleFactor', [uint32]$dev)
    if ($s.Login.Auth -eq 'Entra') {
        if (-not $s.Ax.SetExtended('EnableRdsAadAuth', $true)) { Log 'This PC''s Remote Desktop control does not support Entra sign-in inside the app.'; return $false }
    } elseif ($s.Creds) {
        $u = $s.Creds.User
        if ($s.Login.Auth -eq 'Local' -and $u -notmatch '[\\@]') { $u = ".\$u" }
        $ocx.UserName = $u
        if ($s.Creds.Password) { $pw = $s.Creds.Password; Try-Do { $adv.ClearTextPassword = $pw } }
    }
    $s.Ax.Sink.Reason = 0
    $s.LastState = 2
    $s.Started = Get-Date
    $s.Status.Text = 'Connecting...'; $s.Re.Visible = $false
    try { $ocx.Connect() } catch { Log ("Connect failed: " + $_.Exception.Message); return $false }
    Log ("Connecting to {0} ({1})..." -f $s.Name, $s.Addr)
    return $true
}

function Reconnect-Session($s) {
    if ($s.Login.Auth -ne 'Entra' -and (-not $s.Creds -or -not $s.Creds.Password)) {
        $s.Creds = Get-Creds $s.Vm $s.Login
        if (-not $s.Creds) { return }
    }
    [void](Start-RdpConnect $s)
}

function Close-Session($s) {
    $s.Closing = $true
    $state = 0; try { $state = $s.Ax.Ocx.Connected } catch { }
    if ($state -ne 0) { try { $s.Ax.Ocx.Disconnect() } catch { Remove-Session $s 'closed' } }
    else { Remove-Session $s 'closed' }
}

function Remove-Session($s, [string]$why) {
    if (-not $script:Sessions.Contains($s)) { return }
    [void]$script:Sessions.Remove($s)
    $script:Tabs.TabPages.Remove($s.Page)
    try { $s.Ax.Dispose() } catch { }
    Log ("Session to {0} {1}." -f $s.Name, $why)
}

function Watch-Sessions {
    foreach ($s in @($script:Sessions)) {
        $state = 0; try { $state = [int]$s.Ax.Ocx.Connected } catch { }
        if ($state -eq 1 -and $s.LastState -ne 1) { $s.Status.Text = 'Connected'; Log ("Connected to {0}." -f $s.Name) }
        if ($state -eq 0 -and $s.LastState -ne 0) {
            if ($s.Closing) { Remove-Session $s 'closed'; continue }
            if ($s.Ax.Sink.Reason -eq 0 -and ((Get-Date) - $s.Started).TotalSeconds -lt 4) { continue }
            $r = $s.Ax.Sink.Reason
            $desc = ''
            try { if ($r) { $desc = $s.Ax.Ocx.GetErrorDescription([uint32]$r, [uint32]$s.Ax.Ocx.ExtendedDisconnectReason) } } catch { }
            if (-not $desc) { $desc = if ($r) { "disconnect code $r" } else { 'the session ended' } }
            if ($r -in @(2055, 2567, 2823, 3335, 3591, 3847) -and $s.Login.Auth -ne 'Entra') { Remove-Cred $s.Vm.id.ToLower(); $s.Creds = $null; $desc += ' Check the username and password.' }
            $s.Status.Text = "Disconnected: $desc"; $s.Re.Visible = $true
            Log ("{0}: disconnected - {1}" -f $s.Name, $desc)
        }
        $s.LastState = $state
        if ($s.ResizeAt -and (Get-Date) -gt $s.ResizeAt) {
            $s.ResizeAt = $null
            if ($state -eq 1) {
                $w = [Math]::Max(800, $s.Panel.ClientSize.Width) -band -4
                $h = [Math]::Max(600, $s.Panel.ClientSize.Height) -band -4
                try { $s.Ax.Ocx.UpdateSessionDisplaySettings([uint32]$w, [uint32]$h, [uint32]$w, [uint32]$h, [uint32]0, [uint32]$script:ScalePct, [uint32]100) }
                catch { Try-Do { (Get-Adv $s.Ax.Ocx).SmartSizing = $true } }
            }
        }
    }
}

# ---------------- UI ----------------
Load-Settings
Load-Favs
$script:Form = New-Object System.Windows.Forms.Form
$script:Form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$script:Form.AutoScaleMode = 'Dpi'
try { $gr = $script:Form.CreateGraphics(); $script:ScalePct = [int][Math]::Round($gr.DpiX / 96 * 100); $gr.Dispose() } catch { }
$script:Form.Text = "Azure VM Deck $script:Version"; $script:Form.ClientSize = New-Object System.Drawing.Size(1280, 800); $script:Form.StartPosition = 'CenterScreen'
try { $script:Form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon("$env:WINDIR\System32\mstsc.exe") } catch { }

$tool = New-Object System.Windows.Forms.FlowLayoutPanel; $tool.Dock = 'Top'; $tool.AutoSize = $true; $tool.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 0)
function New-Btn([string]$text, [int]$w, [scriptblock]$click) {
    $b = New-Object System.Windows.Forms.Button; $b.Text = $text; $b.AutoSize = $true; $b.MinimumSize = New-Object System.Drawing.Size($w, 30); $b.add_Click($click); $tool.Controls.Add($b); return $b
}
$script:RefreshBtn = New-Btn 'Refresh' 80 { Refresh-Vms }
[void](New-Btn 'Accounts...' 90 { Show-Accounts })
[void](New-Btn 'Connect' 90 { Connect-Vm })
[void](New-Btn 'Start' 70 { Invoke-VmAction 'start' 'Start' })
[void](New-Btn 'Stop (deallocate)' 120 { Invoke-VmAction 'deallocate' 'Stop' })
[void](New-Btn 'Restart' 70 { Invoke-VmAction 'restart' 'Restart' })
[void](New-Btn 'Sign-in method...' 120 { Show-LoginSettings })
[void](New-Btn 'Favorite' 80 { foreach ($v in @(Get-SelectedVms)) { Toggle-Fav $v.id.ToLower() }; Fill-Grid })
$sl = New-Object System.Windows.Forms.Label; $sl.Text = 'Search:'; $sl.AutoSize = $true; $sl.Margin = New-Object System.Windows.Forms.Padding(16, 9, 2, 0); $tool.Controls.Add($sl)
$script:SearchBox = New-Object System.Windows.Forms.TextBox; $script:SearchBox.Width = 170; $script:SearchBox.Margin = New-Object System.Windows.Forms.Padding(2, 6, 6, 0); $tool.Controls.Add($script:SearchBox)
$script:FavOnly = New-Object System.Windows.Forms.CheckBox; $script:FavOnly.Text = 'Favorites only'; $script:FavOnly.AutoSize = $true; $script:FavOnly.Margin = New-Object System.Windows.Forms.Padding(6, 8, 6, 0); $tool.Controls.Add($script:FavOnly)
$script:SearchBox.add_TextChanged({ Fill-Grid })
$script:FavOnly.add_CheckedChanged({ Fill-Grid })

$script:Tabs = New-Object System.Windows.Forms.TabControl; $script:Tabs.Dock = 'Fill'
$vmPage = New-Object System.Windows.Forms.TabPage; $vmPage.Text = 'VMs'
$logPage = New-Object System.Windows.Forms.TabPage; $logPage.Text = 'Activity'

$script:Grid = New-Object System.Windows.Forms.DataGridView
$g = $script:Grid
$g.Dock = 'Fill'; $g.ReadOnly = $true; $g.AllowUserToAddRows = $false; $g.AllowUserToDeleteRows = $false
$g.SelectionMode = 'FullRowSelect'; $g.MultiSelect = $true; $g.RowHeadersVisible = $false
$g.AutoSizeColumnsMode = 'Fill'; $g.BackgroundColor = [System.Drawing.Color]::White; $g.BorderStyle = 'None'
foreach ($c in @(@('Fav', 3), @('Name', 14), @('State', 10), @('Sign-in', 8), @('IP address', 10), @('OS', 7), @('Size', 11), @('Resource group', 12), @('Region', 8), @('Subscription', 12), @('Azure account', 16))) {
    $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $col.HeaderText = $c[0]; $col.FillWeight = $c[1]; [void]$g.Columns.Add($col)
}
$g.add_CellDoubleClick({ param($sender, $e) if ($e.RowIndex -ge 0 -and $e.ColumnIndex -gt 0) { Connect-Vm } })
$g.add_CellClick({ param($sender, $e)
    if ($e.RowIndex -ge 0 -and $e.ColumnIndex -eq 0) { Toggle-Fav ([string]$sender.Rows[$e.RowIndex].Tag); Fill-Grid }
})
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Connect', $null, { Connect-Vm })
[void]$menu.Items.Add('Connect in a separate window', $null, { Connect-VmSeparate })
[void]$menu.Items.Add('Start', $null, { Invoke-VmAction 'start' 'Start' })
[void]$menu.Items.Add('Stop (deallocate)', $null, { Invoke-VmAction 'deallocate' 'Stop' })
[void]$menu.Items.Add('Restart', $null, { Invoke-VmAction 'restart' 'Restart' })
[void]$menu.Items.Add('Sign-in method...', $null, { Show-LoginSettings })
[void]$menu.Items.Add('Add / remove favorite', $null, { foreach ($v in @(Get-SelectedVms)) { Toggle-Fav $v.id.ToLower() }; Fill-Grid })
$g.ContextMenuStrip = $menu
$g.add_CellMouseDown({ param($sender, $e)
    if ($e.Button -eq 'Right' -and $e.RowIndex -ge 0 -and -not $sender.Rows[$e.RowIndex].Selected) { $sender.ClearSelection(); $sender.Rows[$e.RowIndex].Selected = $true }
})
$vmPage.Controls.Add($g)

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true; $script:LogBox.ReadOnly = $true; $script:LogBox.ScrollBars = 'Vertical'; $script:LogBox.Dock = 'Fill'
$script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$logPage.Controls.Add($script:LogBox)
$script:Tabs.TabPages.AddRange(@($vmPage, $logPage))

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$script:StatusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel; $script:StatusLabel.Spring = $true; $script:StatusLabel.TextAlign = 'MiddleLeft'
$script:CountLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
[void]$statusStrip.Items.Add($script:StatusLabel); [void]$statusStrip.Items.Add($script:CountLabel)

$script:Form.Controls.Add($script:Tabs); $script:Form.Controls.Add($tool); $script:Form.Controls.Add($statusStrip)

# Background job pump + session watcher
$pump = New-Object System.Windows.Forms.Timer; $pump.Interval = 300
$pump.add_Tick({
    foreach ($j in @($script:Jobs)) {
        if ($j.H.IsCompleted) {
            [void]$script:Jobs.Remove($j)
            $res = $null
            try { $res = $j.PS.EndInvoke($j.H) | Select-Object -Last 1 } catch { Log ("Background task failed: " + $_.Exception.Message) }
            $j.PS.Dispose()
            if ($null -ne $res) { try { & $j.Done $res $j.Ctx } catch { Log ("Error: " + $_.Exception.Message) } }
            elseif ($script:Loading) { $script:Loading = $false; $script:RefreshBtn.Enabled = $true; Log 'Loading stopped unexpectedly - click Refresh.' }
        }
    }
    Watch-Sessions
    if ($script:LoginProc -and $script:LoginProc.HasExited) { $script:LoginProc = $null; Refresh-Vms }
})
$auto = New-Object System.Windows.Forms.Timer; $auto.Interval = 15000
$auto.add_Tick({ if ((Get-Date) -lt $script:FastUntil -and -not $script:Loading) { Refresh-Vms } })

$script:Form.add_Shown({
    $pump.Start(); $auto.Start()
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        $a = [System.Windows.Forms.MessageBox]::Show("The Azure CLI isn't installed. Install it now? (Windows asks for admin rights.)`n`nReopen Azure VM Deck when it finishes.", 'Azure VM Deck', 'YesNo', 'Question')
        if ($a -eq 'Yes') { Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -Command winget install --exact --id Microsoft.AzureCLI --accept-source-agreements --accept-package-agreements; Read-Host Done - press Enter' }
        Log 'Azure CLI not found.'
        return
    }
    Refresh-Vms
})
$script:Form.add_FormClosing({
    foreach ($s in @($script:Sessions)) { $s.Closing = $true; try { if ($s.Ax.Ocx.Connected -ne 0) { $s.Ax.Ocx.Disconnect() } } catch { } }
    $pump.Stop(); $auto.Stop()
})

[System.Windows.Forms.Application]::Run($script:Form)
$script:Pool.Close()
