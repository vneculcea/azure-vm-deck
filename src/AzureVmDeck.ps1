# Azure VM Deck - list, start, stop, restart and connect to Azure VMs (uses Azure CLI)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
$script:Version = '1.3.1'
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
$script:BastionFor = @{}
$script:BastionAll = $null
$script:BastionAllAt = [datetime]::MinValue
$script:AutoConnect = @{}
$script:Workspaces = New-Object System.Collections.ArrayList
$script:LastWorkspace = $null
$script:PrefPath = Join-Path $script:AppDir 'prefs.json'
$script:Prefs = @{ HideBastionWindowNotice = $false }
$script:ExtProcs = New-Object System.Collections.ArrayList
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
                $script:Settings[$p.Name] = @{ Auth = $p.Value.Auth; User = $p.Value.User; Host = $p.Value.Host; Route = $(if ($p.Value.Route -and $p.Value.Route -ne 'Auto') { $p.Value.Route } else { 'Ask' }); Bastion = [string]$p.Value.Bastion }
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
    return @{ Auth = $auth; User = ''; Host = ''; Route = 'Ask'; Bastion = '' }
}

function Get-RouteLabel($login) {
    if ($login.Host) { return 'Custom address' }
    switch ($login.Route) { 'Bastion' { 'Bastion' } 'Direct' { 'Public IP' } 'Private' { 'Private IP' } default { 'Auto' } }
}

function Load-Prefs {
    if (Test-Path $script:PrefPath) { try { $o = Get-Content -Raw $script:PrefPath | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $script:Prefs[$p.Name] = $p.Value } } catch { } }
}
function Save-Prefs { $script:Prefs | ConvertTo-Json | Set-Content -Path $script:PrefPath -Encoding UTF8 }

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
    $q = "[].{id:id, name:name, rg:resourceGroup, loc:location, size:hardwareProfile.vmSize, os:storageProfile.osDisk.osType, power:powerState, pip:publicIps, priv:privateIps, fqdn:fqdns, comp:osProfile.computerName, admin:osProfile.adminUsername, ext:resources[].id, nic:networkProfile.networkInterfaces[0].id}"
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
        $via = Get-RouteLabel $login
        $i = $script:Grid.Rows.Add($star, $v.name, $state, $login.Auth, $via, $ip, $v.os, $v.size, $v.rg, $v.loc, $v.subName, $v.user)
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
function Invoke-VmAction([string]$verb, [string]$label, $list) {
    $vms = if ($list) { @($list) } else { @(Get-SelectedVms) }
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
    $f = New-Dialog "Connection settings - $($v.name)" 504 380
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
    $l4 = New-Object System.Windows.Forms.Label; $l4.Text = 'Connect through:'; $l4.SetBounds(12, 124, 115, 20)
    $cr = New-Object System.Windows.Forms.ComboBox; $cr.DropDownStyle = 'DropDownList'; $cr.SetBounds(130, 120, 360, 24)
    $routes = [ordered]@{ 'Ask' = 'Automatic - ask me when there is more than one way'; 'Bastion' = 'Azure Bastion'; 'Direct' = 'Public IP'; 'Private' = 'Private IP (VPN)' }
    foreach ($c in $routes.Values) { [void]$cr.Items.Add($c) }
    $cr.SelectedIndex = [Math]::Max(0, [array]::IndexOf(@($routes.Keys), [string]$cur.Route))
    $l5 = New-Object System.Windows.Forms.Label; $l5.Text = 'Bastion:'; $l5.SetBounds(12, 160, 115, 20)
    $cbn = New-Object System.Windows.Forms.ComboBox; $cbn.DropDownStyle = 'DropDownList'; $cbn.SetBounds(130, 156, 260, 24)
    $bList = New-Object System.Collections.ArrayList
    [void]$cbn.Items.Add('Find automatically'); [void]$bList.Add('')
    if ($cur.Bastion) { [void]$cbn.Items.Add(($cur.Bastion -split '/')[-1]); [void]$bList.Add($cur.Bastion); $cbn.SelectedIndex = 1 } else { $cbn.SelectedIndex = 0 }
    $bLoad = New-Object System.Windows.Forms.Button; $bLoad.Text = 'List Bastions'; $bLoad.SetBounds(396, 155, 94, 26)
    $bLoad.add_Click({
        $f.Cursor = 'WaitCursor'
        try { $r = & ([scriptblock]::Create($script:FindBastionWork.ToString())) @{ VmId = $v.id; Nic = $v.nic; Want = '' } } finally { $f.Cursor = 'Default' }
        $cbn.Items.Clear(); $bList.Clear()
        [void]$cbn.Items.Add('Find automatically'); [void]$bList.Add('')
        foreach ($b in @($r.All)) {
            $tag = if ($b.sku -notin @('Standard', 'Premium') -or -not $b.tunnel) { ' (needs Standard SKU + native client support)' } else { '' }
            [void]$cbn.Items.Add(("{0}  [{1}]{2}" -f $b.name, $b.rg, $tag)); [void]$bList.Add($b.id)
        }
        $cbn.SelectedIndex = 0
        if (@($r.All).Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('No Azure Bastion hosts were found in the subscriptions you can access.', 'Azure VM Deck') | Out-Null }
    })
    $help = New-Object System.Windows.Forms.Label; $help.SetBounds(12, 196, 478, 130)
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
        $help.Text += "`n`nAddress: leave blank to use the VM's public IP (or private IP if it has none). Automatic tests which ways work each time you connect and asks only if there's more than one. Azure Bastion needs the Standard SKU or higher with native client support turned on."
    }
    $cb.add_SelectedIndexChanged($upd); & $upd
    $updB = { $isB = (@($routes.Keys)[$cr.SelectedIndex] -in @('Ask', 'Bastion')); $cbn.Enabled = $isB; $bLoad.Enabled = $isB }
    $cr.add_SelectedIndexChanged($updB); & $updB
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Save'; $ok.SetBounds(314, 340, 85, 28); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(405, 340, 85, 28); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($l1, $cb, $l2, $tu, $l3, $th, $l4, $cr, $l5, $cbn, $bLoad, $help, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    if ($f.ShowDialog($script:Form) -eq 'OK') {
        $script:Settings[$v.id.ToLower()] = @{ Auth = @($choices.Keys)[$cb.SelectedIndex]; User = $tu.Text.Trim(); Host = $th.Text.Trim()
                                               Route = @($routes.Keys)[$cr.SelectedIndex]; Bastion = [string]$bList[$cbn.SelectedIndex] }
        $script:BastionFor.Remove($v.id.ToLower())
        Save-Settings; Fill-Grid
        Log ("Connection settings for {0} saved." -f $v.name)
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

