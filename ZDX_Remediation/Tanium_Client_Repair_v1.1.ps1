# ZDX Tanium Client Repair
# Version 1.1 - REMEDIATION (makes changes) - ASCII
# Created by: Sinan Aldulaimi
# Fixes devices that have the Tanium Client installed but do not report to Tanium
# because the "Tanium Client" service is stopped. Sets the service to Automatic,
# starts it, confirms it stays running, and reports the Tanium server setting,
# server connectivity and recent service stop/crash events (to find the cause).
# Never reinstalls, never changes Tanium configuration, never restarts the device.
# Run with Elevated Permissions (System Account).

$ErrorActionPreference = "SilentlyContinue"
$Version = "1.1"
# v1.1: if the service will not start, reports the exact start error (Windows error code),
#       service start-failure events, Tanium Application log errors and the last lines
#       of the Tanium Client log, so the real cause is visible in the ZDX output.

# ---------------- Settings ----------------
$DryRun          = $false   # $true = report only, change nothing
$StayRunningSecs = 30       # after starting, confirm the service is still running after this many seconds
$TestServerPort  = $true    # test a TCP connection to the Tanium server (read only)
$EventDays       = 30       # look-back window for service stop/crash events
$LogTailLines    = 25       # last lines of the Tanium Client log to show if the service fails
$WriteLocalLog   = $true    # also save the output to C:\ProgramData\ZDX_Remediation\Logs on the device
# ------------------------------------------

$StartTime = Get-Date
if (-not $env:SystemRoot) { $env:SystemRoot = "C:\Windows" }
if (-not $env:ProgramData) { $env:ProgramData = "C:\ProgramData" }
$ServiceName = "Tanium Client"
$RegPath = "HKLM:\SOFTWARE\WOW6432Node\Tanium\Tanium Client"
$Findings = New-Object System.Collections.ArrayList
function Add-Finding { param([string]$Level, [string]$Text) [void]$Findings.Add("[$Level] $Text") }

function Test-IsLink {
    param([string]$Path)
    $a = ([IO.FileInfo]$Path).Attributes
    return ([int]$a -ne -1 -and [bool]($a -band [IO.FileAttributes]::ReparsePoint))
}

# Writes the output to C:\ProgramData\ZDX_Remediation\Logs. The folders are locked to SYSTEM and
# Administrators, and logging is skipped if a folder or the file is a link or was
# created by someone else, so a user cannot redirect this SYSTEM write elsewhere.
function Write-LocalLog {
    param([string]$Name, [string]$Text)
    try {
        $trusted = @("S-1-5-18", "S-1-5-32-544")
        $base = Join-Path $env:ProgramData "ZDX_Remediation"
        $dir = Join-Path $base "Logs"
        foreach ($d in @($base, $dir)) {
            if (-not (Test-Path -LiteralPath $d)) {
                New-Item -ItemType Directory -Path $d -Force | Out-Null
                $acl = New-Object System.Security.AccessControl.DirectorySecurity
                $acl.SetAccessRuleProtection($true, $false)
                foreach ($sid in $trusted) {
                    $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
                    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")))
                }
                Set-Acl -LiteralPath $d -AclObject $acl
            }
            if (Test-IsLink $d) { return $null }
            $owner = (Get-Acl -LiteralPath $d).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if ($trusted -notcontains $owner) { return $null }
        }
        $file = Join-Path $dir "$Name.log"
        if ((Test-Path -LiteralPath $file) -and (Test-IsLink $file)) { return $null }
        if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt 2MB) {
            Move-Item -LiteralPath $file -Destination "$file.old" -Force
        }
        Add-Content -LiteralPath $file -Value ($Text + [Environment]::NewLine) -Encoding ASCII
        return $file
    } catch { return $null }
}

function Get-SvcInfo {
    $s = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'"
    if (-not $s) { return $null }
    return [pscustomobject]@{ State = $s.State; StartMode = $s.StartMode; ExitCode = $s.ExitCode; Path = $s.PathName }
}

# ---------------- Discovery ----------------
$IsElevated = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$Context = [Security.Principal.WindowsIdentity]::GetCurrent().Name

