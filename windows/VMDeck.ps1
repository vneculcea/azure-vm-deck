# VM Deck - Azure VMs (through the Azure CLI), VMs on this PC (Hyper-V) and other computers
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
$script:Version = '2.0.0'
trap {
    try { Add-Content -Path (Join-Path $env:LOCALAPPDATA 'VMDeck\error.log') -Value ("{0}  {1}" -f (Get-Date), $_) } catch { }
    [System.Windows.Forms.MessageBox]::Show("VM Deck hit an error:`n`n$_", 'VM Deck', 'OK', 'Error') | Out-Null
    continue
}

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, Microsoft.CSharp -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class DeckNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    public static System.Drawing.Bitmap CaptureWindow(IntPtr hwnd, int w, int h) {
        if (hwnd == IntPtr.Zero || w < 16 || h < 16) return null;
        System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(w, h);
        bool ok;
        using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp)) { IntPtr dc = g.GetHdc(); ok = PrintWindow(hwnd, dc, 2); g.ReleaseHdc(dc); }
        if (!ok) { bmp.Dispose(); return null; }
        return bmp;
    }
    public static bool IsBlank(System.Drawing.Bitmap b) {
        int lit = 0;
        for (int i = 1; i < 10; i++) for (int j = 1; j < 10; j++) {
            System.Drawing.Color c = b.GetPixel(b.Width * i / 10, b.Height * j / 10);
            if (c.R + c.G + c.B > 40) lit++;
        }
        return lit < 3;
    }
    public static System.Drawing.Bitmap Thumbnail(System.Drawing.Bitmap src, int maxW) {
        int w = Math.Min(maxW, src.Width); int h = Math.Max(1, src.Height * w / src.Width);
        System.Drawing.Bitmap t = new System.Drawing.Bitmap(w, h);
        using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(t)) { g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic; g.DrawImage(src, 0, 0, w, h); }
        return t;
    }
}