# ---------------- Azure Bastion ----------------
$script:FindBastionWork = {
    param($a)
    az config set extension.use_dynamic_install=yes_without_prompt -o none 2>$null
    $all = @()
    $subs = @()
    if ($null -ne $a.All) { $all = @($a.All) } else { $subs = @(az account list --all --query "[?state=='Enabled'].id" -o tsv 2>$null) }
    foreach ($sub in $subs) {
        if (-not $sub) { continue }
        $raw = az network bastion list --subscription $sub --query "[].{id:id, name:name, rg:resourceGroup, sku:sku.name, tunnel:enableTunneling, subnet:ipConfigurations[0].subnet.id}" -o json 2>$null | Out-String
        if ($raw.Trim()) {
            foreach ($b in @(($raw | ConvertFrom-Json) | ForEach-Object { $_ })) {
                $b | Add-Member -NotePropertyName sub -NotePropertyValue (($b.id -split '/')[2]) -Force
                $b | Add-Member -NotePropertyName vnet -NotePropertyValue ((([string]$b.subnet) -replace '/subnets/[^/]+$', '').ToLower()) -Force
                $all += $b
            }
        }
    }
    $pick = $null
    if ($a.Want) { $pick = $all | Where-Object { $_.id -eq $a.Want } | Select-Object -First 1 }
    elseif ($a.Nic) {
        $subnet = az network nic show --ids $a.Nic --query "ipConfigurations[0].subnet.id" -o tsv 2>$null
        $vnet = (([string]$subnet) -replace '/subnets/[^/]+$', '').ToLower()
        if ($vnet) {
            $pick = $all | Where-Object { $_.vnet -eq $vnet } | Select-Object -First 1
            if (-not $pick) {
                $peers = @(az network vnet show --ids $vnet --query "virtualNetworkPeerings[].remoteVirtualNetwork.id" -o tsv 2>$null) | ForEach-Object { ([string]$_).ToLower() }
                $pick = $all | Where-Object { $peers -contains $_.vnet } | Select-Object -First 1
            }
        }
    }
    if (-not $pick) {
        $why = if ($all.Count -eq 0) { 'No Azure Bastion was found in the subscriptions you can access.' } else { "No Azure Bastion was found in this VM's network or a peered network. Pick one under Connection settings." }
        return @{ Error = $why; All = $all }
    }
    if ($pick.sku -notin @('Standard', 'Premium') -or -not $pick.tunnel) {
        return @{ Error = ("Bastion '{0}' can't be used from an app: it needs the Standard SKU or higher with 'Native client support' turned on (portal: the Bastion > Configuration)." -f $pick.name); All = $all }
    }
    return @{ Bastion = $pick; All = $all }
}

function Find-Bastion($v, $login, [scriptblock]$then, $ctx) {
    $key = $v.id.ToLower()
    if ($script:BastionFor.ContainsKey($key)) { & $then @{ Bastion = $script:BastionFor[$key] } $ctx; return }
    Log ("Looking for the Azure Bastion for {0}..." -f $v.name)
    Start-Bg $script:FindBastionWork @{ VmId = $v.id; Nic = $v.nic; Want = $login.Bastion; All = (Get-BastionCache) } {
        param($r, $c)
        if ($r.Bastion) { $script:BastionFor[$c.Key] = $r.Bastion }
        if ($null -ne $r.All) { $script:BastionAll = @($r.All); $script:BastionAllAt = Get-Date }
        & $c.Then $r $c.Ctx
    } @{ Key = $key; Then = $then; Ctx = $ctx }
}

function Get-BastionCache {
    if ($null -ne $script:BastionAll -and ((Get-Date) - $script:BastionAllAt).TotalMinutes -lt 15) { return ,@($script:BastionAll) }
    return $null
}

# Tests every way of reaching a VM at once: Bastion, public IP and private IP
$script:ProbeWork = {
    param($a)
    $res = @{ Bastion = $null; BastionErr = $null; All = $null; Public = $false; Private = $false }
    $tcp = @{}
    foreach ($k in 'Public', 'Private') {
        $ip = $a["${k}Ip"]
        if ($ip) {
            $c = New-Object System.Net.Sockets.TcpClient
            try { $tcp[$k] = @{ C = $c; AR = $c.BeginConnect($ip, [int]$a.Port, $null, $null) } } catch { }
        }
    }
    try {
        $r = & ([scriptblock]::Create($a.FindCode)) @{ VmId = $a.VmId; Nic = $a.Nic; Want = $a.Want; All = $a.All }
        $res.Bastion = $r.Bastion; $res.BastionErr = $r.Error; $res.All = $r.All
    } catch { $res.BastionErr = $_.Exception.Message }
    foreach ($k in @($tcp.Keys)) {
        $t = $tcp[$k]; $ok = $false
        try { if ($t.AR.AsyncWaitHandle.WaitOne(2500)) { $t.C.EndConnect($t.AR); $ok = $t.C.Connected } } catch { }
        try { $t.C.Close() } catch { }
        $res[$k] = $ok
    }
    return $res
}

function Start-Hidden([string]$cmdLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo('cmd.exe', "/c $cmdLine")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($psi)
}

function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); return $p
}