$Before = Get-SvcInfo
$Reg = Get-ItemProperty -Path $RegPath
$ServerName = $Reg.ServerName
$ServerList = $Reg.ServerNameList
$ClientVersion = $Reg.Version
$LastInstall = $Reg.LastInstall

# ---------------- Repair ----------------
$Status = "UNKNOWN"
$After = $Before
if (-not $Before) {
    $Status = "NOT INSTALLED"
    Add-Finding "FAIL" "Tanium Client service not found. The client is not installed; it needs the Tanium Intune package. Nothing was changed."
} elseif (-not $IsElevated) {
    $Status = "NOT RUN - NEEDS SYSTEM"
    Add-Finding "FAIL" "Script is not running with elevated rights ($Context). Enable 'Run with Elevated Permissions (System Account)' in ZDX. Nothing was changed."
} elseif ($Before.State -eq "Running" -and $Before.StartMode -eq "Auto") {
    $Status = "HEALTHY - NO ACTION NEEDED"
    Add-Finding "OK" "Tanium Client service is already running and set to Automatic."
} elseif ($DryRun) {
    $Status = "DRY RUN - WOULD FIX"
    Add-Finding "INFO" "Dry run: would set the service to Automatic and start it (currently $($Before.State)/$($Before.StartMode))."
} else {
    if ($Before.StartMode -ne "Auto") {
        Set-Service -Name $ServiceName -StartupType Automatic
        Add-Finding "FIX" "Start type changed from $($Before.StartMode) to Automatic."
    }
    if ($Before.State -ne "Running") {
        try { Start-Service -Name $ServiceName -ErrorAction Stop } catch { $StartError = $_.Exception.Message }
        $svc = Get-Service -Name $ServiceName
        try { $svc.WaitForStatus("Running", [TimeSpan]::FromSeconds(60)) } catch {}
        $svc.Refresh()
        if ($svc.Status -ne "Running") {
            # sc.exe shows the Windows error code (e.g. FAILED 1053) that Start-Service hides
            $ScOutput = ((& "$env:SystemRoot\System32\sc.exe" start "$ServiceName" 2>&1) | Out-String) -replace "\s+", " "
        } else {
            Start-Sleep -Seconds $StayRunningSecs
        }
    }
    $After = Get-SvcInfo
    if ($After.State -eq "Running") {
        $Status = "FIXED"
        Add-Finding "FIX" "Tanium Client service started and still running after $StayRunningSecs seconds."
    } else {
        $Status = "FAILED"
        Add-Finding "FAIL" "Tanium Client service did not start or did not stay running (now $($After.State), exit code $($After.ExitCode)). See the start error, events and client log below for the cause."
    }
}

# ---------------- Server check (read only) ----------------
$PortResult = "Not tested"
if ($Before) {
    if (-not $ServerName) {
        Add-Finding "WARN" "No Tanium server is configured in the registry."
    } elseif ($ServerName -notlike "*.cloud.tanium.com") {
        Add-Finding "WARN" "Tanium server is '$ServerName' (not a cloud.tanium.com address). Check with the Tanium team."
    }
    if ($TestServerPort -and $ServerName) {
        $port = 17472
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $ar = $client.BeginConnect($ServerName, $port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(5000) -and $client.Connected) {
                $PortResult = "OK ($ServerName`:$port reachable)"
            } else {
                $PortResult = "FAILED ($ServerName`:$port not reachable in 5 s)"
                Add-Finding "WARN" "Cannot reach the Tanium server on port $port. Check network/Zscaler; the client cannot report until it can connect."
            }
        } catch {
            $PortResult = "FAILED ($($_.Exception.Message))"
            Add-Finding "WARN" "Cannot reach the Tanium server on port $port."
        } finally { $client.Close() }
    }
}

# ---------------- Why did it stop? (read only) ----------------
# 7000/7009/7011/7022/7023/7024 = service failed to start / timed out / terminated with error,
# 7031/7034 = service crashed, 7036 = service entered stopped state, 7040 = start type changed.
$EventLines = @()
if ($Before) {
    $since = (Get-Date).AddDays(-$EventDays)
    $ev = Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "Service Control Manager"; Id = 7000, 7009, 7011, 7022, 7023, 7024, 7031, 7034, 7036, 7040; StartTime = $since } -MaxEvents 2000 |
        Where-Object { $_.Message -like "*Tanium Client*" -and ($_.Id -ne 7036 -or $_.Message -like "*stopped*") } |
        Select-Object -First 8
    foreach ($e in $ev) {
        $msg = ($e.Message -replace "\s+", " ")
        if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) }
        $EventLines += "  $($e.TimeCreated.ToString('yyyy-MM-dd HH:mm'))  ID $($e.Id)  $msg"
    }
    if (-not $EventLines) { $EventLines = @("  No Tanium Client service events in the last $EventDays days (it may have been stopped before that).") }
}