[ComImport, Guid("336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
public interface IMsTscAxEvents {
    [DispId(1)] void OnConnecting();
    [DispId(2)] void OnConnected();
    [DispId(3)] void OnLoginComplete();
    [DispId(4)] void OnDisconnected(int discReason);
    [DispId(5)] void OnEnterFullScreenMode();
    [DispId(6)] void OnLeaveFullScreenMode();
}

[ClassInterface(ClassInterfaceType.None)]
public class DeckRdpSink : IMsTscAxEvents {
    public volatile int Reason;
    public volatile bool LoggedOn;
    public void OnConnecting() { }
    public void OnConnected() { }
    public void OnLoginComplete() { LoggedOn = true; }
    public void OnDisconnected(int discReason) { Reason = discReason; }
    public volatile bool InFullScreen;
    public volatile bool FullScreenChanged;
    public void OnEnterFullScreenMode() { InFullScreen = true; FullScreenChanged = true; }
    public void OnLeaveFullScreenMode() { InFullScreen = false; FullScreenChanged = true; }
}

[ComImport, Guid("302D8188-0052-4807-806A-362B628F9AC5"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMsRdpExtendedSettings {
    void put_Property([MarshalAs(UnmanagedType.BStr)] string name, [In] ref object value);
    [return: MarshalAs(UnmanagedType.Struct)] object get_Property([MarshalAs(UnmanagedType.BStr)] string name);
}

// Writes a folder to an ISO file with Windows' own disc-image component
public static class DeckIso {
    public static void Create(string folder, string isoPath, string label) {
        dynamic image = Activator.CreateInstance(Type.GetTypeFromProgID("IMAPI2FS.MsftFileSystemImage"));
        image.FileSystemsToCreate = 3;
        image.VolumeName = label;
        image.Root.AddTree(folder, false);
        dynamic result = image.CreateResultImage();
        System.Runtime.InteropServices.ComTypes.IStream s = (System.Runtime.InteropServices.ComTypes.IStream)result.ImageStream;
        long left = (long)result.BlockSize * (long)result.TotalBlocks;
        byte[] buf = new byte[65536];
        IntPtr n = Marshal.AllocHGlobal(4);
        try {
            using (System.IO.FileStream f = System.IO.File.Create(isoPath)) {
                while (left > 0) {
                    s.Read(buf, (int)Math.Min(buf.Length, left), n);
                    int got = Marshal.ReadInt32(n);
                    if (got <= 0) throw new System.IO.EndOfStreamException("The disc image ended early.");
                    f.Write(buf, 0, got); left -= got;
                }
            }
        } finally { Marshal.FreeHGlobal(n); Marshal.ReleaseComObject(s); }
    }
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
$script:AppDir   = Join-Path $env:LOCALAPPDATA 'VMDeck'
# Versions before 2.0 kept settings and saved passwords in another folder: take it over once
$oldDir = Join-Path $env:LOCALAPPDATA 'AzureVmDeck'
if (-not (Test-Path -LiteralPath $script:AppDir) -and (Test-Path -LiteralPath $oldDir)) {
    try { [IO.Directory]::Move($oldDir, $script:AppDir) } catch { $script:AppDir = $oldDir }      # in use: try again next time
}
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
$script:Update = $null
$script:Others = [ordered]@{}
$script:CompPath = Join-Path $script:AppDir 'computers.json'
$script:Computers = New-Object System.Collections.ArrayList
$script:VmsPath = Join-Path $script:AppDir 'vms.json'
$script:LocalList = New-Object System.Collections.ArrayList
$script:Locals = [ordered]@{}
$script:LocalState = @{}
$script:LocalPolling = $false
$script:LocalNext = [datetime]::MinValue
$script:LocalErr = ''
$script:LocalLoadErr = ''
$script:LocalStamp = 0
$script:HvSetup = $null
$script:PendingState = @{}
$script:NoQuitPrompt = $false
$script:UpdateRepo = 'vneculcea/vm-deck'
$script:RunVersion = if ($env:VMDECK_FAKE_VERSION) { $env:VMDECK_FAKE_VERSION } else { $script:Version }
$script:PrefPath = Join-Path $script:AppDir 'prefs.json'
$script:Prefs = @{ HideBastionWindowNotice = $false; UpdateFeedUrl = ''; SkipVersion = '' }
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
    [void]$ps.AddScript($Work.ToString(), $true).AddArgument($Arg)
    $h = $ps.BeginInvoke()
    [void]$script:Jobs.Add([pscustomobject]@{ PS = $ps; H = $h; Done = $Done; Ctx = $Ctx })
}

function Load-Settings {
    $script:Settings = @{}
    if (Test-Path $script:SetPath) {
        try {
            $o = Get-Content -Raw -Path $script:SetPath | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) {
                $script:Settings[$p.Name] = @{ Auth = $p.Value.Auth; User = $p.Value.User; Host = $p.Value.Host; Route = $(if ($p.Value.Route -and $p.Value.Route -ne 'Auto') { $p.Value.Route } else { 'Ask' }); Bastion = [string]$p.Value.Bastion; SshAuth = [string]$p.Value.SshAuth; KeyFile = [string]$p.Value.KeyFile }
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
    return @{ Auth = $auth; User = ''; Host = ''; Route = 'Ask'; Bastion = ''; SshAuth = ''; KeyFile = '' }
}

function Get-RouteLabel($login) {
    if ($login.Host) { return 'Custom address' }
    switch ($login.Route) { 'Bastion' { 'Bastion' } 'Direct' { 'Public IP' } 'Private' { 'Private IP' } default { 'Auto' } }
}

function Load-Prefs {
    if (Test-Path $script:PrefPath) { try { $o = Get-Content -Raw $script:PrefPath | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $script:Prefs[$p.Name] = $p.Value } } catch { } }
}
function Save-Prefs { $script:Prefs | ConvertTo-Json | Set-Content -Path $script:PrefPath -Encoding UTF8 }

function Get-Entry($key) {
    if (-not $key) { return $null }
    if ($script:Vms.Contains($key)) { return $script:Vms[$key] }
    if ($script:Locals.Contains($key)) { return $script:Locals[$key] }
    if ($script:Others.Contains($key)) { return $script:Others[$key] }
    return $null
}

# ---------------- Other computers (added by hand: RDP, SSH or VNC) ----------------
function Load-Computers {
    $script:Computers = New-Object System.Collections.ArrayList
    if (Test-Path $script:CompPath) {
        try {
            foreach ($o in @((Get-Content -Raw $script:CompPath | ConvertFrom-Json) | ForEach-Object { $_ })) {
                [void]$script:Computers.Add([pscustomobject]@{ id = [string]$o.id; name = [string]$o.name; address = [string]$o.address; port = [int]$o.port
                                                               type = [string]$o.type; user = [string]$o.user; sshAuth = [string]$o.sshAuth; keyFile = [string]$o.keyFile })
            }
        } catch { }
    }
    Build-Others
}
function Save-Computers { ConvertTo-Json -InputObject @($script:Computers) -Depth 4 | Set-Content -Path $script:CompPath -Encoding UTF8; Build-Others }
function Build-Others {
    $script:Others = [ordered]@{}
    foreach ($e in $script:Computers) {
        $os = switch ($e.type) { 'VNC' { 'VNC' } 'SSH' { 'SSH' } default { 'Remote Desktop' } }
        $script:Others["other:$($e.id)"] = [pscustomobject]@{ id = "other:$($e.id)"; name = $e.name; IsOther = $true; Entry = $e; power = 'VM running'; os = $os
            pip = $e.address; priv = ''; size = ''; rg = ''; loc = ''; subName = 'Other computers'; user = ''; comp = ''; nic = ''; ext = @() }
    }
}

function Edit-Computer($e) {
    $isNew = -not $e
    $f = New-Dialog $(if ($isNew) { 'Add a computer' } else { "Edit $($e.name)" }) 504 400
    $types = [ordered]@{ 'RDP' = 'Remote Desktop (Windows PCs and servers)'; 'SSH' = 'SSH (Linux, Mac Remote Login, network devices)'; 'VNC' = 'VNC (Mac Screen Sharing, Raspberry Pi, Linux desktops)' }
    $defPort = @{ RDP = 3389; SSH = 22; VNC = 5900 }
    $mk = { param($t, $y) $l = New-Object System.Windows.Forms.Label; $l.Text = $t; $l.SetBounds(12, $y + 4, 110, 20); $f.Controls.Add($l) }
    & $mk 'Name:' 12;     $tn = New-Object System.Windows.Forms.TextBox; $tn.SetBounds(130, 12, 360, 24)
    & $mk 'Type:' 46;     $ct = New-Object System.Windows.Forms.ComboBox; $ct.DropDownStyle = 'DropDownList'; $ct.SetBounds(130, 46, 360, 24); foreach ($x in $types.Values) { [void]$ct.Items.Add($x) }
    & $mk 'Address:' 80;  $ta = New-Object System.Windows.Forms.TextBox; $ta.SetBounds(130, 80, 260, 24)
    $lp = New-Object System.Windows.Forms.Label; $lp.Text = 'Port:'; $lp.SetBounds(398, 84, 36, 20); $tp = New-Object System.Windows.Forms.TextBox; $tp.SetBounds(436, 80, 54, 24)
    & $mk 'Username:' 114; $tu = New-Object System.Windows.Forms.TextBox; $tu.SetBounds(130, 114, 360, 24)
    & $mk 'SSH sign-in:' 148; $cs = New-Object System.Windows.Forms.ComboBox; $cs.DropDownStyle = 'DropDownList'; $cs.SetBounds(130, 148, 150, 24); [void]$cs.Items.AddRange(@('Password', 'SSH key file'))
    $tk = New-Object System.Windows.Forms.TextBox; $tk.SetBounds(286, 148, 140, 24)
    $bk = New-Object System.Windows.Forms.Button; $bk.Text = 'Browse...'; $bk.SetBounds(430, 147, 60, 26)
    $help = New-Object System.Windows.Forms.Label; $help.SetBounds(12, 186, 478, 160)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Save'; $ok.SetBounds(314, 360, 85, 28); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(405, 360, 85, 28); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($tn, $ct, $ta, $lp, $tp, $tu, $cs, $tk, $bk, $help, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    if ($e) { $tn.Text = $e.name; $ta.Text = $e.address; $tp.Text = [string]$e.port; $tu.Text = $e.user; $tk.Text = $e.keyFile; $ct.SelectedIndex = [Math]::Max(0, [array]::IndexOf(@($types.Keys), $e.type)); $cs.SelectedIndex = $(if ($e.sshAuth -eq 'Key') { 1 } else { 0 }) }
    else { $ct.SelectedIndex = 0; $cs.SelectedIndex = 0; $tp.Text = '3389' }
    $script:EditLastType = @($types.Keys)[$ct.SelectedIndex]
    $upd = {
        $k = @($types.Keys)[$ct.SelectedIndex]
        if ($tp.Text -eq [string]$defPort[$script:EditLastType] -or -not $tp.Text) { $tp.Text = [string]$defPort[$k] }
        $script:EditLastType = $k
        $isSsh = ($k -eq 'SSH'); $cs.Enabled = $isSsh; $tk.Enabled = $isSsh -and $cs.SelectedIndex -eq 1; $bk.Enabled = $tk.Enabled
        $tu.Enabled = ($k -ne 'VNC')
        $help.Text = switch ($k) {
            'RDP' { "Windows Pro, Enterprise or Server with Remote Desktop turned on (Settings > System > Remote Desktop). Opens in a tab like Azure VMs. Username is optional - you'll be asked when you connect, and can save the password." }
            'SSH' { "Opens in an SSH console window. For a Mac, turn on System Settings > General > Sharing > Remote Login. With 'SSH key file', pick the private key (for example a .pem file)." }
            'VNC' { "For a Mac: turn on System Settings > General > Sharing > Screen Sharing. Connects with RealVNC Viewer (the app offers to install it), which can sign in with your Mac username and password. Other VNC viewers need 'VNC viewers may control screen with password' turned on (click the (i) next to Screen Sharing).`n`nTo reach a computer at home from anywhere, install Tailscale on both computers and use the Mac's Tailscale address (100.x.x.x)." }
        }
    }
    $ct.add_SelectedIndexChanged($upd); $cs.add_SelectedIndexChanged($upd); & $upd
    $bk.add_Click({ $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Title = 'Choose your SSH private key'; $d.Filter = 'Key files|*.pem;*.key;id_*;*.ppk|All files|*.*'; if ($d.ShowDialog() -eq 'OK') { $tk.Text = $d.FileName } })
    while ($true) {
        if ($f.ShowDialog($script:Form) -ne 'OK') { return }
        $port = 0
        if (-not $tn.Text.Trim() -or -not $ta.Text.Trim() -or -not [int]::TryParse($tp.Text.Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            [System.Windows.Forms.MessageBox]::Show('Enter a name, an address and a port between 1 and 65535.', 'VM Deck') | Out-Null; continue
        }
        break
    }
    if ($isNew) { $e = [pscustomobject]@{ id = [guid]::NewGuid().ToString('N'); name = ''; address = ''; port = 0; type = ''; user = ''; sshAuth = ''; keyFile = '' }; [void]$script:Computers.Add($e) }
    $e.name = $tn.Text.Trim(); $e.address = $ta.Text.Trim(); $e.port = $port; $e.type = @($types.Keys)[$ct.SelectedIndex]; $e.user = $tu.Text.Trim()
    $e.sshAuth = $(if ($e.type -eq 'SSH') { if ($cs.SelectedIndex -eq 1) { 'Key' } else { 'Password' } } else { '' }); $e.keyFile = $tk.Text.Trim()
    Save-Computers; Fill-Grid
    Log ("{0} {1}." -f $e.name, $(if ($isNew) { 'added to Other computers' } else { 'updated' }))
}

function Remove-Computers {
    $sel = @(Get-SelectedVms | Where-Object { $_.IsOther })
    if ($sel.Count -eq 0) { Log 'Select a computer under Other computers first.'; return }
    if ([System.Windows.Forms.MessageBox]::Show("Remove $(($sel | ForEach-Object { $_.name }) -join ', ') from Other computers?", 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    foreach ($x in $sel) { [void]$script:Computers.Remove($x.Entry); Remove-Cred $x.id.ToLower() }
    Save-Computers; Fill-Grid
}

function Find-VncViewer {
    foreach ($p in @("$env:ProgramFiles\RealVNC\VNC Viewer\vncviewer.exe", "${env:ProgramFiles(x86)}\RealVNC\VNC Viewer\vncviewer.exe", "$env:ProgramFiles\RealVNC\RealVNC Viewer\vncviewer.exe",
                     "$env:ProgramFiles\TigerVNC\vncviewer.exe", "$env:ProgramFiles\TigerVNC Viewer\vncviewer.exe", "$env:ProgramFiles\uvnc bvba\UltraVNC\vncviewer.exe", "$env:ProgramFiles\TightVNC\tvnviewer.exe")) {
        if ($p -and (Test-Path $p)) { return $p }
    }
    $g = Get-Command vncviewer.exe -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Start-Vnc($v) {
    $e = $v.Entry
    $viewer = Find-VncViewer
    if (-not $viewer) {
        if ([System.Windows.Forms.MessageBox]::Show("Connecting to $($v.name) needs a VNC viewer. Install RealVNC Viewer (free) now? Windows may ask for admin rights.`n`nConnect again once it finishes.", 'VM Deck', 'YesNo', 'Question') -eq 'Yes') {
            Start-Process powershell.exe -ArgumentList '-NoProfile -Command winget install --exact --id RealVNC.VNCViewer --accept-source-agreements --accept-package-agreements; Read-Host Done - press Enter to close'
        }
        return
    }
    $target = if ($e.port -and $e.port -ne 5900) { "$($e.address)::$($e.port)" } else { $e.address }
    Start-Process $viewer -ArgumentList $target
    Log ("Opened {0} ({1}) in {2}." -f $v.name, $target, [IO.Path]::GetFileNameWithoutExtension($viewer))
}

function Connect-Other($v, [bool]$separate) {
    $e = $v.Entry
    switch ($e.type) {
        'VNC' { Start-Vnc $v }
        'SSH' {
            $login = @{ Auth = 'SSH'; User = $e.user; SshAuth = $e.sshAuth; KeyFile = $e.keyFile; Route = 'Direct'; Host = '' }
            $login = Ensure-SshLogin $v $login $false
            if ($login) { Connect-Ssh $v $login 'Direct' $e.address ([int]$e.port) }
        }
        default {
            $login = @{ Auth = 'Other'; User = $e.user; Host = ''; Route = 'Direct'; Bastion = '' }
            $clsid = Get-RdpClsid
            $addrp = if ($e.port -and $e.port -ne 3389) { "$($e.address):$($e.port)" } else { $e.address }
            if ($separate -or -not $clsid) { Connect-External $v $login $addrp; return }
            $creds = Get-Creds $v $login
            if (-not $creds) { return }
            Open-Session $v $login $e.address $creds $clsid $null ([int]$e.port)
        }
    }
}

# ---------------- VMs on this PC (Hyper-V) ----------------
# VM Deck only lists and changes the VMs it created. They are kept in vms.json by their Hyper-V id.
function Load-Locals {
    $script:LocalList = New-Object System.Collections.ArrayList
    if (Test-Path $script:VmsPath) {
        try {
            foreach ($o in @((Get-Content -Raw $script:VmsPath | ConvertFrom-Json) | ForEach-Object { $_ })) {
                [void]$script:LocalList.Add([pscustomobject]@{ id = [string]$o.id; name = [string]$o.name; windows = [bool]$o.windows; iso = [string]$o.iso
                                                               cpu = [int]$o.cpu; memoryGB = [int]$o.memoryGB; diskGB = [int]$o.diskGB; dir = [string]$o.dir })
            }
        } catch {
            # Keep the unreadable file: saving a new list would otherwise lose track of the VMs
            $script:LocalLoadErr = "Could not read the list of VMs on this PC: $($_.Exception.Message) (kept as vms.json.bad)"
            Copy-Item $script:VmsPath "$($script:VmsPath).bad" -Force -ErrorAction SilentlyContinue
        }
    }
    Build-Locals
}
function Save-Locals { ConvertTo-Json -InputObject @($script:LocalList) -Depth 4 | Set-Content -Path $script:VmsPath -Encoding UTF8; Build-Locals }
function Build-Locals {
    $script:Locals = [ordered]@{}
    foreach ($e in $script:LocalList) {
        $state = [string]$script:LocalState[$e.id]
        $power = switch ($state) { '' { 'VM unknown' } 'Running' { 'VM running' } 'Off' { 'VM stopped' } default { 'VM ' + $state.ToLower() } }
        $key = "local:$($e.id)".ToLower()
        $script:Locals[$key] = [pscustomobject]@{ id = $key; name = $e.name; IsLocal = $true; Entry = $e; power = $power; os = $(if ($e.windows) { 'Windows' } else { 'Linux' })
            pip = ''; priv = ''; size = "$($e.cpu) cores, $($e.memoryGB) GB"; rg = ''; loc = ''; subName = 'This PC'; user = 'Hyper-V'; comp = ''; nic = ''; ext = @() }
    }
}

# Every Hyper-V operation runs in the background through this one script
$script:HvWork = {
    param($a)
    $ErrorActionPreference = 'Stop'
    function Get-Keyboard([string]$id) { Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_Keyboard -Filter "SystemName='$id'" }
    try {
        Import-Module Hyper-V
        switch ($a.Op) {
            'state' {
                $all = @{}; foreach ($m in @(Get-VM)) { $all[$m.Id.ToString()] = [string]$m.State }
                $r = @{}; foreach ($id in @($a.Ids)) { $r[$id] = $(if ($all.ContainsKey($id)) { $all[$id] } else { 'missing' }) }
                return @{ States = $r }
            }
            'create' {
                $vm = $null
                New-Item -ItemType Directory -Path $a.Dir | Out-Null      # fails if it exists, so the cleanup below only removes what was made here
                try {
                    $disk = Join-Path $a.Dir 'disk.vhdx'
                    New-VHD -Path $disk -SizeBytes ([int64]$a.DiskGB * 1GB) -Dynamic | Out-Null
                    $vm = New-VM -Name $a.Name -Generation 2 -MemoryStartupBytes ([int64]$a.MemoryGB * 1GB) -Path $a.Dir -VHDPath $disk
                    Set-VM -VM $vm -ProcessorCount $a.Cpu -StaticMemory -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
                    # 'Default Switch' has a fixed id but a translated name
                    $sw = Get-VMSwitch -Id 'c08cb7b8-9b3c-408e-8e30-5e16a3aeb444' -ErrorAction SilentlyContinue
                    if (-not $sw) { $sw = Get-VMSwitch -SwitchType External -ErrorAction SilentlyContinue | Select-Object -First 1 }
                    if ($sw) { Get-VMNetworkAdapter -VM $vm | Connect-VMNetworkAdapter -VMSwitch $sw }
                    Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate $(if ($a.Windows) { 'MicrosoftWindows' } else { 'MicrosoftUEFICertificateAuthority' })
                    $dvd = Add-VMDvdDrive -VM $vm -Path $a.Iso -Passthru
                    if ($a.Windows) {
                        Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
                        Enable-VMTPM -VM $vm
                        # A second disc that Windows setup reads by itself; it turns on Remote Desktop
                        $src = Join-Path $a.Dir 'setup'; New-Item -ItemType Directory -Path $src | Out-Null
                        [IO.File]::WriteAllText((Join-Path $src 'Autounattend.xml'), $a.Answer, (New-Object Text.UTF8Encoding($false)))
                        $iso = Join-Path $a.Dir 'setup.iso'
                        # Windows' disc-image component can refuse for a moment while another program uses it
                        for ($try = 1; ; $try++) { try { [DeckIso]::Create($src, $iso, 'VMDECK'); break } catch { if ($try -ge 6) { throw }; Start-Sleep -Milliseconds (300 * $try) } }
                        Remove-Item $src -Recurse -Force
                        Add-VMDvdDrive -VM $vm -Path $iso
                    }
                    Set-VMFirmware -VM $vm -FirstBootDevice $dvd
                    return @{ Id = $vm.Id.ToString(); NoNetwork = (-not $sw) }
                } catch {
                    $why = $_
                    if ($vm) { try { Remove-VM -VM $vm -Force } catch { } }
                    Remove-Item $a.Dir -Recurse -Force -ErrorAction SilentlyContinue
                    throw $why
                }
            }
            'start' {
                $vm = Get-VM -Id $a.Id
                $blank = $true
                $disk = Join-Path $a.Dir 'disk.vhdx'
                if (Test-Path $disk) { $blank = ((Get-Item $disk).Length -lt 50MB) }      # nothing installed yet
                if ($vm.State -eq 'Paused') { Resume-VM -VM $vm }
                elseif ($vm.State -ne 'Running') {
                    if ($vm.State -eq 'Off') {
                        # A missing disc image would stop the VM from starting
                        foreach ($d in @(Get-VMDvdDrive -VM $vm)) { if ($d.Path -and -not (Test-Path $d.Path)) { Set-VMDvdDrive -VMDvdDrive $d -Path $null } }
                        if (-not $blank) {
                            $order = @((Get-VMFirmware -VM $vm).BootOrder)
                            $dvd = @($order | Where-Object { $_.Device -and $_.Device.GetType().Name -eq 'DvdDrive' })
                            if ($dvd.Count) { Set-VMFirmware -VM $vm -BootOrder (@($order | Where-Object { $dvd -notcontains $_ }) + $dvd) }
                        }
                    }
                    Start-VM -VM $vm
                }
                return @{ Blank = $blank }
            }
            'presskey' {
                # Windows' disc only starts if a key is pressed in its first seconds, so do that for the user
                for ($i = 0; $i -lt 14; $i++) {
                    try { Get-Keyboard $a.Id | Invoke-CimMethod -MethodName TypeKey -Arguments @{ keyCode = [uint32]13 } | Out-Null } catch { }
                    Start-Sleep -Milliseconds 600
                }
                return @{ Ok = $true }
            }
            'shutdown' { Stop-VM -VM (Get-VM -Id $a.Id) -Force -Confirm:$false; return @{ Ok = $true } }
            'restart'  { Restart-VM -VM (Get-VM -Id $a.Id) -Force -Confirm:$false; return @{ Ok = $true } }
            'off'      { Stop-VM -VM (Get-VM -Id $a.Id) -TurnOff -Force -Confirm:$false; return @{ Ok = $true } }
            'delete' {
                $vm = @(Get-VM | Where-Object { $_.Id.ToString() -eq $a.Id })[0]
                if ($vm) {
                    if ($vm.State -ne 'Off') { throw 'The VM has to be shut down first.' }
                    Remove-VM -VM $vm -Force -Confirm:$false
                }
                return @{ Ok = $true }
            }
            'cad' {
                $r = Get-Keyboard $a.Id | Invoke-CimMethod -MethodName TypeCtrlAltDel
                if ($r.ReturnValue -ne 0) { throw "Hyper-V returned code $($r.ReturnValue)." }
                return @{ Ok = $true }
            }
            'rdp' {
                # The address changes when the PC restarts, so it's looked up on every connection
                foreach ($ip in @((Get-VMNetworkAdapter -VM (Get-VM -Id $a.Id)).IPAddresses | Where-Object { $_ -match '^\d+(\.\d+){3}$' -and $_ -notlike '169.254.*' })) {
                    $c = New-Object System.Net.Sockets.TcpClient
                    try { $h = $c.BeginConnect($ip, 3389, $null, $null); if ($h.AsyncWaitHandle.WaitOne(2000)) { $c.EndConnect($h); return @{ Ip = $ip } } } catch { } finally { $c.Close() }
                }
                return @{ Ip = '' }
            }
        }
    } catch { return @{ Error = $_.Exception.Message } }
}
function Start-Hv([hashtable]$Arg, [scriptblock]$Done, $Ctx) { Start-Bg $script:HvWork $Arg $Done $Ctx }

function Get-HvStatus {
    if (-not (Get-Service vmms -ErrorAction SilentlyContinue)) { return 'off' }
    $me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($me.IsInRole((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-578'))) -or $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return 'ok' }
    return 'denied'
}

# Returns true when Hyper-V can be used. Otherwise offers to set it up, which needs admin rights and a restart or sign-out.
function Assert-HyperV {
    $st = Get-HvStatus
    if ($st -eq 'ok') { return $true }
    if ($script:HvSetup) { Log 'Hyper-V is still being set up.'; return $false }
    $edition = ''; try { $edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID } catch { }
    if ($st -eq 'off' -and $edition -like 'Core*') {
        [System.Windows.Forms.MessageBox]::Show("VMs on this PC need Hyper-V, which Windows Home doesn't include. It comes with Windows Pro, Enterprise and Education.", 'VM Deck') | Out-Null
        return $false
    }
    $who = [Security.Principal.WindowsIdentity]::GetCurrent()
    $msg = if ($st -eq 'off') { "VMs on this PC run on Hyper-V, which is part of Windows but isn't turned on.`n`nTurn it on now? This also adds $($who.Name) to the 'Hyper-V Administrators' group, which gives full control of every Hyper-V VM on this PC. Windows asks for admin rights, and the PC has to restart afterwards (you choose when)." }
           else { "Your account isn't allowed to use Hyper-V on this PC.`n`nAdd $($who.Name) to the 'Hyper-V Administrators' group now? It gives full control of every Hyper-V VM on this PC. Windows asks for admin rights, and you have to sign out and back in afterwards." }
    if ([System.Windows.Forms.MessageBox]::Show($msg, 'VM Deck', 'YesNo', 'Question') -ne 'Yes') { return $false }
    $cmd = @"
`$ErrorActionPreference = 'Stop'
try {
    if (-not (Get-Service vmms -ErrorAction SilentlyContinue)) { Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null }
    `$g = Get-LocalGroup -SID 'S-1-5-32-578'
    try { Add-LocalGroupMember -Group `$g -Member '$($who.User.Value)' }
    catch { if (`$_.FullyQualifiedErrorId -notlike 'MemberExists*') { & net.exe localgroup `$g.Name $(Q $who.Name) /add | Out-Null; if (`$LASTEXITCODE -ne 0) { exit 2 } } }
    exit 0
} catch { exit 1 }
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    try {
        $p = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"
        [void]$p.Handle      # keeps the exit code readable
        $script:HvSetup = @{ Proc = $p; Enabling = ($st -eq 'off') }
        Log 'Setting up Hyper-V. This can take a few minutes...'
    } catch { Log 'Hyper-V was not set up (the admin prompt was cancelled).' }
    return $false
}
function Watch-HvSetup {
    if (-not $script:HvSetup -or -not $script:HvSetup.Proc.HasExited) { return }
    $x = $script:HvSetup; $script:HvSetup = $null
    $code = 1; try { $code = $x.Proc.ExitCode } catch { }
    $m = switch ($code) {
        0 { if ($x.Enabling) { 'Hyper-V is turned on. Restart this PC to finish, then create your VM.' } else { 'Done. Sign out of Windows and back in, then create your VM.' } }
        2 { "Hyper-V is turned on, but your account couldn't be added to the 'Hyper-V Administrators' group. Ask your administrator to add it, then restart this PC." }
        default { "Hyper-V couldn't be set up. Your organization may block it, or virtualization may be turned off in the PC's firmware (BIOS/UEFI)." }
    }
    Log $m; [System.Windows.Forms.MessageBox]::Show($m, 'VM Deck') | Out-Null
}

function Watch-Locals {
    if ($script:LocalList.Count -eq 0 -or $script:LocalPolling -or (Get-Date) -lt $script:LocalNext) { return }
    $script:LocalNext = (Get-Date).AddSeconds(4)
    if ((Get-HvStatus) -ne 'ok') { $script:LocalNext = (Get-Date).AddMinutes(1); return }
    $script:LocalPolling = $true
    Start-Hv @{ Op = 'state'; Ids = @($script:LocalList | ForEach-Object { $_.id }) } {
        param($r, $c)
        $script:LocalPolling = $false
        if ($c -ne $script:LocalStamp) { $script:LocalNext = [datetime]::MinValue; return }      # a VM was started or stopped meanwhile, so this answer is out of date
        if ($r.Error) { if ($script:LocalErr -ne $r.Error) { $script:LocalErr = $r.Error; Log ("Could not read the VMs on this PC: " + $r.Error) }; return }
        $script:LocalErr = ''
        $changed = $false
        foreach ($id in @($r.States.Keys)) {
            if ([string]$script:LocalState[$id] -ne $r.States[$id]) { $script:LocalState[$id] = $r.States[$id]; $script:PendingState.Remove("local:$id".ToLower()); $changed = $true }
        }
        if ($changed) { Build-Locals; Fill-Grid }
    } $script:LocalStamp
}
function Set-LocalState($e, [string]$state) { $script:LocalStamp++; $script:LocalState[$e.id] = $state; $script:PendingState.Remove("local:$($e.id)".ToLower()); Build-Locals; Fill-Grid }
function Set-Pending([string]$key, [string]$text) {
    if ($text) { $script:PendingState[$key] = @{ Text = $text; Until = (Get-Date).AddMinutes(10) } } else { $script:PendingState.Remove($key) }
    Fill-Grid
}

function Find-Iso([bool]$windows) {
    # Newest matching image in Downloads, to save looking for it
    try {
        $d = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
        $chip = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64|aarch64' } else { 'x64|amd64|x86_64' }
        $f = Get-ChildItem -LiteralPath $d -Filter *.iso -File -ErrorAction Stop | Where-Object { $_.Name -match $chip -and (($_.Name -match 'win') -eq $windows) } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) { return $f.FullName }
    } catch { }
    return ''
}
function Test-WrongChip([string]$iso) {
    $n = [IO.Path]::GetFileName($iso)
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { return ($n -match 'x64|amd64|x86') }
    return ($n -match 'arm64|aarch64')
}
function Get-SetupAnswer {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
    return @"
<?xml version="1.0" encoding="utf-8"?>
<!-- Turns on Remote Desktop, so the finished VM opens in a VM Deck tab. Everything else is still asked during setup. -->
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="specialize">
    <component name="Microsoft-Windows-TerminalServices-LocalSessionManager" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <fDenyTSConnections>false</fDenyTSConnections>
    </component>
    <component name="Networking-MPSSVC-Svc" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <FirewallGroups>
        <FirewallGroup xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" wcm:action="add" wcm:keyValue="RemoteDesktop">
          <Active>true</Active><Group>@FirewallAPI.dll,-28752</Group><Profile>all</Profile>
        </FirewallGroup>
      </FirewallGroups>
    </component>
  </settings>
</unattend>
"@
}

function New-LocalVm {
    if (-not (Assert-HyperV)) { return }
    $arm = ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64')
    $hostGB = 8; try { $hostGB = [int][Math]::Round((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1GB) } catch { }
    $freeGB = 0; try { $freeGB = [int][Math]::Floor((New-Object IO.DriveInfo([IO.Path]::GetPathRoot($script:AppDir))).AvailableFreeSpace / 1GB) } catch { }
    $f = New-Dialog 'New VM on this PC' 540 392
    $mk = { param($t, $y) $l = New-Object System.Windows.Forms.Label; $l.Text = $t; $l.SetBounds(12, $y + 4, 116, 20); $f.Controls.Add($l) }
    $num = { param($y, $min, $max, $val, $step) $n = New-Object System.Windows.Forms.NumericUpDown; $n.SetBounds(130, $y, 80, 24); $n.Minimum = $min; $n.Maximum = $max; $n.Increment = $step; $n.Value = [Math]::Min($max, [Math]::Max($min, $val)); $n }
    & $mk 'System:' 12;          $cs = New-Object System.Windows.Forms.ComboBox; $cs.DropDownStyle = 'DropDownList'; $cs.SetBounds(130, 12, 180, 24); [void]$cs.Items.AddRange(@('Windows 11', 'Linux')); $cs.SelectedIndex = 0
    & $mk 'Name:' 46;            $tn = New-Object System.Windows.Forms.TextBox; $tn.SetBounds(130, 46, 398, 24)
    & $mk 'Installer image:' 80; $ti = New-Object System.Windows.Forms.TextBox; $ti.SetBounds(130, 80, 316, 24); $ti.Text = Find-Iso $true
    $bi = New-Object System.Windows.Forms.Button; $bi.Text = 'Browse...'; $bi.SetBounds(452, 79, 76, 26)
    $lk = New-Object System.Windows.Forms.LinkLabel; $lk.SetBounds(130, 108, 398, 20)
    & $mk 'Memory (GB):' 134;    $nm = & $num 134 4 ([Math]::Max(4, $hostGB - 8)) 8 1
    & $mk 'Processor cores:' 168; $nc = & $num 168 2 ([Math]::Max(2, [Environment]::ProcessorCount)) 4 1
    & $mk 'Disk (GB):' 202;      $nd = & $num 202 64 1024 64 16
    $go = New-Object System.Windows.Forms.CheckBox; $go.Text = 'Start it now and install'; $go.Checked = $true; $go.SetBounds(130, 236, 300, 22)
    $help = New-Object System.Windows.Forms.Label; $help.SetBounds(12, 264, 516, 80)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Create'; $ok.SetBounds(352, 352, 85, 28); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(443, 352, 85, 28); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($cs, $tn, $ti, $bi, $lk, $nm, $nc, $nd, $go, $help, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    $upd = {
        $w = ($cs.SelectedIndex -eq 0)
        $lk.Text = $(if ($w) { 'Get Windows 11 from Microsoft' } else { 'Get Ubuntu' })
        $help.Text = "This PC has $hostGB GB of memory, and $freeGB GB of disk space free. The disk file starts small and grows as the VM fills up." + $(if ($w) { " Choose Windows 11 Pro in setup; Home can't use Remote Desktop. Windows needs its own license to be activated." } else { '' })
    }
    $cs.add_SelectedIndexChanged({
        $w = ($cs.SelectedIndex -eq 0)
        $nm.Minimum = $(if ($w) { 4 } else { 1 }); $nc.Minimum = $(if ($w) { 2 } else { 1 }); $nd.Minimum = $(if ($w) { 64 } else { 8 })
        $nm.Value = [Math]::Min($nm.Maximum, $(if ($w) { 8 } else { 4 })); $nd.Value = $(if ($w) { 64 } else { 32 })
        $ti.Text = Find-Iso $w
        & $upd
    })
    & $upd
    $lk.add_LinkClicked({ Start-Process $(if ($cs.SelectedIndex -eq 0) { if ($arm) { 'https://www.microsoft.com/software-download/windows11arm64' } else { 'https://www.microsoft.com/software-download/windows11' } } else { if ($arm) { 'https://ubuntu.com/download/desktop/arm64' } else { 'https://ubuntu.com/download/desktop' } }) })
    $bi.add_Click({ $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Title = 'Choose an installer image'; $d.Filter = 'Disc images|*.iso'; if ($d.ShowDialog() -eq 'OK') { $ti.Text = $d.FileName } })
    while ($true) {
        if ($f.ShowDialog($script:Form) -ne 'OK') { return }
        $name = $tn.Text.Trim(); $iso = $ti.Text.Trim().Trim('"')
        $problem = if (-not $name) { 'Give the VM a name.' }
                   elseif (@($script:LocalList | Where-Object { $_.name -eq $name }).Count) { 'A VM on this PC already has that name.' }
                   elseif ($iso -notlike '*.iso' -or -not (Test-Path -LiteralPath $iso -PathType Leaf)) { 'Choose the installer image (ISO) to install from.' }
                   elseif (Test-WrongChip $iso) { if ($arm) { 'That image is for Intel and AMD PCs. This PC needs the ARM64 version.' } else { 'That image is for ARM PCs. This PC needs the x64 version.' } }
        if (-not $problem) { break }
        [System.Windows.Forms.MessageBox]::Show($problem, 'VM Deck') | Out-Null
    }
    $e = [pscustomobject]@{ id = ''; name = $name; windows = ($cs.SelectedIndex -eq 0); iso = $iso; cpu = [int]$nc.Value; memoryGB = [int]$nm.Value; diskGB = [int]$nd.Value
                            dir = (Join-Path $script:AppDir ('vms\' + [guid]::NewGuid().ToString('N').Substring(0, 8))) }
    Log "Creating $name on this PC..."
    Start-Hv @{ Op = 'create'; Name = $name; Windows = $e.windows; Iso = $iso; Cpu = $e.cpu; MemoryGB = $e.memoryGB; DiskGB = $e.diskGB; Dir = $e.dir; Answer = (Get-SetupAnswer) } {
        param($r, $c)
        if ($r.Error) { Log ("Could not create {0}: {1}" -f $c.E.name, $r.Error); [System.Windows.Forms.MessageBox]::Show("Could not create $($c.E.name).`n`n$($r.Error)", 'VM Deck', 'OK', 'Warning') | Out-Null; return }
        $c.E.id = $r.Id
        $script:LocalState[$r.Id] = 'Off'
        [void]$script:LocalList.Add($c.E); Save-Locals; Fill-Grid
        Log ("{0} was created.{1}" -f $c.E.name, $(if ($r.NoNetwork) { ' No Hyper-V network switch was found, so it has no network yet.' } else { '' }))
        if ($c.Start) { Start-Local $c.E $true $false }
    } @{ E = $e; Start = $go.Checked }
}

function Start-Local($e, [bool]$open, [bool]$separate) {
    $key = "local:$($e.id)".ToLower()
    if ($script:PendingState.ContainsKey($key)) { Log "$($e.name) is busy - try again in a moment."; return }
    if (-not (Assert-HyperV)) { return }
    Set-Pending $key 'starting'; Log "Starting $($e.name)..."
    Start-Hv @{ Op = 'start'; Id = $e.id; Dir = $e.dir } {
        param($r, $c)
        if ($r.Error) { Set-Pending $c.Key ''; Log ("{0}: {1}" -f $c.E.name, $r.Error); [System.Windows.Forms.MessageBox]::Show("Could not start $($c.E.name).`n`n$($r.Error)", 'VM Deck', 'OK', 'Warning') | Out-Null; return }
        Set-LocalState $c.E 'Running'
        $installing = $r.Blank -and $c.E.iso
        Log ("{0} is running.{1}" -f $c.E.name, $(if ($installing) { ' Follow the installer on its screen.' } else { '' }))
        if ($installing -and $c.E.windows) { Start-Hv @{ Op = 'presskey'; Id = $c.E.id } { param($r2, $c2) } $null }
        if ($c.Open) { Open-Console $script:Locals[$c.Key] $c.Separate }
    } @{ E = $e; Key = $key; Open = $open; Separate = $separate }
}

function Invoke-LocalPower([string]$verb, $list) {
    $label = switch ($verb) { 'start' { 'Start' } 'restart' { 'Restart' } 'off' { 'Force off' } default { 'Shut down' } }
    if ($verb -eq 'start') {
        foreach ($v in $list) { if ($v.power -eq 'VM running') { Log "$($v.name) is already running." } else { Start-Local $v.Entry $false $false } }
        return
    }
    if (-not (Assert-HyperV)) { return }
    $on = @($list | Where-Object { $_.power -eq 'VM running' })
    if ($on.Count -eq 0) { Log "$label only applies to running VMs."; return }
    $names = ($on | ForEach-Object { $_.name }) -join ', '
    $warn = switch ($verb) { 'restart' { 'This is an immediate restart. Unsaved work in the VM is lost.' } 'off' { 'This is like pulling the plug. Unsaved work in the VM is lost.' } default { 'Open sessions to it end, and apps in the VM are closed even if they have unsaved work.' } }
    if ([System.Windows.Forms.MessageBox]::Show("${label}: $names ?`n`n$warn", 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    foreach ($v in $on) {
        Set-Pending $v.id $(switch ($verb) { 'restart' { 'restarting' } 'off' { 'turning off' } default { 'shutting down' } })
        Log "$label $($v.name)..."
        Start-Hv @{ Op = $verb; Id = $v.Entry.id } {
            param($r, $c)
            Set-Pending $c.Key ''
            if ($r.Error) { Log ("{0}: {1} failed - {2}{3}" -f $c.E.name, $c.Label, $r.Error, $(if ($c.Verb -eq 'shutdown') { ' Shut it down from inside, or right-click it and choose Force off.' } else { '' })); return }
            if ($c.Verb -eq 'restart') { Log "$($c.E.name) is restarting." } else { Set-LocalState $c.E 'Off'; Log "$($c.E.name) is off." }
        } @{ E = $v.Entry; Key = $v.id; Verb = $verb; Label = $label }
    }
}

function Remove-LocalVms {
    $sel = @(Get-SelectedVms | Where-Object { $_.IsLocal })
    if ($sel.Count -eq 0) { Log 'Select a VM on this PC first.'; return }
    if (-not (Assert-HyperV)) { return }
    if (@($sel | Where-Object { $_.power -notin @('VM stopped', 'VM missing') }).Count) { [System.Windows.Forms.MessageBox]::Show('Shut down the VM before deleting it.', 'VM Deck') | Out-Null; return }
    $names = ($sel | ForEach-Object { $_.name }) -join ', '
    if ([System.Windows.Forms.MessageBox]::Show("Delete $names ?`n`nThe VM is removed from Hyper-V and its files, including its disk, move to the Recycle Bin. If they are too large for the Recycle Bin, Windows asks before deleting them for good.", 'VM Deck', 'OKCancel', 'Warning', 'Button2') -ne 'OK') { return }
    foreach ($v in $sel) {
        foreach ($s in @($script:Sessions | Where-Object { $_.Vm.id -eq $v.id })) { Close-Session $s }
        Start-Hv @{ Op = 'delete'; Id = $v.Entry.id } {
            param($r, $c)
            if ($r.Error) { Log ("Could not delete {0}: {1}" -f $c.name, $r.Error); return }
            [void]$script:LocalList.Remove($c.Entry); $script:LocalState.Remove($c.Entry.id); [void]$script:Favs.Remove($c.id); Save-Favs; Save-Locals; Remove-Cred $c.id; Fill-Grid
            $dir = $c.Entry.dir
            # Only ever remove a folder this app made
            if (-not $dir -or (Split-Path $dir -Parent) -ne (Join-Path $script:AppDir 'vms') -or -not (Test-Path -LiteralPath $dir)) { Log "$($c.name) was deleted."; return }
            try {
                # Give the folder the VM's name, so it's recognizable in the Recycle Bin
                $named = Join-Path (Split-Path $dir -Parent) ((($c.name -replace '[\\/:*?"<>|]', '-').TrimEnd('. ')) + ' (VM Deck ' + (Split-Path $dir -Leaf) + ')')
                try { Rename-Item -LiteralPath $dir -NewName (Split-Path $named -Leaf) -ErrorAction Stop; $dir = $named } catch { }
                Add-Type -AssemblyName Microsoft.VisualBasic
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($dir, 'AllDialogs', 'SendToRecycleBin')
                Log "$($c.name) was moved to the Recycle Bin."
            } catch { Log ("{0} was removed from Hyper-V, but its files are still in {1} ({2})" -f $c.name, $dir, $_.Exception.Message) }
        } $v
    }
}

# Remote Desktop when the VM is ready for it (it resizes and shares the clipboard); otherwise the VM's own screen
function Connect-Local($v, [bool]$separate) {
    if ($v.power -ne 'VM running') { Start-Local $v.Entry $true $separate; return }
    if (-not (Assert-HyperV)) { return }
    if (-not $v.Entry.windows) { Open-Console $v $separate; return }
    Log "Checking whether $($v.name) is ready for Remote Desktop..."
    Start-Hv @{ Op = 'rdp'; Id = $v.Entry.id } {
        param($r, $c)
        if (-not $r.Ip) { Log "$($c.Vm.name) isn't ready for Remote Desktop yet, so this is its own screen."; Open-Console $c.Vm $c.Separate; return }
        $login = @{ Auth = 'Other'; User = ''; Host = ''; Route = 'Direct'; Bastion = '' }
        $clsid = Get-RdpClsid
        if ($c.Separate -or -not $clsid) { Connect-External $c.Vm $login $r.Ip; return }
        $creds = Get-Creds $c.Vm $login
        if ($creds) { Open-Session $c.Vm $login $r.Ip $creds $clsid $null }
    } @{ Vm = $v; Separate = $separate }
}
function Open-HvWindow($v) {
    try { Start-Process vmconnect.exe -ArgumentList "localhost -G $($v.Entry.id)"; Log "Opened $($v.name) in a Hyper-V window." }
    catch { Log ("Could not open the Hyper-V window: " + $_.Exception.Message) }
}
function Open-Console($v, [bool]$separate) {
    if (-not $v) { return }
    $clsid = Get-RdpClsid
    if ($separate -or -not $clsid) { Open-HvWindow $v; return }
    $s = @($script:Sessions | Where-Object { $_.Vm.id -eq $v.id -and $_.Login.Auth -eq 'Console' -and -not $_.Closing })[0]
    if ($s) { Show-Session $s; if ($s.LastState -eq 0) { [void](Start-RdpConnect $s) }; return }
    Open-Session $v @{ Auth = 'Console'; User = ''; Host = ''; Route = 'Direct'; Bastion = '' } 'localhost' $null $clsid $null 2179
}

# ---------------- SSH ----------------
function Q([string]$x) { return "'" + ($x -replace "'", "''") + "'" }

function Start-Console([string]$title, [string]$cmd) {
    $full = "`$Host.UI.RawUI.WindowTitle = $(Q $title)`r`n$cmd"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($full))
    Start-Process powershell.exe -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"
}

function Show-SshPrompt($v, $login, [bool]$allowEntra) {
    $f = New-Dialog "SSH sign-in - $($v.name)" 470 260
    $l1 = New-Object System.Windows.Forms.Label; $l1.Text = 'Username:'; $l1.SetBounds(12, 16, 90, 20)
    $tu = New-Object System.Windows.Forms.TextBox; $tu.Text = $login.User; $tu.SetBounds(110, 12, 348, 24)
    $r1 = New-Object System.Windows.Forms.RadioButton; $r1.Text = 'Password (typed in the SSH window)'; $r1.SetBounds(12, 50, 440, 22)
    $r2 = New-Object System.Windows.Forms.RadioButton; $r2.Text = 'SSH key file:'; $r2.SetBounds(12, 78, 110, 22)
    $tk = New-Object System.Windows.Forms.TextBox; $tk.Text = $login.KeyFile; $tk.SetBounds(124, 78, 264, 24)
    $bk = New-Object System.Windows.Forms.Button; $bk.Text = 'Browse...'; $bk.SetBounds(392, 77, 66, 26)
    $r3 = New-Object System.Windows.Forms.RadioButton; $r3.Text = 'Microsoft Entra ID (VM has Entra sign-in for Linux turned on)'; $r3.SetBounds(12, 108, 440, 22); $r3.Visible = $allowEntra
    $cr = New-Object System.Windows.Forms.CheckBox; $cr.Text = 'Remember for this machine'; $cr.Checked = $true; $cr.SetBounds(12, 146, 300, 22)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Connect'; $ok.SetBounds(282, 214, 85, 30); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(373, 214, 85, 30); $ca.DialogResult = 'Cancel'
    switch ($login.SshAuth) { 'Key' { $r2.Checked = $true } 'Entra' { if ($allowEntra) { $r3.Checked = $true } else { $r1.Checked = $true } } default { $r1.Checked = $true } }
    $bk.add_Click({ $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Title = 'Choose your SSH private key'; $d.Filter = 'Key files|*.pem;*.key;id_*|All files|*.*'; if ($d.ShowDialog() -eq 'OK') { $tk.Text = $d.FileName; $r2.Checked = $true } })
    $f.Controls.AddRange(@($l1, $tu, $r1, $r2, $tk, $bk, $r3, $cr, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    while ($true) {
        if ($f.ShowDialog($script:Form) -ne 'OK') { return $null }
        $auth = if ($r2.Checked) { 'Key' } elseif ($r3.Checked) { 'Entra' } else { 'Password' }
        if ($auth -ne 'Entra' -and -not $tu.Text.Trim()) { [System.Windows.Forms.MessageBox]::Show('Enter the username to sign in with.', 'VM Deck') | Out-Null; continue }
        if ($auth -eq 'Key' -and -not (Test-Path $tk.Text.Trim())) { [System.Windows.Forms.MessageBox]::Show('Choose an SSH key file that exists.', 'VM Deck') | Out-Null; continue }
        return @{ User = $tu.Text.Trim(); SshAuth = $auth; KeyFile = $tk.Text.Trim(); Remember = $cr.Checked }
    }
}

function Ensure-SshLogin($v, $login, [bool]$force) {
    $ready = ($login.SshAuth -eq 'Entra' -and -not $v.IsOther) -or ($login.User -and ($login.SshAuth -eq 'Password' -or ($login.SshAuth -eq 'Key' -and $login.KeyFile -and (Test-Path $login.KeyFile))))
    if ($ready -and -not $force) { return $login }
    $p = Show-SshPrompt $v $login (-not $v.IsOther)
    if (-not $p) { return $null }
    $login.User = $p.User; $login.SshAuth = $p.SshAuth; $login.KeyFile = $p.KeyFile
    if ($p.Remember) {
        if ($v.IsOther) { $v.Entry.user = $p.User; $v.Entry.sshAuth = $p.SshAuth; $v.Entry.keyFile = $p.KeyFile; Save-Computers }
        else {
            $cur = Get-Login $v
            $script:Settings[$v.id.ToLower()] = @{ Auth = 'SSH'; User = $p.User; Host = $cur.Host; Route = $cur.Route; Bastion = $cur.Bastion; SshAuth = $p.SshAuth; KeyFile = $p.KeyFile }
            Save-Settings
        }
        Fill-Grid
    }
    return $login
}

function Connect-Ssh($v, $login, [string]$route, [string]$addr, [int]$port) {
    if (-not $port) { $port = 22 }
    if ($login.SshAuth -eq 'Entra') {
        $parts = $v.id -split '/'
        $cmd = "az config set extension.use_dynamic_install=yes_without_prompt -o none 2>`$null`r`naz ssh vm --resource-group $(Q $v.rg) --name $(Q $v.name) --subscription $($parts[2])" + $(if ($route -eq 'Private') { ' --prefer-private-ip' } else { '' })
    } else {
        $key = if ($login.SshAuth -eq 'Key') { "-i $(Q $login.KeyFile) " } else { '' }
        $cmd = "ssh $key-p $port $(Q ("$($login.User)@$addr"))"
    }
    Start-Console "SSH - $($v.name)" $cmd
    Log ("SSH window opened for {0} ({1})." -f $v.name, $(switch ($login.SshAuth) { 'Key' { 'SSH key' } 'Entra' { 'Entra ID' } default { 'password' } }))
}

function Get-SelectedVms {
    $list = @()
    foreach ($r in $script:Grid.SelectedRows) { $x = Get-Entry $r.Tag; if ($x) { $list += $x } }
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
                if ($r2.Error) {
                    $script:LoadErrs += ("{0} ({1}): {2}" -f $r2.Sub.name, $r2.Sub.user, $r2.Error)
                    foreach ($k in @($script:Vms.Keys)) { if ($k -like "/subscriptions/$($r2.Sub.id)/*") { $script:NewVms[$k] = $script:Vms[$k] } }
                }
                else {
                    foreach ($v in $r2.Vms) {
                        $v | Add-Member -NotePropertyName subName -NotePropertyValue $r2.Sub.name -Force
                        $v | Add-Member -NotePropertyName user -NotePropertyValue $r2.Sub.user -Force
                        $script:NewVms[$v.id.ToLower()] = $v
                    }
                }
                $script:Pending--
                if ($script:Pending -le 0) {
                    foreach ($k in @($script:PendingState.Keys)) { if ($k -notlike 'local:*' -and (-not $script:NewVms.Contains($k) -or -not $script:Vms.Contains($k) -or $script:NewVms[$k].power -ne $script:Vms[$k].power)) { $script:PendingState.Remove($k) } }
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
    $keys = @(@($script:Vms.Keys) + @($script:Locals.Keys) + @($script:Others.Keys)) | Sort-Object @{ Expression = { -not $script:Favs.Contains($_) } }, @{ Expression = { if ($script:Others.Contains($_)) { 2 } elseif ($script:Locals.Contains($_)) { 1 } else { 0 } } }, @{ Expression = { (Get-Entry $_).name } }
    foreach ($key in $keys) {
        $v = Get-Entry $key
        $isFav = $script:Favs.Contains($key)
        if ($onlyFav -and -not $isFav) { continue }
        if ($filter -and -not ("$($v.name) $($v.rg) $($v.subName) $($v.user) $($v.loc) $($v.os) $($v.pip) $($v.priv)" -like "*$filter*")) { continue }
        if ($v.IsOther) {
            $star = if ($isFav) { [string][char]0x2605 } else { [string][char]0x2606 }
            $i = $script:Grid.Rows.Add($star, $v.name, 'Other computer', $v.os, 'Direct', ("{0}:{1}" -f $v.Entry.address, $v.Entry.port), $v.os, '', '', '', 'Other computers', $v.Entry.user)
            $row = $script:Grid.Rows[$i]; $row.Tag = $key
            if ($isFav) { $row.Cells[0].Style.ForeColor = [System.Drawing.Color]::Goldenrod }
            $row.Cells[2].Style.ForeColor = [System.Drawing.Color]::SteelBlue
            if ($sel -contains $key) { $row.Selected = $true }
            continue
        }
        $login = Get-Login $v
        $state = if ($v.power) { $v.power -replace '^VM ', '' } else { 'unknown' }
        $ip = if ($v.pip) { $v.pip } else { $v.priv }
        $star = if ($isFav) { [string][char]0x2605 } else { [string][char]0x2606 }
        $via = Get-RouteLabel $login
        $how = $login.Auth
        if ($v.IsLocal) { $how = 'Local'; $via = 'Direct' }
        $wait = $script:PendingState[$key]
        if ($wait) { if ((Get-Date) -gt $wait.Until) { $script:PendingState.Remove($key) } else { $state = $wait.Text } }
        $i = $script:Grid.Rows.Add($star, $v.name, $state, $how, $via, $ip, $v.os, $v.size, $v.rg, $v.loc, $v.subName, $v.user)
        $row = $script:Grid.Rows[$i]
        $row.Tag = $key
        if ($isFav) { $row.Cells[0].Style.ForeColor = [System.Drawing.Color]::Goldenrod }
        $color = switch -Regex ($state) { '^running$' { 'ForestGreen' } '^(deallocated|stopped)$' { 'Gray' } default { 'DarkOrange' } }
        $row.Cells[2].Style.ForeColor = [System.Drawing.Color]::$color
        if ($sel -contains $key) { $row.Selected = $true }
    }
    if ($sel.Count -eq 0) { $script:Grid.ClearSelection() }
    $script:CountLabel.Text = "{0} of {1} shown" -f $script:Grid.Rows.Count, ($script:Vms.Count + $script:Locals.Count + $script:Others.Count)
    $script:EmptyLabel.Visible = ($script:Grid.Rows.Count -eq 0 -and -not $script:Loading)
    $script:EmptyLabel.Text = $(if ($script:Vms.Count + $script:Locals.Count + $script:Others.Count) { 'No matches. Change the search or turn off Favorites only.' } else { 'No VMs yet. Sign in with Accounts, create a VM on this PC, or add a computer outside Azure.' })
}

# ---------------- Power actions ----------------
function Invoke-VmAction([string]$verb, [string]$label, $list) {
    $vms = if ($list) { @($list) } else { @(Get-SelectedVms) }
    if (@($vms | Where-Object { $_.IsOther }).Count) { Log "Start, stop and restart don't apply to other computers - they were skipped." }
    $vms = @($vms | Where-Object { -not $_.IsOther })
    $mine = @($vms | Where-Object { $_.IsLocal })
    if ($mine.Count) {
        Invoke-LocalPower $(if ($verb -eq 'deallocate') { 'shutdown' } else { $verb }) $mine
        $vms = @($vms | Where-Object { -not $_.IsLocal })
        if ($vms.Count -eq 0) { return }
    }
    if ($vms.Count -eq 0) { Log 'Select one or more VMs first.'; return }
    if ($verb -ne 'start') {
        $names = ($vms | ForEach-Object { $_.name }) -join ', '
        $msg = "$label`: $names ?`n`nAny open remote sessions to these VMs will end."
        if ([System.Windows.Forms.MessageBox]::Show($msg, 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    }
    foreach ($v in $vms) {
        Log ("{0} {1}..." -f $label, $v.name)
        # A restart doesn't change the state Azure reports, so its label only stays for a minute
        $script:PendingState[$v.id.ToLower()] = @{ Text = "$label requested"; Until = (Get-Date).AddMinutes($(if ($verb -eq 'restart') { 1 } else { 10 })) }
        Start-Bg {
            param($a)
            $o = az vm $a.Verb --ids $a.Id --no-wait 2>&1
            return @{ Ok = ($LASTEXITCODE -eq 0); Out = (($o | ForEach-Object { $_.ToString() }) -join ' ') }
        } @{ Verb = $verb; Id = $v.id } {
            param($r, $ctx)
            if ($r.Ok) { Log ("{0}: {1} accepted by Azure" -f $ctx.Name, $ctx.Label) }
            else { Set-Pending $ctx.Key ''; Log ("{0}: {1} failed - {2}" -f $ctx.Name, $ctx.Label, $r.Out) }
        } @{ Name = $v.name; Label = $label; Key = $v.id.ToLower() }
    }
    Fill-Grid
    $script:FastUntil = (Get-Date).AddMinutes(5)
}

# ---------------- Login settings dialog ----------------
function Show-LoginSettings {
    $vms = @(Get-SelectedVms)
    if ($vms.Count -ne 1) { Log 'Select exactly one VM to change how you sign in to it.'; return }
    if ($vms[0].IsOther) { Edit-Computer $vms[0].Entry; return }
    if ($vms[0].IsLocal) { Log 'VMs on this PC have no connection settings: they open in a tab by themselves.'; return }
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
        if (@($r.All).Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('No Azure Bastion hosts were found in the subscriptions you can access.', 'VM Deck') | Out-Null }
    })
    $l6 = New-Object System.Windows.Forms.Label; $l6.Text = 'SSH sign-in:'; $l6.SetBounds(12, 200, 115, 20)
    $csh = New-Object System.Windows.Forms.ComboBox; $csh.DropDownStyle = 'DropDownList'; $csh.SetBounds(130, 196, 150, 24)
    $sshModes = [ordered]@{ '' = 'Ask me'; 'Password' = 'Password'; 'Key' = 'SSH key file'; 'Entra' = 'Entra ID' }
    foreach ($x in $sshModes.Values) { [void]$csh.Items.Add($x) }
    $csh.SelectedIndex = [Math]::Max(0, [array]::IndexOf(@($sshModes.Keys), [string]$cur.SshAuth))
    $tkf = New-Object System.Windows.Forms.TextBox; $tkf.Text = $cur.KeyFile; $tkf.SetBounds(286, 196, 140, 24)
    $bkf = New-Object System.Windows.Forms.Button; $bkf.Text = 'Browse...'; $bkf.SetBounds(430, 195, 60, 26)
    $bkf.add_Click({ $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Title = 'Choose your SSH private key'; $d.Filter = 'Key files|*.pem;*.key;id_*|All files|*.*'; if ($d.ShowDialog() -eq 'OK') { $tkf.Text = $d.FileName; $csh.SelectedIndex = 2 } })
    $help = New-Object System.Windows.Forms.Label; $help.SetBounds(12, 232, 478, 100)
    $upd = {
        $k = @($choices.Keys)[$cb.SelectedIndex]
        $tu.Enabled = ($k -in @('Local', 'Domain', 'SSH', 'Entra'))
        $isS = ($k -eq 'SSH'); $csh.Enabled = $isS; $tkf.Enabled = $isS; $bkf.Enabled = $isS
        $help.Text = switch ($k) {
            'Local'  { "Uses an account that exists on the VM itself. Enter its username, or leave it blank and Windows asks. The app asks for the password and can remember it, encrypted, for your Windows account only." }
            'Entra'  { "Signs in with your Entra ID account. Username is optional (user@tenant). Connects by computer name ($($v.comp)), so the app adds a hosts entry the first time - Windows will ask for admin rights once. You need the 'Virtual Machine Administrator/User Login' role on the VM." }
            'Domain' { "For VMs joined to an Active Directory domain. Enter DOMAIN\username or user@domain." }
            'Ask'    { "Windows shows an empty sign-in box, so you can type any account each time." }
            'SSH'    { "Opens SSH in a console window (Linux VMs). Sign in with a password, an SSH key file (for example the .pem Azure gave you), or Entra ID if the VM has Entra sign-in for Linux turned on." }
        }
        $help.Text += "`n`nAddress: leave blank to use the VM's public IP (or private IP if it has none). Automatic tests which ways work each time you connect and asks only if there's more than one. Azure Bastion needs the Standard SKU or higher with native client support turned on."
    }
    $cb.add_SelectedIndexChanged($upd); & $upd
    $updB = { $isB = (@($routes.Keys)[$cr.SelectedIndex] -in @('Ask', 'Bastion')); $cbn.Enabled = $isB; $bLoad.Enabled = $isB }
    $cr.add_SelectedIndexChanged($updB); & $updB
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Save'; $ok.SetBounds(314, 340, 85, 28); $ok.DialogResult = 'OK'
    $ca = New-Object System.Windows.Forms.Button; $ca.Text = 'Cancel'; $ca.SetBounds(405, 340, 85, 28); $ca.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($l1, $cb, $l2, $tu, $l3, $th, $l4, $cr, $l5, $cbn, $bLoad, $l6, $csh, $tkf, $bkf, $help, $ok, $ca)); $f.AcceptButton = $ok; $f.CancelButton = $ca
    if ($f.ShowDialog($script:Form) -eq 'OK') {
        $script:Settings[$v.id.ToLower()] = @{ Auth = @($choices.Keys)[$cb.SelectedIndex]; User = $tu.Text.Trim(); Host = $th.Text.Trim()
                                               Route = @($routes.Keys)[$cr.SelectedIndex]; Bastion = [string]$bList[$cbn.SelectedIndex]
                                               SshAuth = [string]@($sshModes.Keys)[$csh.SelectedIndex]; KeyFile = $tkf.Text.Trim() }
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
`$Host.UI.RawUI.WindowTitle = 'VM Deck - sign in'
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
    $auth = switch ($login.SshAuth) {
        'Key'   { "--auth-type ssh-key --username $(Q $login.User) --ssh-key $(Q $login.KeyFile)" }
        'Entra' { '--auth-type AAD' }
        default { "--auth-type password --username $(Q $login.User)" }
    }
    $cmd = "az config set extension.use_dynamic_install=yes_without_prompt -o none 2>`$null`r`naz network bastion ssh --name $(Q $b.name) --resource-group $(Q $b.rg) --subscription $($b.sub) --target-resource-id $(Q $v.id) $auth"
    Start-Console "SSH - $($v.name) (Bastion)" $cmd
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
    if ($v.IsOther) { Connect-Other $v $separate; return }
    if ($v.IsLocal) { Connect-Local $v $separate; return }
    if ($v.power -ne 'VM running') {
        $ans = [System.Windows.Forms.MessageBox]::Show("$($v.name) is $($v.power -replace '^VM ','').`n`nStart it now? VM Deck will connect automatically when it's ready.", 'VM Deck', 'YesNo', 'Question')
        if ($ans -eq 'Yes') { Start-AndConnect $v $separate }
        return
    }
    $login = Get-Login $v
    if ($login.Host) { Connect-Route $v $login 'Direct' $separate; return }
    if (-not $forceAsk -and $login.Route -in @('Bastion', 'Direct', 'Private')) { Connect-Route $v $login $login.Route $separate; return }
    Log ("Checking how {0} can be reached..." -f $v.name)
    $port = if ($login.Auth -eq 'SSH') { 22 } else { 3389 }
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
    $port = if ($login.Auth -eq 'SSH') { 22 } else { 3389 }
    $entraBastion = ($login.Auth -eq 'Entra')
    $opts = New-Object System.Collections.ArrayList
    $bNote = if ($r.Bastion) { "Most secure - through Bastion '$($r.Bastion.name)'." + $(if ($entraBastion) { ' Opens in a separate window (Microsoft requires this for Entra ID sign-in over Bastion).' } else { '' }) } else { $r.BastionErr }
    [void]$opts.Add(@{ Key = 'Bastion'; Name = 'Azure Bastion'; Ok = [bool]$r.Bastion; Note = $bNote })
    [void]$opts.Add(@{ Key = 'Direct'; Name = 'Public IP'; Ok = [bool]$r.Public; Note = $(if (-not $v.pip) { 'This VM has no public IP.' } elseif ($r.Public) { "Directly to $($v.pip)." } else { "$($v.pip) didn't answer on port $port (firewall or NSG)." }) })
    [void]$opts.Add(@{ Key = 'Private'; Name = 'Private IP'; Ok = [bool]$r.Private; Note = $(if (-not $v.priv) { 'No private IP found.' } elseif ($r.Private) { "Directly to $($v.priv) (you're on the VM's network or a VPN)." } else { "$($v.priv) isn't reachable from this network (needs a VPN)." }) })
    $ok = @($opts | Where-Object { $_.Ok })
    if ($ok.Count -eq 0) {
        $msg = "VM Deck couldn't find a way to reach $($v.name):`n`n" + (($opts | ForEach-Object { "- $($_.Name): $($_.Note)" }) -join "`n")
        Log ("{0}: no way to connect was found." -f $v.name)
        [System.Windows.Forms.MessageBox]::Show($msg, 'VM Deck', 'OK', 'Warning') | Out-Null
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
            $script:Settings[$key] = @{ Auth = $cur.Auth; User = $cur.User; Host = $cur.Host; Route = $route; Bastion = $cur.Bastion; SshAuth = $cur.SshAuth; KeyFile = $cur.KeyFile }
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
            if (-not $r.Bastion) { Log ("{0}: {1}" -f $c.Vm.name, $r.Error); [System.Windows.Forms.MessageBox]::Show($r.Error, 'VM Deck') | Out-Null; return }
            $b = $r.Bastion
            if ($c.Login.Auth -eq 'SSH') { $lg = Ensure-SshLogin $c.Vm $c.Login $false; if ($lg) { Start-BastionSsh $c.Vm $b $lg }; return }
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
        $lg = Ensure-SshLogin $v $login $false
        if ($lg) { Connect-Ssh $v $lg $route $addr 22 }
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
        'Other'  { 'Enter an account on that computer (for a Microsoft account, use its email address).' }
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
        'Other'  { if ($login.User) { $lines += "username:s:$($login.User)" } }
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
    $dis = $m.Items.Add('Disconnect all in this tab'); $dis.Tag = $ws
    $dis.add_Click({ param($sender, $e) foreach ($x in @($sender.Tag.Tiles)) { Close-Session $x } })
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

function Open-Session($v, $login, [string]$addr, $creds, [string]$clsid, $bastion, [int]$port) {
    $ws = Get-TargetWorkspace
    $script:Tabs.SelectedTab = $ws.Page
    $tile = New-Object System.Windows.Forms.Panel; $tile.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
    $bar = New-Object System.Windows.Forms.FlowLayoutPanel; $bar.Dock = 'Top'; $bar.AutoSize = $true; $bar.Padding = New-Object System.Windows.Forms.Padding(2); $bar.BackColor = [System.Drawing.SystemColors]::Control
    $nm = New-Object System.Windows.Forms.Label; $nm.AutoSize = $true; $nm.Margin = New-Object System.Windows.Forms.Padding(4, 8, 6, 0)
    $nm.Font = New-Object System.Drawing.Font($nm.Font, [System.Drawing.FontStyle]::Bold); $nm.Text = $(if ($bastion) { "$($v.name) (Bastion)" } else { $v.name })
    $bFocus = New-Object System.Windows.Forms.Button; $bFocus.Text = 'Focus'; $bFocus.AutoSize = $true
    $bRe = New-Object System.Windows.Forms.Button; $bRe.Text = 'Reconnect'; $bRe.AutoSize = $true; $bRe.Visible = $false
    $bOther = New-Object System.Windows.Forms.Button; $bOther.Text = $(if ($login.Auth -eq 'Console') { 'Open Hyper-V window' } else { 'Try another way' }); $bOther.AutoSize = $true; $bOther.Visible = $false
    $bFull = New-Object System.Windows.Forms.Button; $bFull.Text = 'Full screen'; $bFull.AutoSize = $true
    $bMore = New-Object System.Windows.Forms.Button; $bMore.Text = 'More...'; $bMore.AutoSize = $true
    $bClose = New-Object System.Windows.Forms.Button; $bClose.Text = 'Disconnect'; $bClose.AutoSize = $true
    $st = New-Object System.Windows.Forms.Label; $st.AutoSize = $true; $st.Margin = New-Object System.Windows.Forms.Padding(6, 8, 3, 0); $st.Text = 'Connecting...'
    $bar.Controls.AddRange(@($nm, $bFocus, $bFull, $bRe, $bOther, $bMore, $bClose, $st))
    $panel = New-Object System.Windows.Forms.Panel; $panel.Dock = 'Fill'; $panel.BackColor = [System.Drawing.Color]::Black
    $tile.Controls.Add($panel); $tile.Controls.Add($bar)
    $ws.Box.Controls.Add($tile)

    $s = [pscustomobject]@{ Name = $v.name; Vm = $v; Login = $login; Addr = $addr; Creds = $creds; Ws = $ws; Tile = $tile; Panel = $panel
                            Ax = $null; Status = $st; Re = $bRe; Other = $bOther; FocusBtn = $bFocus; LastState = -1; Closing = $false; ResizeAt = $null; Started = Get-Date
                            Bastion = $bastion; Tunnel = $null; Port = $(if ($port -and $port -ne 3389) { $port } else { 0 }); TunnelLog = ''; Pending = $null; WaitUntil = $null; Thumb = $null; ThumbAt = $null; Card = $null; Window = $null; Holder = $null; Busy = $true }
    [void]$ws.Tiles.Add($s)
    [void]$script:Sessions.Add($s)
    Layout-Workspace $ws

    $ax = New-Object DeckRdpHost($clsid)
    $ax.Dock = 'Fill'
    $panel.Controls.Add($ax)
    $ax.CreateControl()
    $s.Ax = $ax; $s.Busy = $false
    if ($s.Closing) { Remove-Session $s 'closed'; return }

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $mi1 = $menu.Items.Add('Type clipboard into this VM'); $mi1.Tag = $s
    $mi5 = $menu.Items.Add('Send Ctrl+Alt+Del'); $mi5.Tag = $s
    $mi6 = $menu.Items.Add('Open in its own window'); $mi6.Tag = $s
    $mi2 = $menu.Items.Add($(if ($login.Auth -eq 'Console') { 'Reopen in a Hyper-V window' } else { 'Reopen in the Remote Desktop app' })); $mi2.Tag = $s
    $mi3 = $menu.Items.Add($(if ($login.Auth -eq 'Console') { 'Switch to Remote Desktop' } elseif ($v.IsLocal) { "Switch to the VM's own screen" } else { 'Try another way to connect' })); $mi3.Tag = $s
    $mi3.Enabled = -not ($login.Auth -eq 'Console' -and $v.os -ne 'Windows')
    $mi5.add_Click({ param($sender, $e) Send-CtrlAltDel $sender.Tag })
    $mi6.add_Click({ param($sender, $e) Open-SessionWindow $sender.Tag })
    $mi4 = $menu.Items.Add('Move to its own tab'); $mi4.Tag = $s
    $mi4.add_Click({ param($sender, $e) $x = $sender.Tag; if ($x.Ws.Tiles.Count -gt 1) { $nw = New-Workspace; [void](Move-Tile $x $nw); $script:Tabs.SelectedTab = $nw.Page } })
    $mi1.add_Click({ param($sender, $e) Type-Clipboard $sender.Tag })
    $mi2.add_Click({ param($sender, $e) $x = $sender.Tag; Close-Session $x; if ($x.Login.Auth -eq 'Console') { Open-HvWindow $x.Vm } elseif ($x.Bastion) { Start-BastionExternal $x.Vm $x.Bastion $false } else { Connect-External $x.Vm $x.Login $x.Addr } })
    $mi3.add_Click({ param($sender, $e) Switch-Session $sender.Tag })
    $bMore.Tag = $menu
    $bMore.add_Click({ param($sender, $e) $sender.Tag.Show($sender, (New-Object System.Drawing.Point(0, $sender.Height))) })
    $bFull.Tag = $s; $bFull.add_Click({ param($sender, $e) Enter-FullScreen $sender.Tag })
    $bFocus.Tag = $s; $bRe.Tag = $s; $bOther.Tag = $s; $bClose.Tag = $s; $panel.Tag = $s
    $bFocus.add_Click({ param($sender, $e) $x = $sender.Tag; $x.Ws.Focused = $(if ($x.Ws.Focused -eq $x) { $null } else { $x }); Layout-Workspace $x.Ws })
    $bRe.add_Click({ param($sender, $e) Reconnect-Session $sender.Tag })
    $bOther.add_Click({ param($sender, $e) $x = $sender.Tag; if ($x.Login.Auth -eq 'Console') { Close-Session $x; Open-HvWindow $x.Vm } else { Switch-Session $x } })
    $bClose.add_Click({ param($sender, $e) Close-Session $sender.Tag })
    $panel.add_Resize({ param($sender, $e) if ($sender.Tag) { $sender.Tag.ResizeAt = (Get-Date).AddMilliseconds(700) } })

    if (-not $ax.Ocx) {
        Log 'The Remote Desktop control could not start - opening a separate window.'; Remove-Session $s 'could not start'
        if ($login.Auth -eq 'Console') { Open-HvWindow $v } elseif ($bastion) { Start-BastionExternal $v $bastion $false } else { Connect-External $v $login $addr }
        return
    }
    Sync-Overview
    if ($bastion) { Start-Tunnel $s; return }
    if (-not (Start-RdpConnect $s)) { $x = $s; Remove-Session $x 'switched to a separate window'; if ($login.Auth -eq 'Console') { Open-HvWindow $v } else { Connect-External $v $login $addr } }
}

function Type-Clipboard($s) {
    $t = [System.Windows.Forms.Clipboard]::GetText()
    if (-not $t) { Log 'The clipboard has no text to type.'; return }
    if ($t.Length -gt 2000 -and [System.Windows.Forms.MessageBox]::Show("The clipboard holds $($t.Length) characters. Type them all into $($s.Name)?", 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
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
    if ($s.Login.Auth -eq 'Console') {
        # Hyper-V's own screen for a VM: port 2179 on this PC, signed in as the current Windows user.
        # The order matters: the control refuses NegotiateSecurityLayer until CredSSP is on (set above).
        try {
            $adv.NegotiateSecurityLayer = $false
            $adv.AuthenticationServiceClass = 'Microsoft Virtual Console Service'
            $adv.PCB = $s.Vm.Entry.id
        } catch { Log ("This PC's Remote Desktop control can't show Hyper-V screens: " + $_.Exception.Message); return $false }
        [void]$s.Ax.SetExtended('DisableCredentialsDelegation', $true)
        Try-Do { $adv.AuthenticationLevel = 0 }      # never leaves this PC, and Hyper-V's certificate is self-made
        Try-Do { $adv.SmartSizing = $true }
    } elseif ($s.Login.Auth -eq 'Entra') {
        if ([string]$s.Login.User -like '*@*') { $ocx.UserName = $s.Login.User }
        if (-not $s.Ax.SetExtended('EnableRdsAadAuth', $true)) { Log 'This PC''s Remote Desktop control does not support Entra sign-in inside the app.'; return $false }
    } elseif ($s.Creds) {
        $u = $s.Creds.User
        if ($s.Login.Auth -eq 'Local' -and $s.Vm.os -ne 'Linux' -and $u -notmatch '[\\@]') { $u = ".\$u" }   # Linux (xrdp) wants the plain username
        $ocx.UserName = $u
        if ($s.Creds.Password) { $pw = $s.Creds.Password; Try-Do { $adv.ClearTextPassword = $pw } }
    }
    $s.Ax.Sink.Reason = 0
    $s.LastState = 2
    $s.Started = Get-Date
    $s.Status.Text = 'Connecting...'; $s.Re.Visible = $false; $s.Other.Visible = $false
    $s.Busy = $true      # a close asked for during this call waits until it returns, or the control would be freed mid-call
    try { $ocx.Connect() } catch { Log ("Connect failed: " + $_.Exception.Message); return $false } finally { $s.Busy = $false }
    if ($s.Closing) { Close-Session $s; return $true }
    Log ("Connecting to {0} ({1})..." -f $s.Name, $s.Addr)
    return $true
}

function Reconnect-Session($s) {
    if ($s.Vm.IsLocal) {
        $now = Get-Entry $s.Vm.id
        if (-not $now) { Log "$($s.Name) no longer exists."; return }
        if ($s.Login.Auth -eq 'Console' -and $now.power -eq 'VM running') { [void](Start-RdpConnect $s); return }
        if ($s.Login.Auth -eq 'Console') { Start-Local $now.Entry $true $false; return }
        Close-Session $s; Connect-Local $now $false; return      # its address may have changed
    }
    if ($s.Login.Auth -ne 'Entra' -and (-not $s.Creds -or -not $s.Creds.Password)) {
        $s.Creds = Get-Creds $s.Vm $s.Login
        if (-not $s.Creds) { return }
    }
    if ($s.Bastion -and (-not $s.Tunnel -or $s.Tunnel.HasExited)) { Start-Tunnel $s; return }
    [void](Start-RdpConnect $s)
}

function Close-Session($s) {
    $s.Closing = $true
    if ($s.Busy) { return }
    if ($s.Pending) { Remove-Session $s 'closed'; return }
    $state = 0; try { $state = $s.Ax.Ocx.Connected } catch { }
    if ($state -ne 0) { try { $s.Ax.Ocx.Disconnect() } catch { Remove-Session $s 'closed' } }
    else { Remove-Session $s 'closed' }
}

function Remove-Session($s, [string]$why) {
    if (-not $script:Sessions.Contains($s)) { return }
    [void]$script:Sessions.Remove($s)
    Stop-Tunnel $s
    if ($s.Window) { $s.Window.Close() }
    $ws = $s.Ws
    [void]$ws.Tiles.Remove($s)
    if ($ws.Focused -eq $s) { $ws.Focused = $null }
    try { if ($s.Ax) { $s.Ax.Dispose() } } catch { }
    $ws.Box.Controls.Remove($s.Tile)
    try { $s.Tile.Dispose() } catch { }
    Close-WorkspaceIfEmpty $ws
    if ($s.Thumb) { $s.Card = $null; $s.Thumb.Dispose(); $s.Thumb = $null }
    Sync-Overview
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
        if (-not $s.Ax -or $s.Busy) { continue }
        if ($s.Ax.Sink.FullScreenChanged) { $s.Ax.Sink.FullScreenChanged = $false; if (-not $s.Ax.Sink.InFullScreen) { $s.ResizeAt = (Get-Date).AddMilliseconds(300) } }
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
        if ($s.ResizeAt -and (Get-Date) -gt $s.ResizeAt -and -not $s.Ax.Sink.InFullScreen) {
            $s.ResizeAt = $null
            if ($state -eq 1 -and $s.Login.Auth -ne 'Console') {
                $w = [Math]::Max(400, $s.Panel.ClientSize.Width) -band -4
                $h = [Math]::Max(300, $s.Panel.ClientSize.Height) -band -4
                try { $s.Ax.Ocx.UpdateSessionDisplaySettings([uint32]$w, [uint32]$h, [uint32]$w, [uint32]$h, [uint32]0, [uint32]$script:ScalePct, [uint32]100) }
                catch { Try-Do { (Get-Adv $s.Ax.Ocx).SmartSizing = $true } }
            }
        }
    }
}

# ---------------- Updates ----------------
# Checks GitHub Releases (or a custom feed set as UpdateFeedUrl in prefs.json) for a newer version
$script:UpdateWork = {
    param($a)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $h = @{ 'User-Agent' = 'VMDeck' }
    try {
        if ($a.Feed) {
            $j = Invoke-RestMethod -Uri $a.Feed -Headers $h -UseBasicParsing -TimeoutSec 20
            return @{ Version = ([string]$j.version -replace '^v', ''); Msi = [string]$j.msi; MsiName = (([string]$j.msi -split '[/?]') | Where-Object { $_ -like '*.msi' } | Select-Object -First 1); Sha = [string]$j.sha256; Notes = [string]$j.notes; Page = [string]$j.page }
        }
        $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$($a.Repo)/releases/latest" -Headers ($h + @{ Accept = 'application/vnd.github+json' }) -UseBasicParsing -TimeoutSec 20
        $msi = @($r.assets) | Where-Object { $_.name -like '*.msi' } | Select-Object -First 1
        if (-not $msi) { return @{ Error = "The latest release ($($r.tag_name)) has no MSI attached yet." } }
        $sha = ''
        $sums = @($r.assets) | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
        if ($sums) {
            $t = [string](Invoke-RestMethod -Uri $sums.browser_download_url -Headers $h -UseBasicParsing -TimeoutSec 20)
            $line = ($t -split "`n") | Where-Object { $_ -match [regex]::Escape($msi.name) } | Select-Object -First 1
            if ($line) { $sha = ($line.Trim() -split '\s+')[0] }
        }
        return @{ Version = ([string]$r.tag_name -replace '^v', ''); Msi = $msi.browser_download_url; MsiName = $msi.name; Sha = $sha; Notes = [string]$r.body; Page = [string]$r.html_url }
    } catch {
        $m = $_.Exception.Message
        if ($m -match '404') { $m = "The release page wasn't found. If the GitHub repository is private, other people's copies can't see it - make it public or set an update feed." }
        return @{ Error = $m }
    }
}

function Test-Newer([string]$a, [string]$b) { try { return ([version]$a -gt [version]$b) } catch { return $false } }

function Check-Updates([bool]$manual) {
    Start-Bg $script:UpdateWork @{ Repo = $script:UpdateRepo; Feed = [string]$script:Prefs.UpdateFeedUrl } {
        param($r, $c)
        if ($r.Error) { if ($c.Manual) { [System.Windows.Forms.MessageBox]::Show("Couldn't check for updates.`n`n$($r.Error)", 'VM Deck') | Out-Null }; Log ("Update check: " + $r.Error); return }
        if (Test-Newer $r.Version $script:RunVersion) {
            $script:Update = $r
            if (-not $c.Manual -and $script:Prefs.SkipVersion -eq $r.Version) { Log ("Version {0} is available (you chose to skip it)." -f $r.Version); return }
            $script:UpdateBtn.Text = "Update available: $($r.Version)"; $script:UpdateBtn.Visible = $true
            Log ("Version {0} is available - click the update button in the toolbar." -f $r.Version)
            if ($c.Manual) { Show-UpdateDialog }
        } else {
            Log ("VM Deck is up to date ({0})." -f $script:RunVersion)
            if ($c.Manual) { [System.Windows.Forms.MessageBox]::Show("You have the latest version ($script:RunVersion).", 'VM Deck') | Out-Null }
        }
    } @{ Manual = $manual }
}

function Show-UpdateDialog {
    $u = $script:Update; if (-not $u) { return }
    $f = New-Dialog "Update VM Deck" 520 330
    $l = New-Object System.Windows.Forms.Label; $l.SetBounds(12, 12, 496, 40); $l.Font = New-Object System.Drawing.Font($l.Font, [System.Drawing.FontStyle]::Bold)
    $l.Text = "Version $($u.Version) is available. You have $script:RunVersion."
    $n = New-Object System.Windows.Forms.TextBox; $n.Multiline = $true; $n.ReadOnly = $true; $n.ScrollBars = 'Vertical'; $n.SetBounds(12, 56, 496, 170)
    $n.Text = $(if ($u.Notes) { ($u.Notes -replace "`r?`n", "`r`n") } else { '(No release notes.)' })
    $sk = New-Object System.Windows.Forms.CheckBox; $sk.Text = 'Skip this version'; $sk.SetBounds(12, 236, 200, 22)
    $i = New-Object System.Windows.Forms.Button; $i.Text = 'Install now'; $i.SetBounds(224, 288, 92, 30); $i.DialogResult = 'Yes'
    $w = New-Object System.Windows.Forms.Button; $w.Text = 'View release'; $w.SetBounds(322, 288, 92, 30); $w.DialogResult = 'Retry'
    $c = New-Object System.Windows.Forms.Button; $c.Text = 'Later'; $c.SetBounds(420, 288, 88, 30); $c.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($l, $n, $sk, $i, $w, $c)); $f.AcceptButton = $i; $f.CancelButton = $c
    $res = $f.ShowDialog($script:Form)
    if ($sk.Checked) { $script:Prefs.SkipVersion = $u.Version; Save-Prefs; $script:UpdateBtn.Visible = $false }
    if ($res -eq 'Retry' -and $u.Page) { Start-Process $u.Page }
    if ($res -eq 'Yes') { Install-Update }
}

function Install-Update {
    $u = $script:Update
    if (@($script:Sessions).Count -gt 0 -and [System.Windows.Forms.MessageBox]::Show("VM Deck will close to install the update, which ends your open sessions. Continue?", 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { return }
    $script:UpdateBtn.Enabled = $false; $script:UpdateBtn.Text = 'Downloading update...'
    Log ("Downloading {0}..." -f $u.MsiName)
    Start-Bg {
        param($a)
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        try {
            $out = Join-Path $env:TEMP $a.Name
            Invoke-WebRequest -Uri $a.Url -OutFile $out -Headers @{ 'User-Agent' = 'VMDeck' } -UseBasicParsing -TimeoutSec 300
            $hash = (Get-FileHash $out -Algorithm SHA256).Hash
            if ($a.Sha -and $hash -ne $a.Sha.ToUpper()) { Remove-Item $out -ErrorAction SilentlyContinue; return @{ Error = 'The download is corrupted (checksum mismatch). Try again later.' } }
            return @{ Path = $out; Verified = [bool]$a.Sha }
        } catch { return @{ Error = $_.Exception.Message } }
    } @{ Url = $u.Msi; Name = $(if ($u.MsiName) { $u.MsiName } else { "VMDeck-$($u.Version).msi" }); Sha = $u.Sha } {
        param($r, $c)
        if ($r.Error) {
            $script:UpdateBtn.Enabled = $true; $script:UpdateBtn.Text = "Update available: $($script:Update.Version)"
            Log ("Update download failed: " + $r.Error); [System.Windows.Forms.MessageBox]::Show("The update couldn't be downloaded.`n`n$($r.Error)", 'VM Deck') | Out-Null; return
        }
        Log ("Downloaded {0}{1}. Installing..." -f $r.Path, $(if ($r.Verified) { ' (checksum verified)' } else { '' }))
        $cmd = @"
try { Start-Process msiexec.exe -ArgumentList '/i "$($r.Path)" /passive /norestart' -Verb RunAs -Wait } catch { }
`$p = Join-Path `$env:ProgramFiles 'VM Deck\VMDeck.ps1'
if (Test-Path `$p) { Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + `$p + '"') }
"@
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"
        $script:NoQuitPrompt = $true      # already confirmed
        $script:Form.Close()
    } $null
}

function Show-About {
    $f = New-Dialog 'About VM Deck' 440 190
    $l = New-Object System.Windows.Forms.Label; $l.SetBounds(12, 12, 416, 90)
    $src = if ($script:Prefs.UpdateFeedUrl) { $script:Prefs.UpdateFeedUrl } else { "github.com/$($script:UpdateRepo) (releases)" }
    $l.Text = "VM Deck $script:RunVersion`n`nAzure VMs, VMs on this PC and other computers.`nUpdates from: $src"
    $chk = New-Object System.Windows.Forms.Button; $chk.Text = 'Check for updates'; $chk.SetBounds(12, 146, 140, 30)
    $gh = New-Object System.Windows.Forms.Button; $gh.Text = 'Open GitHub'; $gh.SetBounds(158, 146, 110, 30)
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Close'; $ok.SetBounds(343, 146, 85, 30); $ok.DialogResult = 'Cancel'
    $chk.add_Click({ $f.Close(); Check-Updates $true })
    $gh.add_Click({ Start-Process "https://github.com/$($script:UpdateRepo)" })
    $f.Controls.AddRange(@($l, $chk, $gh, $ok)); $f.CancelButton = $ok
    [void]$f.ShowDialog($script:Form)
}

# ---------------- Full screen ----------------
function Enter-FullScreen($s) {
    if ($s.LastState -ne 1) { Log ("{0} isn't connected yet." -f $s.Name); return }
    $ocx = $s.Ax.Ocx
    $scr = [System.Windows.Forms.Screen]::FromControl($s.Panel).Bounds
    Try-Do { $ocx.FullScreenTitle = "$($s.Name) - VM Deck" }
    try { $ocx.FullScreen = $true } catch { Log ("Full screen isn't available: " + $_.Exception.Message); return }
    $w = $scr.Width -band -4; $h = $scr.Height -band -4
    try { $ocx.UpdateSessionDisplaySettings([uint32]$w, [uint32]$h, [uint32]$w, [uint32]$h, [uint32]0, [uint32]$script:ScalePct, [uint32]100) } catch { }
    Log ("{0} is full screen. Use the bar at the top of the screen, or press Ctrl+Alt+Break, to come back." -f $s.Name)
}

# ---------------- A session in its own window (moves there live, without reconnecting) ----------------
function Show-Session($s) {
    if ($s.Window) { if ($s.Window.WindowState -eq 'Minimized') { $s.Window.WindowState = 'Normal' }; $s.Window.Activate(); return }
    $script:Tabs.SelectedTab = $s.Ws.Page
    if ($s.Ws.Tiles.Count -gt 1 -and $s.Ws.Focused -and $s.Ws.Focused -ne $s) { $s.Ws.Focused = $s; Layout-Workspace $s.Ws }
}
function Open-SessionWindow($s) {
    if ($s.Window) { Show-Session $s; return }
    $w = New-Object System.Windows.Forms.Form
    $w.Text = "$($s.Name) - VM Deck"; $w.ClientSize = New-Object System.Drawing.Size(1280, 800); $w.StartPosition = 'CenterScreen'; $w.Icon = $script:Form.Icon; $w.Tag = $s
    $w.add_FormClosing({ param($sender, $e) Close-SessionWindow $sender.Tag })
    $hold = New-Object System.Windows.Forms.Panel; $hold.Dock = 'Fill'; $hold.BackColor = [System.Drawing.Color]::Black
    $l = New-Object System.Windows.Forms.Label; $l.Text = "$($s.Name) is open in its own window."; $l.ForeColor = [System.Drawing.Color]::White; $l.AutoSize = $true; $l.Location = New-Object System.Drawing.Point(16, 16)
    $b = New-Object System.Windows.Forms.Button; $b.Text = 'Bring it back here'; $b.AutoSize = $true; $b.Location = New-Object System.Drawing.Point(16, 44); $b.BackColor = [System.Drawing.SystemColors]::Control; $b.Tag = $s
    $b.add_Click({ param($sender, $e) $sender.Tag.Window.Close() })
    $hold.Controls.AddRange(@($l, $b))
    $s.Window = $w; $s.Holder = $hold
    $w.Show()
    $s.Tile.Controls.Remove($s.Panel); $w.Controls.Add($s.Panel)
    $s.Tile.Controls.Add($hold); $s.Tile.Controls.SetChildIndex($hold, 0)
    $s.ResizeAt = (Get-Date).AddMilliseconds(700)
    Log "$($s.Name) is in its own window. Close the window to put it back in its tab."
}
# Puts the session back in its tab. Called while its window closes.
function Close-SessionWindow($s) {
    $w = $s.Window; if (-not $w) { return }
    $s.Window = $null
    $w.Controls.Remove($s.Panel)
    $s.Tile.Controls.Remove($s.Holder); $s.Holder.Dispose(); $s.Holder = $null
    $s.Tile.Controls.Add($s.Panel); $s.Tile.Controls.SetChildIndex($s.Panel, 0)
    $s.ResizeAt = (Get-Date).AddMilliseconds(700)
}
function Send-CtrlAltDel($s) {
    if ($s.LastState -ne 1) { Log "$($s.Name) isn't connected yet."; return }
    if ($s.Login.Auth -eq 'Console') { Start-Hv @{ Op = 'cad'; Id = $s.Vm.Entry.id } { param($r, $c) if ($r.Error) { Log ("Could not send Ctrl+Alt+Del: " + $r.Error) } } $null; return }
    # Remote Desktop turns Ctrl+Alt+End into Ctrl+Alt+Del
    if ($s.Window) { $s.Window.Activate() }
    [void]$s.Ax.Focus(); [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200
    try { [System.Windows.Forms.SendKeys]::SendWait('^%{END}'); Log "Sent Ctrl+Alt+Del to $($s.Name)." } catch { Log ("Could not send Ctrl+Alt+Del: " + $_.Exception.Message) }
}
# Closes the session and connects again, letting the user take another way in
function Switch-Session($s) {
    $v = $s.Vm; $console = ($s.Login.Auth -eq 'Console')
    Close-Session $s
    if (-not $v.IsLocal) { Connect-OneVm $v $false $true; return }
    $now = Get-Entry $v.id; if (-not $now) { return }
    if ($console) { Connect-Local $now $false } else { Open-Console $now $false }
}

# ---------------- Overview (thumbnails of every open session) ----------------
function Sync-Overview {
    $script:OverviewFlow.SuspendLayout()
    foreach ($c in @($script:OverviewFlow.Controls)) { $script:OverviewFlow.Controls.Remove($c); $c.Dispose() }
    foreach ($s in @($script:Sessions)) {
        $card = New-Object System.Windows.Forms.Panel; $card.Size = New-Object System.Drawing.Size(340, 236); $card.Margin = New-Object System.Windows.Forms.Padding(8)
        $card.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 48); $card.Cursor = 'Hand'
        $pic = New-Object System.Windows.Forms.PictureBox; $pic.SetBounds(6, 6, 328, 190); $pic.SizeMode = 'Zoom'; $pic.BackColor = [System.Drawing.Color]::Black
        if ($s.Thumb) { $pic.Image = $s.Thumb }
        $cap = New-Object System.Windows.Forms.Label; $cap.SetBounds(6, 200, 328, 32); $cap.ForeColor = [System.Drawing.Color]::White; $cap.Text = $s.Name
        $card.Controls.AddRange(@($pic, $cap))
        foreach ($ctl in @($card, $pic, $cap)) { $ctl.Tag = $s; $ctl.add_Click({ param($sender, $e) $x = $sender.Tag; if (-not $x.Window -and $x.Ws.Tiles.Count -gt 1) { $x.Ws.Focused = $x; Layout-Workspace $x.Ws }; Show-Session $x }) }
        $s.Card = @{ Pic = $pic; Cap = $cap }
        $script:OverviewFlow.Controls.Add($card)
    }
    if (@($script:Sessions).Count -eq 0) {
        $e = New-Object System.Windows.Forms.Label; $e.AutoSize = $true; $e.ForeColor = [System.Drawing.Color]::Silver; $e.Margin = New-Object System.Windows.Forms.Padding(16)
        $e.Text = 'No open sessions. Connect to a VM and its live thumbnail appears here.'; $script:OverviewFlow.Controls.Add($e)
    }
    $script:OverviewFlow.ResumeLayout()
    $script:OverviewPage.Text = $(if (@($script:Sessions).Count) { "Overview ($(@($script:Sessions).Count))" } else { 'Overview' })
}

function Set-Thumb($s, $bmp) {
    $old = $s.Thumb; $s.Thumb = $bmp; $s.ThumbAt = Get-Date
    if ($s.Card) { $s.Card.Pic.Image = $bmp }
    if ($old) { $old.Dispose() }
}

function Update-Thumbnails {
    $overviewOpen = ($script:Tabs.SelectedTab -eq $script:OverviewPage)
    foreach ($s in @($script:Sessions)) {
        if (-not $s.Ax -or $s.LastState -ne 1) { if ($s.Card) { $s.Card.Cap.Text = "$($s.Name) - $($s.Status.Text)" }; continue }
        $shown = -not $s.Window -and ($script:Tabs.SelectedTab -eq $s.Ws.Page) -and $s.Tile.Visible -and $script:Form.WindowState -ne 'Minimized'
        $big = $null
        try {
            if ($shown) {
                $r = $s.Panel.RectangleToScreen($s.Panel.ClientRectangle)
                if ($r.Width -gt 16 -and $r.Height -gt 16) {
                    $big = New-Object System.Drawing.Bitmap($r.Width, $r.Height)
                    $g = [System.Drawing.Graphics]::FromImage($big); $g.CopyFromScreen($r.Location, [System.Drawing.Point]::Empty, $r.Size); $g.Dispose()
                }
            } elseif ($overviewOpen) {
                $big = [DeckNative]::CaptureWindow($s.Ax.Handle, $s.Panel.ClientSize.Width, $s.Panel.ClientSize.Height)
                if ($big -and [DeckNative]::IsBlank($big)) { $big.Dispose(); $big = $null }
            }
            if ($big) { Set-Thumb $s ([DeckNative]::Thumbnail($big, 640)); $big.Dispose() }
        } catch { if ($big) { $big.Dispose() } }
        if ($s.Card) {
            $age = if ($s.ThumbAt) { [int]((Get-Date) - $s.ThumbAt).TotalSeconds } else { -1 }
            $s.Card.Cap.Text = $(if ($age -lt 0) { "$($s.Name) - no preview yet (open its tab once)" } elseif ($age -gt 6) { "$($s.Name) - preview from ${age}s ago" } else { "$($s.Name) - live" })
        }
    }
}

# ---------------- UI ----------------
Load-Settings
Load-Favs
Load-Prefs
Load-Computers
Load-Locals
$script:Form = New-Object System.Windows.Forms.Form
$script:Form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$script:Form.AutoScaleMode = 'Dpi'
try { $gr = $script:Form.CreateGraphics(); $script:ScalePct = [int][Math]::Round($gr.DpiX / 96 * 100); $gr.Dispose() } catch { }
$script:Form.Text = "VM Deck $script:Version"; $script:Form.ClientSize = New-Object System.Drawing.Size(1280, 800); $script:Form.StartPosition = 'CenterScreen'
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
[void](New-Btn 'New VM...' 90 { New-LocalVm })
[void](New-Btn 'Add computer...' 110 { Edit-Computer $null })
$script:UpdateBtn = New-Btn 'Update available' 130 { Show-UpdateDialog }
$script:UpdateBtn.BackColor = [System.Drawing.Color]::Gold; $script:UpdateBtn.Visible = $false
[void](New-Btn 'About' 60 { Show-About })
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
$script:OverviewPage = New-Object System.Windows.Forms.TabPage; $script:OverviewPage.Text = 'Overview'
$script:OverviewFlow = New-Object System.Windows.Forms.FlowLayoutPanel; $script:OverviewFlow.Dock = 'Fill'; $script:OverviewFlow.AutoScroll = $true; $script:OverviewFlow.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$script:OverviewPage.Controls.Add($script:OverviewFlow)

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
$g.add_KeyDown({ param($sender, $e) if ($e.KeyCode -eq 'Return' -and -not $e.Control) { $e.Handled = $true; Connect-Vm } })
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Connect', $null, { Connect-Vm })
[void]$menu.Items.Add('Connect in a separate window', $null, { Connect-VmSeparate })
[void]$menu.Items.Add('Connect - choose how', $null, { foreach ($v in @(Get-SelectedVms)) { Connect-OneVm $v $false $true } })
[void]$menu.Items.Add('Start', $null, { Invoke-VmAction 'start' 'Start' })
[void]$menu.Items.Add('Stop (deallocate)', $null, { Invoke-VmAction 'deallocate' 'Stop' })
[void]$menu.Items.Add('Restart', $null, { Invoke-VmAction 'restart' 'Restart' })
$miScreen = $menu.Items.Add("Open the VM's own screen", $null, { foreach ($v in @(Get-SelectedVms | Where-Object { $_.IsLocal })) { if ($v.power -eq 'VM running') { Open-Console $v $false } else { Log "$($v.name) isn't running." } } })
$miOff = $menu.Items.Add('Force off', $null, { Invoke-LocalPower 'off' @(Get-SelectedVms | Where-Object { $_.IsLocal }) })
$miDel = $menu.Items.Add('Delete VM...', $null, { Remove-LocalVms })
[void]$menu.Items.Add('Connection settings...', $null, { Show-LoginSettings })
[void]$menu.Items.Add('Forget saved password', $null, { $sel = @(Get-SelectedVms); foreach ($v in $sel) { Remove-Cred $v.id.ToLower() }; if ($sel.Count) { Log ("Saved password removed for " + (($sel | ForEach-Object { $_.name }) -join ', ') + '.') } })
$miRem = $menu.Items.Add('Remove computer', $null, { Remove-Computers })
[void]$menu.Items.Add('Add / remove favorite', $null, { foreach ($v in @(Get-SelectedVms)) { Toggle-Fav $v.id.ToLower() }; Fill-Grid })
$menu.add_Opening({
    $sel = @(Get-SelectedVms); $mine = [bool]@($sel | Where-Object { $_.IsLocal }).Count
    $miScreen.Visible = $mine; $miOff.Visible = $mine; $miDel.Visible = $mine
    $miRem.Visible = [bool]@($sel | Where-Object { $_.IsOther }).Count
})
$g.ContextMenuStrip = $menu
$g.add_CellMouseDown({ param($sender, $e)
    if ($e.Button -eq 'Right' -and $e.RowIndex -ge 0 -and -not $sender.Rows[$e.RowIndex].Selected) { $sender.ClearSelection(); $sender.Rows[$e.RowIndex].Selected = $true }
})
$script:EmptyLabel = New-Object System.Windows.Forms.Label; $script:EmptyLabel.Dock = 'Bottom'; $script:EmptyLabel.Height = 60; $script:EmptyLabel.TextAlign = 'MiddleCenter'; $script:EmptyLabel.BackColor = [System.Drawing.Color]::White; $script:EmptyLabel.ForeColor = [System.Drawing.Color]::DimGray; $script:EmptyLabel.Visible = $false
$vmPage.Controls.Add($g); $vmPage.Controls.Add($script:EmptyLabel)

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true; $script:LogBox.ReadOnly = $true; $script:LogBox.ScrollBars = 'Vertical'; $script:LogBox.Dock = 'Fill'
$script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$logPage.Controls.Add($script:LogBox)
$script:Tabs.TabPages.AddRange(@($vmPage, $script:OverviewPage, $logPage))

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$script:StatusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel; $script:StatusLabel.Spring = $true; $script:StatusLabel.TextAlign = 'MiddleLeft'
$script:CountLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
[void]$statusStrip.Items.Add($script:StatusLabel); [void]$statusStrip.Items.Add($script:CountLabel)

$script:Form.Controls.Add($script:Tabs); $script:Form.Controls.Add($tool); $script:Form.Controls.Add($statusStrip)

# Shortcuts, only while the VM list is showing so they never take keys away from a session
$script:Form.KeyPreview = $true
$script:Form.add_KeyDown({ param($sender, $e)
    if ($script:Tabs.SelectedTab -ne $vmPage) { return }
    $act = if ($e.KeyCode -eq 'F5' -or ($e.Control -and $e.KeyCode -eq 'R')) { { Refresh-Vms } }
           elseif ($e.Control -and $e.Shift -and $e.KeyCode -eq 'N') { { Edit-Computer $null } }
           elseif ($e.Control -and $e.KeyCode -eq 'N') { { New-LocalVm } }
    if ($act) { $e.Handled = $true; $e.SuppressKeyPress = $true; & $act }
})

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
    Watch-Locals
    Watch-HvSetup
    foreach ($x in @($script:ExtProcs)) {
        if ($x.Proc.HasExited) {
            [void]$script:ExtProcs.Remove($x)
            if ($x.Proc.ExitCode -ne 0) { Log ("{0}: Bastion connection ended with an error - {1}" -f $x.Name, (Get-LogTail $x.Log)) }
        }
    }
    if ($script:LoginProc -and $script:LoginProc.HasExited) { $script:LoginProc = $null; Refresh-Vms }
})
$thumbs = New-Object System.Windows.Forms.Timer; $thumbs.Interval = 2000
$thumbs.add_Tick({ Update-Thumbnails })
$auto = New-Object System.Windows.Forms.Timer; $auto.Interval = 15000
$auto.add_Tick({ if ((Get-Date) -lt $script:FastUntil -and -not $script:Loading) { Refresh-Vms } })

$script:Form.add_Shown({
    $pump.Start(); $auto.Start(); $thumbs.Start()
    Sync-Overview
    Fill-Grid
    if ($script:LocalLoadErr) { Log $script:LocalLoadErr }
    Check-Updates $false
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        $a = [System.Windows.Forms.MessageBox]::Show("The Azure CLI isn't installed. Install it now? (Windows asks for admin rights.)`n`nReopen VM Deck when it finishes.", 'VM Deck', 'YesNo', 'Question')
        if ($a -eq 'Yes') { Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -Command winget install --exact --id Microsoft.AzureCLI --accept-source-agreements --accept-package-agreements; Read-Host Done - press Enter' }
        Log 'Azure CLI not found.'
        return
    }
    Refresh-Vms
})
$script:Form.add_FormClosing({ param($sender, $e)
    if (-not $script:NoQuitPrompt -and $e.CloseReason -eq 'UserClosing') {
        $n = @($script:Sessions | Where-Object { $_.LastState -eq 1 }).Count
        $on = @($script:Locals.Values | Where-Object { $_.power -eq 'VM running' }).Count
        $why = @()
        if ($n) { $why += "This disconnects $n open session(s). The VMs keep running." }
        if ($on) { $why += "$on VM(s) on this PC keep running in the background, using memory. Shut them down first if you don't want that." }
        if ($why.Count -and [System.Windows.Forms.MessageBox]::Show("Quit VM Deck?`n`n" + ($why -join "`n`n"), 'VM Deck', 'OKCancel', 'Question') -ne 'OK') { $e.Cancel = $true; return }
    }
    foreach ($s in @($script:Sessions)) { $s.Closing = $true; try { if ($s.Ax.Ocx.Connected -ne 0) { $s.Ax.Ocx.Disconnect() } } catch { }; Stop-Tunnel $s }
    $pump.Stop(); $auto.Stop(); $thumbs.Stop()
})

[System.Windows.Forms.Application]::Run($script:Form)
$script:Pool.Close()