function Test-Listening([int]$port) {
    try { return [bool](@([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) | Where-Object { $_.Port -eq $port }) } catch { return $false }
}

function Get-LogTail([string]$path) {
    try { return ((Get-Content $path -Tail 4 -ErrorAction Stop) -join ' ').Trim() } catch { return '' }
}

function Start-Tunnel($s) {
    $b = $s.Bastion
    $s.Port = Get-FreePort
    $s.TunnelLog = Join-Path $script:AppDir ("tunnel-{0}.log" -f $s.Name)
    $s.Tunnel = Start-Hidden ("az network bastion tunnel --name `"{0}`" --resource-group `"{1}`" --subscription {2} --target-resource-id `"{3}`" --resource-port 3389 --port {4} > `"{5}`" 2>&1" -f $b.name, $b.rg, $b.sub, $s.Vm.id, $s.Port, $s.TunnelLog)
    $s.Pending = 'tunnel'; $s.WaitUntil = (Get-Date).AddSeconds(90)
    $s.Status.Text = ("Opening a tunnel through Azure Bastion '{0}'..." -f $b.name); $s.Re.Visible = $false; $s.Other.Visible = $false
    Log ("Opening a tunnel to {0} through Azure Bastion {1} (local port {2})..." -f $s.Name, $b.name, $s.Port)
}

function Stop-Tunnel($s) {
    if ($s.Tunnel -and -not $s.Tunnel.HasExited) { try { & taskkill.exe /PID $s.Tunnel.Id /T /F 2>$null | Out-Null } catch { } }
    $s.Tunnel = $null
}

function Start-BastionExternal($v, $b, [bool]$entra) {
    $log = Join-Path $script:AppDir ("bastion-rdp-{0}.log" -f $v.name)
    $mfa = if ($entra) { ' --enable-mfa' } else { '' }
    $p = Start-Hidden ("az network bastion rdp --name `"{0}`" --resource-group `"{1}`" --subscription {2} --target-resource-id `"{3}`"{4} > `"{5}`" 2>&1" -f $b.name, $b.rg, $b.sub, $v.id, $mfa, $log)
    [void]$script:ExtProcs.Add([pscustomobject]@{ Proc = $p; Log = $log; Name = $v.name })
    Log ("Opening {0} through Azure Bastion {1} in a separate Remote Desktop window..." -f $v.name, $b.name)
}

function Start-BastionSsh($v, $b, $login) {
    $auth = if ($login.User) { "--auth-type password --username '$($login.User)'" } else { '--auth-type AAD' }
    $cmd = "az config set extension.use_dynamic_install=yes_without_prompt -o none; az network bastion ssh --name '$($b.name)' --resource-group '$($b.rg)' --subscription $($b.sub) --target-resource-id '$($v.id)' $auth"
    Start-Process powershell.exe -ArgumentList "-NoExit -Command $cmd"
    Log ("SSH window opened for {0} through Azure Bastion {1}" -f $v.name, $b.name)
}

function Connect-Vm {
    $vms = @(Get-SelectedVms)
    if ($vms.Count -eq 0) { Log 'Select a VM to connect to.'; return }
    foreach ($v in $vms) { Connect-OneVm $v $false }
}
function Connect-VmSeparate {
    foreach ($v in @(Get-SelectedVms)) { Connect-OneVm $v $true }
}

function Connect-OneVm($v, [bool]$separate, [bool]$forceAsk) {
    if ($v.power -ne 'VM running') {
        $ans = [System.Windows.Forms.MessageBox]::Show("$($v.name) is $($v.power -replace '^VM ','').`n`nStart it now? Azure VM Deck will connect automatically when it's ready.", 'Azure VM Deck', 'YesNo', 'Question')
        if ($ans -eq 'Yes') { Start-AndConnect $v $separate }
        return
    }
    $login = Get-Login $v
    if ($login.Host) { Connect-Route $v $login 'Direct' $separate; return }
    if (-not $forceAsk -and $login.Route -in @('Bastion', 'Direct', 'Private')) { Connect-Route $v $login $login.Route $separate; return }
    Log ("Checking how {0} can be reached..." -f $v.name)
    $port = if ($v.os -eq 'Linux') { 22 } else { 3389 }
    Start-Bg $script:ProbeWork @{ VmId = $v.id; Nic = $v.nic; Want = $login.Bastion; All = (Get-BastionCache); Port = $port
                                  PublicIp = $v.pip; PrivateIp = $v.priv; FindCode = $script:FindBastionWork.ToString() } {
        param($r, $c)
        Select-Route $c.Vm $c.Login $r $c.Separate
    } @{ Vm = $v; Login = $login; Separate = $separate }
}

function Select-Route($v, $login, $r, [bool]$separate) {
    $key = $v.id.ToLower()
    if ($r.Bastion) { $script:BastionFor[$key] = $r.Bastion }
    if ($null -ne $r.All) { $script:BastionAll = @($r.All); $script:BastionAllAt = Get-Date }
    $port = if ($v.os -eq 'Linux') { 22 } else { 3389 }
    $entraBastion = ($login.Auth -eq 'Entra')
    $opts = New-Object System.Collections.ArrayList
    $bNote = if ($r.Bastion) { "Most secure - through Bastion '$($r.Bastion.name)'." + $(if ($entraBastion) { ' Opens in a separate window (Microsoft requires this for Entra ID sign-in over Bastion).' } else { '' }) } else { $r.BastionErr }
    [void]$opts.Add(@{ Key = 'Bastion'; Name = 'Azure Bastion'; Ok = [bool]$r.Bastion; Note = $bNote })
    [void]$opts.Add(@{ Key = 'Direct'; Name = 'Public IP'; Ok = [bool]$r.Public; Note = $(if (-not $v.pip) { 'This VM has no public IP.' } elseif ($r.Public) { "Directly to $($v.pip)." } else { "$($v.pip) didn't answer on port $port (firewall or NSG)." }) })
    [void]$opts.Add(@{ Key = 'Private'; Name = 'Private IP'; Ok = [bool]$r.Private; Note = $(if (-not $v.priv) { 'No private IP found.' } elseif ($r.Private) { "Directly to $($v.priv) (you're on the VM's network or a VPN)." } else { "$($v.priv) isn't reachable from this network (needs a VPN)." }) })
    $ok = @($opts | Where-Object { $_.Ok })
    if ($ok.Count -eq 0) {
        $msg = "Azure VM Deck couldn't find a way to reach $($v.name):`n`n" + (($opts | ForEach-Object { "- $($_.Name): $($_.Note)" }) -join "`n")
        Log ("{0}: no way to connect was found." -f $v.name)
        [System.Windows.Forms.MessageBox]::Show($msg, 'Azure VM Deck', 'OK', 'Warning') | Out-Null
        return
    }
    if ($ok.Count -eq 1) {
        $route = $ok[0].Key
        Log ("{0}: connecting through {1} (the only way available)." -f $v.name, $ok[0].Name)
    } else {
        $pick = Show-RouteChooser $v $opts
        if (-not $pick) { return }
        $route = $pick.Route
        if ($pick.Remember) {
            $cur = Get-Login $v
            $script:Settings[$key] = @{ Auth = $cur.Auth; User = $cur.User; Host = $cur.Host; Route = $route; Bastion = $cur.Bastion }
            Save-Settings; Fill-Grid
        }
    }
    if ($route -eq 'Bastion' -and $entraBastion -and $ok.Count -eq 1 -and -not $script:Prefs.HideBastionWindowNotice) { Show-BastionWindowNotice $v }
    Connect-Route $v $login $route $separate
}

function Show-RouteChooser($v, $opts) {
    $f = New-Dialog "Connect to $($v.name)" 520 (120 + 62 * $opts.Count)
    $hd = New-Object System.Windows.Forms.Label; $hd.Text = "There's more than one way to reach $($v.name). How do you want to connect?"; $hd.SetBounds(12, 10, 496, 36)
    $f.Controls.Add($hd)
    $radios = @(); $y = 50; $first = $true
    foreach ($o in $opts) {
        $rb = New-Object System.Windows.Forms.RadioButton; $rb.Text = $o.Name; $rb.Tag = $o.Key; $rb.Enabled = $o.Ok
        $rb.Font = New-Object System.Drawing.Font($f.Font, [System.Drawing.FontStyle]::Bold); $rb.SetBounds(14, $y, 490, 22)
        if ($o.Ok -and $first) { $rb.Checked = $true; $first = $false }
        $nl = New-Object System.Windows.Forms.Label; $nl.Text = $o.Note; $nl.SetBounds(34, $y + 22, 474, 34); $nl.ForeColor = $(if ($o.Ok) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.SystemColors]::GrayText })
        $f.Controls.AddRange(@($rb, $nl)); $radios += $rb; $y += 62
    }
    $rem = New-Object System.Windows.Forms.CheckBox; $rem.Text = 'Remember my choice for this VM'; $rem.SetBounds(14, $y + 4, 300, 22)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Connect'; $ok.SetBounds(332, $y + 30, 85, 30); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(423, $y + 30, 85, 30); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($rem, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    if ($f.ShowDialog($script:Form) -ne 'OK') { return $null }
    $sel = $radios | Where-Object { $_.Checked } | Select-Object -First 1
    if (-not $sel) { return $null }
    return @{ Route = [string]$sel.Tag; Remember = $rem.Checked }
}