# ---------------- Client details if it will not run (read only) ----------------
$AppLines = @(); $LogLines = @(); $ExeInfo = ""
if ($Before -and $After -and $After.State -ne "Running") {
    $exe = $null
    if ($Before.Path -match '^\s*"?([^"]+?\.exe)') { $exe = $Matches[1] }
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        $ExeInfo = "$exe (file version $((Get-Item -LiteralPath $exe).VersionInfo.FileVersion))"
    } else {
        $ExeInfo = "NOT FOUND: $exe"
        Add-Finding "FAIL" "The Tanium Client program file is missing. The client must be reinstalled."
    }
    $app = Get-WinEvent -FilterHashtable @{ LogName = "Application"; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-$EventDays) } -MaxEvents 3000 |
        Where-Object { $_.ProviderName -like "*Tanium*" -or $_.Message -like "*Tanium*" } | Select-Object -First 5
    foreach ($e in $app) {
        $msg = ($e.Message -replace "\s+", " ")
        if ($msg.Length -gt 160) { $msg = $msg.Substring(0, 160) }
        $AppLines += "  $($e.TimeCreated.ToString('yyyy-MM-dd HH:mm'))  $($e.ProviderName) ID $($e.Id)  $msg"
    }
    if (-not $AppLines) { $AppLines = @("  None in the last $EventDays days.") }
    if ($exe) {
        $logDir = Join-Path (Split-Path $exe -Parent) "Logs"
        $log = Get-ChildItem -LiteralPath $logDir -Filter "log*.txt" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($log) {
            $LogLines += "  File: $($log.FullName) (last written $($log.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))"
            foreach ($l in (Get-Content -LiteralPath $log.FullName -Tail $LogTailLines)) {
                if ($l.Length -gt 180) { $l = $l.Substring(0, 180) }
                $LogLines += "  $l"
            }
        } else { $LogLines = @("  No log file found in $logDir") }
    }
}

# ---------------- Output ----------------
$fmt = { param($i) if ($i) { "$($i.State) / $($i.StartMode)" } else { "Not installed" } }
$Lines = @(
"ZDX Tanium Client Repair v$Version (Created by: Sinan Aldulaimi)",
"Device  : $env:COMPUTERNAME",
"Run as  : $Context",
"Dry Run : $DryRun",
"STATUS  : $Status",
"",
"Service before : $(& $fmt $Before)",
"Service after  : $(& $fmt $After)",
"Client version : $ClientVersion",
"Last install   : $LastInstall",
"Server         : $ServerName",
"Server list    : $ServerList",
"Server port    : $PortResult",
"Start error    : $(if ($StartError) { $StartError } else { 'None' })",
"sc.exe start   : $(if ($ScOutput) { $ScOutput.Trim() } else { 'Not needed' })",
"Client program : $(if ($ExeInfo) { $ExeInfo } else { 'Not checked (service running)' })",
"",
"Findings:"
) + $Findings + @("", "Recent Tanium Client service events (start failures, stops, crashes):") + $EventLines + @("", "Tanium errors in the Application log:") + $AppLines + @("", "Tanium Client log (last lines):") + $LogLines + @(
"",
"Next step: if FIXED, the device should show in Tanium within 10-15 minutes.",
"Runtime: $([int]((Get-Date) - $StartTime).TotalSeconds) s"
)
$Output = $Lines -join [Environment]::NewLine

if ($WriteLocalLog) { [void](Write-LocalLog "Tanium_Client_Repair" $Output) }

# Same ZDX output/result API pattern as the other ZDX remediation scripts.
Set-ZOutput $Output
Set-ZResult -Status Success -Message "Tanium Client Repair completed. Status: $Status"