function Show-BastionWindowNotice($v) {
    $f = New-Dialog 'Opening in a separate window' 440 150
    $l = New-Object System.Windows.Forms.Label; $l.SetBounds(12, 12, 416, 60)
    $l.Text = "$($v.name) will open in a separate Remote Desktop window. Microsoft requires this when you sign in with Entra ID through Azure Bastion."
    $cb = New-Object System.Windows.Forms.CheckBox; $cb.Text = "Don't show this again"; $cb.SetBounds(12, 80, 250, 22)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'OK'; $ok.SetBounds(343, 108, 85, 30); $ok.DialogResult = 'OK'
    $f.Controls.AddRange(@($l, $cb, $ok)); $f.AcceptButton = $ok
    [void]$f.ShowDialog($script:Form)
    if ($cb.Checked) { $script:Prefs.HideBastionWindowNotice = $true; Save-Prefs }
}

function Start-AndConnect($v, [bool]$separate) {
    Invoke-VmAction 'start' 'Start' @($v)
    $script:AutoConnect[$v.id.ToLower()] = @{ Separate = $separate; Phase = 'starting'; Until = (Get-Date).AddMinutes(10); NextTry = $null; Name = $v.name }
    $script:FastUntil = (Get-Date).AddMinutes(10)
    Log ("Starting {0} - it will connect automatically when it's ready." -f $v.name)
}

function Watch-AutoConnect {
    foreach ($k in @($script:AutoConnect.Keys)) {
        $a = $script:AutoConnect[$k]
        if ((Get-Date) -gt $a.Until) { $script:AutoConnect.Remove($k); Log ("Gave up waiting for {0} to start - connect manually once it shows running." -f $a.Name); continue }
        $cur = if ($script:Vms.Contains($k)) { $script:Vms[$k] } else { $null }
        if ($a.Phase -eq 'starting' -and $cur -and $cur.power -eq 'VM running') {
            $a.Phase = 'booting'; $a.NextTry = (Get-Date).AddSeconds(45)
            Log ("{0} is running - waiting for it to finish starting up before connecting..." -f $a.Name)
        } elseif ($a.Phase -eq 'booting' -and (Get-Date) -gt $a.NextTry) {
            $script:AutoConnect.Remove($k)
            Connect-OneVm $cur $a.Separate $false
        }
    }
}

function Connect-Route($v, $login, [string]$route, [bool]$separate) {
    $clsid = Get-RdpClsid
    if ($route -eq 'Bastion') {
        Find-Bastion $v $login {
            param($r, $c)
            if (-not $r.Bastion) { Log ("{0}: {1}" -f $c.Vm.name, $r.Error); [System.Windows.Forms.MessageBox]::Show($r.Error, 'Azure VM Deck') | Out-Null; return }
            $b = $r.Bastion
            if ($c.Login.Auth -eq 'SSH') { Start-BastionSsh $c.Vm $b $c.Login; return }
            if ($c.Login.Auth -eq 'Entra' -or $c.Separate -or -not $c.Clsid) { Start-BastionExternal $c.Vm $b ($c.Login.Auth -eq 'Entra'); return }
            $creds = Get-Creds $c.Vm $c.Login
            if (-not $creds) { return }
            Open-Session $c.Vm $c.Login '127.0.0.1' $creds $c.Clsid $b
        } @{ Vm = $v; Login = $login; Separate = $separate; Clsid = $clsid }
        return
    }
    $ip = if ($route -eq 'Private') { $v.priv } else { $v.pip }
    $addr = if ($login.Host) { $login.Host } else { $ip }
    if (-not $addr) { Log ("{0} has no {1} address. Under Connection settings, set 'Connect through' to Automatic." -f $v.name, $(if ($route -eq 'Private') { 'private' } else { 'public' })); return }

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
    Open-Session $v $login $addr $creds $clsid $null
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

# ---------------- Workspaces (up to 8 sessions side by side in one tab) ----------------
function New-Workspace {
    $page = New-Object System.Windows.Forms.TabPage
    $box = New-Object System.Windows.Forms.Panel; $box.Dock = 'Fill'; $box.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 48)
    $page.Controls.Add($box)
    $ws = [pscustomobject]@{ Page = $page; Box = $box; Tiles = (New-Object System.Collections.ArrayList); Focused = $null }
    $page.Tag = $ws; $box.Tag = $ws
    $box.add_Resize({ param($sender, $e) Layout-Workspace $sender.Tag })
    [void]$script:Workspaces.Add($ws)
    $script:Tabs.TabPages.Add($page)
    return $ws
}

# Side by side adds to the session tab used most recently (you connect from the VMs tab, so the selected tab can't be used)
function Get-TargetWorkspace {
    $last = $script:LastWorkspace
    if ($script:SideBySide.Checked -and $last -and $script:Workspaces.Contains($last) -and $last.Tiles.Count -lt 8) { return $last }
    $ws = New-Workspace
    $script:LastWorkspace = $ws
    return $ws
}

function Close-WorkspaceIfEmpty($ws) {
    if ($ws.Tiles.Count -gt 0) { Layout-Workspace $ws; return }
    [void]$script:Workspaces.Remove($ws)
    $script:Tabs.TabPages.Remove($ws.Page)
    if ($script:LastWorkspace -eq $ws) { $script:LastWorkspace = $null }
}

# Moves a live session to another tab without reconnecting (the session's panel is re-parented, the Remote Desktop control itself stays put)
function Move-Tile($s, $target) {
    $src = $s.Ws
    if ($src -eq $target) { return $true }
    if ($target.Tiles.Count -ge 8) { Log ("That tab already has 8 sessions - {0} stays where it is." -f $s.Name); return $false }
    [void]$src.Tiles.Remove($s)
    if ($src.Focused -eq $s) { $src.Focused = $null }
    $src.Box.Controls.Remove($s.Tile)
    $target.Box.Controls.Add($s.Tile)
    [void]$target.Tiles.Add($s)
    $s.Ws = $target
    $s.ResizeAt = (Get-Date).AddMilliseconds(700)
    Close-WorkspaceIfEmpty $src
    Layout-Workspace $target
    return $true
}

function Merge-Workspace($from, $into) {
    foreach ($t in @($from.Tiles)) { if (-not (Move-Tile $t $into)) { break } }
    $script:Tabs.SelectedTab = $into.Page; $script:LastWorkspace = $into
    Log ("Merged sessions into one tab ({0} sessions)." -f $into.Tiles.Count)
}

function Show-TabMenu($ws, $pt) {
    $m = New-Object System.Windows.Forms.ContextMenuStrip
    $others = @($script:Workspaces | Where-Object { $_ -ne $ws })
    $into = New-Object System.Windows.Forms.ToolStripMenuItem('Merge this tab into')
    foreach ($o in $others) {
        $it = $into.DropDownItems.Add(($o.Page.Text.Trim() + $(if ($o.Tiles.Count -ge 8) { ' (full)' } else { '' })))
        $it.Tag = @{ From = $ws; Into = $o }; $it.Enabled = ($o.Tiles.Count -lt 8)
        $it.add_Click({ param($sender, $e) Merge-Workspace $sender.Tag.From $sender.Tag.Into })
    }
    $into.Enabled = ($others.Count -gt 0)
    [void]$m.Items.Add($into)
    $all = $m.Items.Add('Merge all session tabs into this one'); $all.Tag = $ws; $all.Enabled = ($others.Count -gt 0)
    $all.add_Click({ param($sender, $e) $t = $sender.Tag; foreach ($o in @($script:Workspaces | Where-Object { $_ -ne $t })) { if ($t.Tiles.Count -ge 8) { Log 'This tab is full (8 sessions) - the rest stay in their own tabs.'; break }; Merge-Workspace $o $t } })
    $split = $m.Items.Add('Split into separate tabs'); $split.Tag = $ws; $split.Enabled = ($ws.Tiles.Count -gt 1)
    $split.add_Click({ param($sender, $e) $t = $sender.Tag; foreach ($x in @($t.Tiles | Select-Object -Skip 1)) { [void](Move-Tile $x (New-Workspace)) } })
    $m.Show($script:Tabs, $pt)
}

function Layout-Workspace($ws) {
    if (-not $ws) { return }
    $tiles = @($ws.Tiles); $n = $tiles.Count
    if ($n -eq 0) { return }
    $W = $ws.Box.ClientSize.Width; $H = $ws.Box.ClientSize.Height; $gap = 4
    if ($ws.Focused -and $tiles -contains $ws.Focused) {
        foreach ($t in $tiles) { if ($t -eq $ws.Focused) { $t.Tile.SetBounds(0, 0, $W, $H); $t.Tile.Visible = $true } else { $t.Tile.Visible = $false } }
    } else {
        $ws.Focused = $null
        $cols, $rows = switch ($n) { 1 { 1, 1 } 2 { 2, 1 } 3 { 3, 1 } 4 { 2, 2 } { $_ -in 5, 6 } { 3, 2 } default { 4, 2 } }
        $tw = [int][Math]::Floor(($W - $gap * ($cols - 1)) / $cols); $th = [int][Math]::Floor(($H - $gap * ($rows - 1)) / $rows)
        for ($i = 0; $i -lt $n; $i++) {
            $c = $i % $cols; $r = [int][Math]::Floor($i / $cols)
            $tiles[$i].Tile.SetBounds($c * ($tw + $gap), $r * ($th + $gap), $tw, $th); $tiles[$i].Tile.Visible = $true
        }
    }
    foreach ($t in $tiles) { $t.FocusBtn.Text = $(if ($ws.Focused -eq $t) { 'Show all' } else { 'Focus' }); $t.FocusBtn.Visible = ($n -gt 1) }
    $ws.Page.Text = $(if ($n -eq 1) { "$($tiles[0].Name)   " } else { "$n sessions   " })
}

function Open-Session($v, $login, [string]$addr, $creds, [string]$clsid, $bastion) {
    $ws = Get-TargetWorkspace
    $script:Tabs.SelectedTab = $ws.Page
    $tile = New-Object System.Windows.Forms.Panel; $tile.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
    $bar = New-Object System.Windows.Forms.FlowLayoutPanel; $bar.Dock = 'Top'; $bar.AutoSize = $true; $bar.Padding = New-Object System.Windows.Forms.Padding(2); $bar.BackColor = [System.Drawing.SystemColors]::Control
    $nm = New-Object System.Windows.Forms.Label; $nm.AutoSize = $true; $nm.Margin = New-Object System.Windows.Forms.Padding(4, 8, 6, 0)
    $nm.Font = New-Object System.Drawing.Font($nm.Font, [System.Drawing.FontStyle]::Bold); $nm.Text = $(if ($bastion) { "$($v.name) (Bastion)" } else { $v.name })
    $bFocus = New-Object System.Windows.Forms.Button; $bFocus.Text = 'Focus'; $bFocus.AutoSize = $true
    $bRe = New-Object System.Windows.Forms.Button; $bRe.Text = 'Reconnect'; $bRe.AutoSize = $true; $bRe.Visible = $false
    $bOther = New-Object System.Windows.Forms.Button; $bOther.Text = 'Try another way'; $bOther.AutoSize = $true; $bOther.Visible = $false
    $bMore = New-Object System.Windows.Forms.Button; $bMore.Text = 'More...'; $bMore.AutoSize = $true
    $bClose = New-Object System.Windows.Forms.Button; $bClose.Text = 'Disconnect'; $bClose.AutoSize = $true
    $st = New-Object System.Windows.Forms.Label; $st.AutoSize = $true; $st.Margin = New-Object System.Windows.Forms.Padding(6, 8, 3, 0); $st.Text = 'Connecting...'
    $bar.Controls.AddRange(@($nm, $bFocus, $bRe, $bOther, $bMore, $bClose, $st))
    $panel = New-Object System.Windows.Forms.Panel; $panel.Dock = 'Fill'; $panel.BackColor = [System.Drawing.Color]::Black
    $tile.Controls.Add($panel); $tile.Controls.Add($bar)
    $ws.Box.Controls.Add($tile)

    $s = [pscustomobject]@{ Name = $v.name; Vm = $v; Login = $login; Addr = $addr; Creds = $creds; Ws = $ws; Tile = $tile; Panel = $panel
                            Ax = $null; Status = $st; Re = $bRe; Other = $bOther; FocusBtn = $bFocus; LastState = -1; Closing = $false; ResizeAt = $null; Started = Get-Date
                            Bastion = $bastion; Tunnel = $null; Port = 0; TunnelLog = ''; Pending = $null; WaitUntil = $null }
    [void]$ws.Tiles.Add($s)
    [void]$script:Sessions.Add($s)
    Layout-Workspace $ws

    $ax = New-Object DeckRdpHost($clsid)
    $ax.Dock = 'Fill'
    $panel.Controls.Add($ax)
    $ax.CreateControl()
    $s.Ax = $ax

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $mi1 = $menu.Items.Add('Type clipboard into this VM'); $mi1.Tag = $s
    $mi2 = $menu.Items.Add('Open in a separate window'); $mi2.Tag = $s
    $mi3 = $menu.Items.Add('Try another way to connect'); $mi3.Tag = $s
    $mi4 = $menu.Items.Add('Move to its own tab'); $mi4.Tag = $s
    $mi4.add_Click({ param($sender, $e) $x = $sender.Tag; if ($x.Ws.Tiles.Count -gt 1) { $nw = New-Workspace; [void](Move-Tile $x $nw); $script:Tabs.SelectedTab = $nw.Page } })
    $mi1.add_Click({ param($sender, $e) Type-Clipboard $sender.Tag })
    $mi2.add_Click({ param($sender, $e) $x = $sender.Tag; Close-Session $x; if ($x.Bastion) { Start-BastionExternal $x.Vm $x.Bastion $false } else { Connect-External $x.Vm $x.Login $x.Addr } })
    $mi3.add_Click({ param($sender, $e) $x = $sender.Tag; Close-Session $x; Connect-OneVm $x.Vm $false $true })
    $bMore.Tag = $menu
    $bMore.add_Click({ param($sender, $e) $sender.Tag.Show($sender, (New-Object System.Drawing.Point(0, $sender.Height))) })
    $bFocus.Tag = $s; $bRe.Tag = $s; $bOther.Tag = $s; $bClose.Tag = $s; $panel.Tag = $s
    $bFocus.add_Click({ param($sender, $e) $x = $sender.Tag; $x.Ws.Focused = $(if ($x.Ws.Focused -eq $x) { $null } else { $x }); Layout-Workspace $x.Ws })
    $bRe.add_Click({ param($sender, $e) Reconnect-Session $sender.Tag })
    $bOther.add_Click({ param($sender, $e) $x = $sender.Tag; Close-Session $x; Connect-OneVm $x.Vm $false $true })
    $bClose.add_Click({ param($sender, $e) Close-Session $sender.Tag })
    $panel.add_Resize({ param($sender, $e) if ($sender.Tag) { $sender.Tag.ResizeAt = (Get-Date).AddMilliseconds(700) } })

    if (-not $ax.Ocx) {
        Log 'The Remote Desktop control could not start - opening a separate window.'; Remove-Session $s 'could not start'
        if ($bastion) { Start-BastionExternal $v $bastion $false } else { Connect-External $v $login $addr }
        return
    }
    if ($bastion) { Start-Tunnel $s; return }
    if (-not (Start-RdpConnect $s)) { $x = $s; Remove-Session $x 'switched to a separate window'; Connect-External $v $login $addr }
}

function Type-Clipboard($s) {
    $t = [System.Windows.Forms.Clipboard]::GetText()
    if (-not $t) { Log 'The clipboard has no text to type.'; return }
    if ($t.Length -gt 2000 -and [System.Windows.Forms.MessageBox]::Show("The clipboard holds $($t.Length) characters. Type them all into $($s.Name)?", 'Azure VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    $keys = (($t -replace "`r`n", "`n").ToCharArray() | ForEach-Object {
        $ch = [string]$_
        if ($ch -eq "`n") { '{ENTER}' } elseif ($ch -eq "`t") { '{TAB}' } elseif ('+^%~(){}[]'.Contains($ch)) { '{' + $ch + '}' } else { $ch }
    }) -join ''
    $s.Ax.Focus() | Out-Null
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 400
    try { [System.Windows.Forms.SendKeys]::SendWait($keys); Log ("Typed {0} characters into {1}." -f $t.Length, $s.Name) } catch { Log ("Couldn't type the clipboard: " + $_.Exception.Message) }
}

function Start-RdpConnect($s) {
    $ocx = $s.Ax.Ocx
    $w = [Math]::Max(400, $s.Panel.ClientSize.Width) -band -4
    $h = [Math]::Max(300, $s.Panel.ClientSize.Height) -band -4
    $ocx.Server = $s.Addr
    $ocx.DesktopWidth = $w; $ocx.DesktopHeight = $h
    $adv0 = Get-Adv $ocx
    $rport = if ($s.Port) { [int]$s.Port } else { 3389 }
    Try-Do { $adv0.RDPPort = $rport }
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
    $s.Status.Text = 'Connecting...'; $s.Re.Visible = $false; $s.Other.Visible = $false
    try { $ocx.Connect() } catch { Log ("Connect failed: " + $_.Exception.Message); return $false }
    Log ("Connecting to {0} ({1})..." -f $s.Name, $s.Addr)
    return $true
}

function Reconnect-Session($s) {
    if ($s.Login.Auth -ne 'Entra' -and (-not $s.Creds -or -not $s.Creds.Password)) {
        $s.Creds = Get-Creds $s.Vm $s.Login
        if (-not $s.Creds) { return }
    }
    if ($s.Bastion -and (-not $s.Tunnel -or $s.Tunnel.HasExited)) { Start-Tunnel $s; return }
    [void](Start-RdpConnect $s)
}

function Close-Session($s) {
    $s.Closing = $true
    if ($s.Pending) { Remove-Session $s 'closed'; return }
    $state = 0; try { $state = $s.Ax.Ocx.Connected } catch { }
    if ($state -ne 0) { try { $s.Ax.Ocx.Disconnect() } catch { Remove-Session $s 'closed' } }
    else { Remove-Session $s 'closed' }
}

function Remove-Session($s, [string]$why) {
    if (-not $script:Sessions.Contains($s)) { return }
    [void]$script:Sessions.Remove($s)
    Stop-Tunnel $s
    $ws = $s.Ws
    [void]$ws.Tiles.Remove($s)
    if ($ws.Focused -eq $s) { $ws.Focused = $null }
    try { if ($s.Ax) { $s.Ax.Dispose() } } catch { }
    $ws.Box.Controls.Remove($s.Tile)
    try { $s.Tile.Dispose() } catch { }
    Close-WorkspaceIfEmpty $ws
    Log ("Session to {0} {1}." -f $s.Name, $why)
}

function Watch-Sessions {
    foreach ($s in @($script:Sessions)) {
        if ($s.Pending -eq 'tunnel') {
            if (Test-Listening $s.Port) { $s.Pending = $null; $s.Addr = '127.0.0.1'; if (-not (Start-RdpConnect $s)) { $s.Status.Text = 'Could not start the connection.'; $s.Re.Visible = $true } }
            elseif ($s.Tunnel.HasExited -or (Get-Date) -gt $s.WaitUntil) {
                $tail = Get-LogTail $s.TunnelLog
                Stop-Tunnel $s; $s.Pending = 'failed'
                $s.Status.Text = "Bastion tunnel failed: $tail"; $s.Re.Visible = $true; $s.Other.Visible = $true
                Log ("{0}: Bastion tunnel failed - {1} (full log: {2})" -f $s.Name, $tail, $s.TunnelLog)
            }
            continue
        }
        if ($s.Pending) { continue }
        if (-not $s.Ax) { continue }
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
            $s.Status.Text = "Disconnected: $desc"; $s.Re.Visible = $true; $s.Other.Visible = $true
            Log ("{0}: disconnected - {1}" -f $s.Name, $desc)
        }
        $s.LastState = $state
        if ($s.ResizeAt -and (Get-Date) -gt $s.ResizeAt) {
            $s.ResizeAt = $null
            if ($state -eq 1) {
                $w = [Math]::Max(400, $s.Panel.ClientSize.Width) -band -4
                $h = [Math]::Max(300, $s.Panel.ClientSize.Height) -band -4
                try { $s.Ax.Ocx.UpdateSessionDisplaySettings([uint32]$w, [uint32]$h, [uint32]$w, [uint32]$h, [uint32]0, [uint32]$script:ScalePct, [uint32]100) }
                catch { Try-Do { (Get-Adv $s.Ax.Ocx).SmartSizing = $true } }
            }
        }
    }
}

# ---------------- UI ----------------
Load-Settings
Load-Favs
Load-Prefs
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
[void](New-Btn 'Connection settings...' 120 { Show-LoginSettings })
[void](New-Btn 'Favorite' 80 { foreach ($v in @(Get-SelectedVms)) { Toggle-Fav $v.id.ToLower() }; Fill-Grid })
$sl = New-Object System.Windows.Forms.Label; $sl.Text = 'Search:'; $sl.AutoSize = $true; $sl.Margin = New-Object System.Windows.Forms.Padding(16, 9, 2, 0); $tool.Controls.Add($sl)
$script:SearchBox = New-Object System.Windows.Forms.TextBox; $script:SearchBox.Width = 170; $script:SearchBox.Margin = New-Object System.Windows.Forms.Padding(2, 6, 6, 0); $tool.Controls.Add($script:SearchBox)
$script:FavOnly = New-Object System.Windows.Forms.CheckBox; $script:FavOnly.Text = 'Favorites only'; $script:FavOnly.AutoSize = $true; $script:FavOnly.Margin = New-Object System.Windows.Forms.Padding(6, 8, 6, 0); $tool.Controls.Add($script:FavOnly)
$script:SideBySide = New-Object System.Windows.Forms.CheckBox; $script:SideBySide.Text = 'Open side by side (up to 8 per tab)'
$tip = New-Object System.Windows.Forms.ToolTip; $tip.SetToolTip($script:SideBySide, 'New connections are added to the session tab you used last, up to 8 per tab. Right-click a session tab to merge or split tabs.'); $script:SideBySide.AutoSize = $true; $script:SideBySide.Margin = New-Object System.Windows.Forms.Padding(10, 8, 6, 0); $tool.Controls.Add($script:SideBySide)
$script:SearchBox.add_TextChanged({ Fill-Grid })
$script:FavOnly.add_CheckedChanged({ Fill-Grid })

$script:Tabs = New-Object System.Windows.Forms.TabControl; $script:Tabs.Dock = 'Fill'
$script:Tabs.add_SelectedIndexChanged({ $t = $script:Tabs.SelectedTab; if ($t -and $t.Tag -and $script:Workspaces.Contains($t.Tag)) { $script:LastWorkspace = $t.Tag } })
$script:Tabs.add_MouseUp({ param($sender, $e)
    if ($e.Button -ne 'Right') { return }
    for ($i = 0; $i -lt $sender.TabCount; $i++) {
        if ($sender.GetTabRect($i).Contains($e.Location)) { $ws = $sender.TabPages[$i].Tag; if ($ws -and $script:Workspaces.Contains($ws)) { Show-TabMenu $ws $e.Location }; break }
    }
})
$vmPage = New-Object System.Windows.Forms.TabPage; $vmPage.Text = 'VMs'
$logPage = New-Object System.Windows.Forms.TabPage; $logPage.Text = 'Activity'

$script:Grid = New-Object System.Windows.Forms.DataGridView
$g = $script:Grid
$g.Dock = 'Fill'; $g.ReadOnly = $true; $g.AllowUserToAddRows = $false; $g.AllowUserToDeleteRows = $false
$g.SelectionMode = 'FullRowSelect'; $g.MultiSelect = $true; $g.RowHeadersVisible = $false
$g.AutoSizeColumnsMode = 'Fill'; $g.BackgroundColor = [System.Drawing.Color]::White; $g.BorderStyle = 'None'
foreach ($c in @(@('Fav', 3), @('Name', 14), @('State', 10), @('Sign-in', 8), @('Via', 7), @('IP address', 10), @('OS', 7), @('Size', 11), @('Resource group', 12), @('Region', 8), @('Subscription', 12), @('Azure account', 16))) {
    $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $col.HeaderText = $c[0]; $col.FillWeight = $c[1]; [void]$g.Columns.Add($col)
}
$g.add_CellDoubleClick({ param($sender, $e) if ($e.RowIndex -ge 0 -and $e.ColumnIndex -gt 0) { Connect-Vm } })
$g.add_CellClick({ param($sender, $e)
    if ($e.RowIndex -ge 0 -and $e.ColumnIndex -eq 0) { Toggle-Fav ([string]$sender.Rows[$e.RowIndex].Tag); Fill-Grid }
})
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Connect', $null, { Connect-Vm })
[void]$menu.Items.Add('Connect in a separate window', $null, { Connect-VmSeparate })
[void]$menu.Items.Add('Connect - choose how', $null, { foreach ($v in @(Get-SelectedVms)) { Connect-OneVm $v $false $true } })
[void]$menu.Items.Add('Start', $null, { Invoke-VmAction 'start' 'Start' })
[void]$menu.Items.Add('Stop (deallocate)', $null, { Invoke-VmAction 'deallocate' 'Stop' })
[void]$menu.Items.Add('Restart', $null, { Invoke-VmAction 'restart' 'Restart' })
[void]$menu.Items.Add('Connection settings...', $null, { Show-LoginSettings })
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
    Watch-AutoConnect
    foreach ($x in @($script:ExtProcs)) {
        if ($x.Proc.HasExited) {
            [void]$script:ExtProcs.Remove($x)
            if ($x.Proc.ExitCode -ne 0) { Log ("{0}: Bastion connection ended with an error - {1}" -f $x.Name, (Get-LogTail $x.Log)) }
        }
    }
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
    foreach ($s in @($script:Sessions)) { $s.Closing = $true; try { if ($s.Ax.Ocx.Connected -ne 0) { $s.Ax.Ocx.Disconnect() } } catch { }; Stop-Tunnel $s }
    $pump.Stop(); $auto.Stop()
})

[System.Windows.Forms.Application]::Run($script:Form)
$script:Pool.Close()
