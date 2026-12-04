#Requires -Version 5.1
<#
.SYNOPSIS
    Intune RSOP - shows what Intune targets at a device and what the device reports back.

.DESCRIPTION
    Intune has no rsop.msc. This script builds a "resultant set of policy" view for one device, or a
    list of devices, using Microsoft Graph REST calls only (no Microsoft.Graph PowerShell modules).
    A read-only Intune role is enough.

    What it collects for each device
      Reported by the device (Intune reporting API - what is actually applied, with per-setting status)
        - Device configuration profiles (templates, custom OMA-URI, certificates, Wi-Fi/VPN, WUfB update rings)
        - Settings catalog policies, including the endpoint security policies built on it
          (antivirus, firewall, ASR, EDR, disk encryption, account protection / LAPS, EPM, baselines)
        - Administrative templates (ADMX)
        - Legacy endpoint security intents / security baselines
        - Compliance policies (and per-setting state where Intune returns it)
        - Apps: install state and assignment intent
        - Remediations (proactive remediation) run state and script output
        - Platform scripts (PowerShell / macOS shell) run state
      Evaluated from assignments (what is targeted at the device, whether or not it has reported yet)
        - Everything above, plus Windows feature / quality / driver update profiles,
          Autopilot deployment profiles, enrollment configurations (ESP, restrictions, limits) and app configuration
        - The script reads the device's Entra group membership (device + primary user, nested groups included)
          and checks include / exclude / All devices / All users assignments against it.
          Assignment filters are listed but NOT evaluated.

    Output per device: an interactive single-file HTML report (search, filter, per-setting view, CSV export),
    a flat CSV (one row per setting), and optionally JSON. With several devices an index.html is also written.

.PARAMETER Gui
    Open the window (sign in, choose devices, options, run). This is the default when the script is started with no parameters on Windows.

.PARAMETER ShowConsole
    Keep the PowerShell window visible while the window is open (it is hidden by default, which helps when troubleshooting).

.PARAMETER NoGui
    Never open the window; prompt in the console instead.

.PARAMETER DeviceName
    One or more Intune device names (or Intune device IDs). A trailing * matches a prefix (PC-00*), and a user's email address lists all of that user's devices. If omitted and no list is given, the window opens (or you are prompted with -NoGui).

.PARAMETER DeviceListPath
    Text file with one device name per line (# starts a comment), or a .csv with a DeviceName / Name column. Relative paths are resolved against the script folder.

.PARAMETER OutputPath
    Output folder. Default: <script folder>\Output\yyyyMMdd

.PARAMETER Format
    Html, Csv, Json (any combination). Default: Html, Csv.

.PARAMETER AuthMode
    Interactive   Browser sign-in (auth code + PKCE) - default
    DeviceCode    Device code flow (many tenants block this with Conditional Access)
    AccessToken   Use -AccessToken (for example from Graph Explorer or another tool)
    ClientSecret  App-only, with -TenantId, -ClientId and -ClientSecret (app needs the Read.All application permissions)

.PARAMETER ClientId
    App registration to sign in with. Default is the public "Microsoft Graph Command Line Tools" app (the same one
    Connect-MgGraph uses). Use your own app registration if your tenant restricts that one.

.PARAMETER Categories
    Limit what is collected: Config, Compliance, Apps, Scripts, Remediations, Updates, Enrollment, AppConfig. Default: all.

.PARAMETER SkipAssignmentEvaluation
    Report only what the device reports (no tenant-wide policy catalogue, no group evaluation). Much faster.

.PARAMETER SkipSettingDetail
    Do not fetch per-setting status. Much faster, policy-level only.

.PARAMETER HideExcluded
    Do not list policies that are assigned but excluded for this device.

.PARAMETER NoOpen
    Do not open the report in the browser when finished.

.PARAMETER Cloud
    Global (default), USGov, USGovDoD, China.

.EXAMPLE
    .\Get-IntuneRSOP.ps1 -DeviceName PC-0042

.EXAMPLE
    .\Get-IntuneRSOP.ps1 -DeviceListPath .\devices.txt -Format Html,Csv,Json -OutputPath D:\RSOP

.EXAMPLE
    .\Get-IntuneRSOP.ps1 -DeviceName PC-0042 -AuthMode DeviceCode -SkipAssignmentEvaluation

.NOTES
    Author  : Eswar Koneti (original, 2024); v2 rewritten for direct Graph REST calls.
    Reports : The per-setting and per-policy status comes from Intune's reporting endpoints under
              /beta/deviceManagement/reports. Microsoft does not document most of them and they can change.
              If a call fails the script records a note in the report and carries on with the rest.
    Rights  : The signed-in account needs an Intune role that can read devices, policies and apps
              (for example Read Only Operator) plus directory read access to groups and devices.
#>
[CmdletBinding()]
param(
    [switch]$Gui,
    [switch]$NoGui,
    [switch]$ShowConsole,
    [string[]]$DeviceName,
    [string]$DeviceListPath,
    [string]$OutputPath,
    [ValidateSet('Html', 'Csv', 'Json')][string[]]$Format = @('Html', 'Csv'),
    [ValidateSet('Interactive', 'DeviceCode', 'AccessToken', 'ClientSecret')][string]$AuthMode = 'Interactive',
    [string]$TenantId = 'organizations',
    [string]$ClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e',
    [string]$ClientSecret,
    [string]$AccessToken,
    [ValidateSet('Config', 'Compliance', 'Apps', 'Scripts', 'Remediations', 'Updates', 'Enrollment', 'AppConfig')][string[]]$Categories = @('Config', 'Compliance', 'Apps', 'Scripts', 'Remediations', 'Updates', 'Enrollment', 'AppConfig'),
    [switch]$SkipAssignmentEvaluation,
    [switch]$SkipSettingDetail,
    [switch]$HideExcluded,
    [switch]$NoOpen,
    [ValidateSet('Global', 'USGov', 'USGovDoD', 'China')][string]$Cloud = 'Global'
)

$ErrorActionPreference = 'Stop'
$script:Version = '2.0.0'
$script:Dir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$CloudMap = @{
    Global   = @{ Graph = 'https://graph.microsoft.com'; Login = 'https://login.microsoftonline.com' }
    USGov    = @{ Graph = 'https://graph.microsoft.us'; Login = 'https://login.microsoftonline.us' }
    USGovDoD = @{ Graph = 'https://dod-graph.microsoft.us'; Login = 'https://login.microsoftonline.us' }
    China    = @{ Graph = 'https://microsoftgraph.chinacloudapi.cn'; Login = 'https://login.chinacloudapi.cn' }
}
$script:GraphBase = $CloudMap[$Cloud].Graph
$script:LoginBase = $CloudMap[$Cloud].Login

# Delegated permissions (all read-only). Your Intune RBAC role still decides what you can actually see.
$script:RequiredScopes = @(
    'DeviceManagementManagedDevices.Read.All',
    'DeviceManagementConfiguration.Read.All',
    'DeviceManagementApps.Read.All',
    'DeviceManagementServiceConfig.Read.All',
    'DeviceManagementScripts.Read.All',
    'Device.Read.All',
    'User.Read.All',
    'GroupMember.Read.All'
)

$script:Auth = @{ Mode = $AuthMode; AccessToken = $null; RefreshToken = $null; Expires = [datetime]::MinValue; CanRefresh = $false; Upn = ''; TenantId = '' }
$script:Notes = New-Object System.Collections.Generic.List[string]
$script:ReportPageSize = 50
$script:ZeroGuid = '00000000-0000-0000-0000-000000000000'

#region ------------------------------------------------------------------ console helpers
function Write-Step {
    param([string]$Text)
    Test-Cancel
    Write-Host $Text -ForegroundColor Cyan
}
function Write-Ok {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Green
}
$script:Ui = $null
$script:CancelRequested = $false
$script:CatalogCache = $null
$script:Busy = $false
$script:EvalErrors = 0

function Invoke-UiPump {
    if ($script:Ui) { [System.Windows.Forms.Application]::DoEvents() }
}

function Test-Cancel {
    Invoke-UiPump
    if ($script:CancelRequested) { throw 'Cancelled by user.' }
}

function Wait-Ui {
    param([double]$Seconds)
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) {
        Test-Cancel
        Start-Sleep -Milliseconds 200
    }
}

function Add-Note {
    param([string]$Text, [switch]$Quiet)
    $script:Notes.Add($Text)
    if (-not $Quiet) { Write-Host "  ! $Text" -ForegroundColor Yellow }
}
#endregion

#region ------------------------------------------------------------------ authentication
function ConvertTo-Base64Url {
    param([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-JwtPayload {
    param([string]$Jwt)
    try {
        $p = $Jwt.Split('.')[1].Replace('-', '+').Replace('_', '/')
        switch ($p.Length % 4) { 2 { $p += '==' } 3 { $p += '=' } }
        return ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json)
    }
    catch { return $null }
}

function Get-ErrorText {
    param($ErrorRecord)
    $t = $null
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $t = $ErrorRecord.ErrorDetails.Message }
    if (-not $t) {
        try { $s = $ErrorRecord.Exception.Response.GetResponseStream(); $s.Position = 0; $t = (New-Object IO.StreamReader($s)).ReadToEnd() } catch { }
    }
    if (-not $t) { $t = $ErrorRecord.Exception.Message }
    try {
        $j = $t | ConvertFrom-Json
        if ($j.error.message) { return "$($j.error.code): $($j.error.message)" }
        if ($j.error_description) { return [string]$j.error_description }
    }
    catch { }
    return [string]$t
}

function Get-HttpStatus {
    param($ErrorRecord)
    try { return [int]$ErrorRecord.Exception.Response.StatusCode } catch { return 0 }
}

function Read-ResponseText {
    param($Response)
    try {
        $ms = $Response.RawContentStream
        $ms.Position = 0
        return (New-Object IO.StreamReader($ms, [Text.Encoding]::UTF8)).ReadToEnd()
    }
    catch { return [string]$Response.Content }
}

# Token endpoint call. Returns the parsed response, or throws an object with .oauthError for pending/slow_down handling.
function Invoke-OAuth {
    param([string]$Url, [hashtable]$Form)
    try {
        $r = Invoke-WebRequest -Uri $Url -Method POST -Body $Form -ContentType 'application/x-www-form-urlencoded' -UseBasicParsing -ErrorAction Stop
        return ((Read-ResponseText $r) | ConvertFrom-Json)
    }
    catch {
        $txt = $null
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $txt = $_.ErrorDetails.Message }
        $j = $null
        try { $j = $txt | ConvertFrom-Json } catch { }
        $ex = New-Object System.Exception(("Token request failed: " + $(if ($j.error_description) { $j.error_description } else { $_.Exception.Message })))
        $ex.Data['oauthError'] = $(if ($j) { [string]$j.error } else { '' })
        throw $ex
    }
}

function Set-AuthResult {
    param($Token)
    $script:Auth.AccessToken = $Token.access_token
    if ($Token.refresh_token) { $script:Auth.RefreshToken = $Token.refresh_token; $script:Auth.CanRefresh = $true }
    $script:Auth.Expires = (Get-Date).AddSeconds([int]$Token.expires_in)
}

function Get-ScopeString { ($script:RequiredScopes | ForEach-Object { "$($script:GraphBase)/$_" }) -join ' ' }

function Connect-Interactive {
    $port = Get-Random -Minimum 49200 -Maximum 65000
    $redirect = "http://localhost:$port"
    $bytes = New-Object byte[] 48
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $verifier = ConvertTo-Base64Url $bytes
    $challenge = ConvertTo-Base64Url ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier)))
    $state = [guid]::NewGuid().ToString('N')
    $scope = (Get-ScopeString) + ' offline_access'
    $authUrl = "$($script:LoginBase)/$TenantId/oauth2/v2.0/authorize?client_id=$ClientId&response_type=code" +
    "&redirect_uri=$([uri]::EscapeDataString($redirect))&response_mode=query&scope=$([uri]::EscapeDataString($scope))" +
    "&state=$state&code_challenge=$challenge&code_challenge_method=S256&prompt=select_account"

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("$redirect/")
    $listener.Start()
    try {
        Write-Host "Opening the browser to sign in. If nothing opens, paste this address into a browser:" -ForegroundColor Yellow
        Write-Host $authUrl
        try { Start-Process $authUrl } catch { }
        $ctxTask = $listener.GetContextAsync()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $ctxTask.IsCompleted -and $sw.Elapsed.TotalSeconds -lt 240) { Wait-Ui 0.25 }
        if (-not $ctxTask.IsCompleted) { throw 'Timed out waiting for browser sign-in.' }
        $ctx = $ctxTask.Result
        $q = $ctx.Request.QueryString
        $html = '<html><body style="font-family:Segoe UI,Arial;padding:40px"><h2>Signed in</h2><p>You can close this tab and return to PowerShell.</p></body></html>'
        if ($q['error']) { $html = "<html><body style='font-family:Segoe UI,Arial;padding:40px'><h2>Sign-in failed</h2><p>$([System.Net.WebUtility]::HtmlEncode($q['error_description']))</p></body></html>" }
        $buf = [Text.Encoding]::UTF8.GetBytes($html)
        $ctx.Response.ContentType = 'text/html; charset=utf-8'
        $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
        $ctx.Response.Close()
        if ($q['error']) { throw "Sign-in failed: $($q['error']) $($q['error_description'])" }
        if ($q['state'] -ne $state) { throw 'Sign-in state mismatch. Try again.' }
        $code = $q['code']
    }
    finally { $listener.Stop(); $listener.Close() }

    $tok = Invoke-OAuth "$($script:LoginBase)/$TenantId/oauth2/v2.0/token" @{
        client_id = $ClientId; grant_type = 'authorization_code'; code = $code
        redirect_uri = $redirect; code_verifier = $verifier; scope = $scope
    }
    Set-AuthResult $tok
}

function Connect-DeviceCode {
    $scope = (Get-ScopeString) + ' offline_access'
    $dc = Invoke-OAuth "$($script:LoginBase)/$TenantId/oauth2/v2.0/devicecode" @{ client_id = $ClientId; scope = $scope }
    Write-Host ''
    Write-Host $dc.message -ForegroundColor Yellow
    if ($script:Ui) { Show-DeviceCodeUi $dc }
    $interval = [int]$dc.interval; if ($interval -lt 1) { $interval = 5 }
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    while ((Get-Date) -lt $deadline) {
        Wait-Ui $interval
        try {
            $tok = Invoke-OAuth "$($script:LoginBase)/$TenantId/oauth2/v2.0/token" @{
                client_id = $ClientId; grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; device_code = $dc.device_code
            }
            Set-AuthResult $tok
            return
        }
        catch {
            $e = [string]$_.Exception.Data['oauthError']
            if ($e -eq 'authorization_pending') { continue }
            if ($e -eq 'slow_down') { $interval += 5; continue }
            throw
        }
    }
    throw 'Device code expired before sign-in completed.'
}

function Get-TokenClientSecret {
    if (-not $ClientSecret -or $TenantId -eq 'organizations') { throw 'AuthMode ClientSecret needs -TenantId (a tenant ID or domain), -ClientId and -ClientSecret.' }
    $tok = Invoke-OAuth "$($script:LoginBase)/$TenantId/oauth2/v2.0/token" @{
        client_id = $ClientId; client_secret = $ClientSecret; grant_type = 'client_credentials'; scope = "$($script:GraphBase)/.default"
    }
    Set-AuthResult $tok
}

function Update-Token {
    if ($script:Auth.Mode -eq 'AccessToken') { return }
    if ($script:Auth.Expires -gt (Get-Date).AddMinutes(5)) { return }
    if ($script:Auth.Mode -eq 'ClientSecret') { Get-TokenClientSecret; return }
    if ($script:Auth.RefreshToken) {
        $tok = Invoke-OAuth "$($script:LoginBase)/$TenantId/oauth2/v2.0/token" @{
            client_id = $ClientId; grant_type = 'refresh_token'; refresh_token = $script:Auth.RefreshToken
            scope = ((Get-ScopeString) + ' offline_access')
        }
        Set-AuthResult $tok
    }
}

function Connect-Intune {
    Write-Step 'Signing in to Microsoft Graph...'
    switch ($AuthMode) {
        'Interactive' { Connect-Interactive }
        'DeviceCode' { Connect-DeviceCode }
        'ClientSecret' { Get-TokenClientSecret }
        'AccessToken' {
            if (-not $AccessToken) { throw 'AuthMode AccessToken needs -AccessToken.' }
            $script:Auth.AccessToken = $AccessToken
            $script:Auth.Expires = [datetime]::MaxValue
        }
    }
    $claims = ConvertFrom-JwtPayload $script:Auth.AccessToken
    if ($claims) {
        $script:Auth.Upn = $(if ($claims.upn) { $claims.upn } elseif ($claims.preferred_username) { $claims.preferred_username } elseif ($claims.app_displayname) { "app: $($claims.app_displayname)" } else { '' })
        $script:Auth.TenantId = [string]$claims.tid
        if ($claims.scp) {
            $have = @(([string]$claims.scp).Split(' '))
            $missing = @($script:RequiredScopes | Where-Object { $have -notcontains $_ })
            if ($missing.Count -gt 0) {
                Add-Note ("The token is missing these scopes, so some sections may be incomplete: " + ($missing -join ', '))
            }
        }
    }
    Write-Ok "Signed in as $($script:Auth.Upn)"
}
#endregion

#region ------------------------------------------------------------------ Graph plumbing
function Invoke-GraphRaw {
    param([string]$Url, [string]$Method, $Body, [switch]$AllowNotFound)
    $attempt = 0
    while ($true) {
        $attempt++
        Test-Cancel
        Update-Token
        $p = @{
            Uri = $Url; Method = $Method; UseBasicParsing = $true; ErrorAction = 'Stop'
            Headers = @{ Authorization = "Bearer $($script:Auth.AccessToken)"; Accept = 'application/json' }
        }
        if ($Method -eq 'POST') {
            $p.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10 -Compress))
            $p.ContentType = 'application/json'
        }
        try {
            $r = Invoke-WebRequest @p
            $txt = Read-ResponseText $r
            $script:LastRaw = $txt
            if ([string]::IsNullOrWhiteSpace($txt)) { return (New-Object psobject) }
            return ($txt | ConvertFrom-Json)
        }
        catch {
            $status = Get-HttpStatus $_
            if ($status -eq 404 -and $AllowNotFound) { return $null }
            if ($status -eq 401 -and $attempt -le 2 -and $script:Auth.Mode -ne 'AccessToken') { $script:Auth.Expires = [datetime]::MinValue; continue }
            if (($status -eq 429 -or $status -eq 503 -or $status -eq 504) -and $attempt -le 5) { Wait-Ui ([Math]::Min(30, [Math]::Pow(2, $attempt))); continue }
            if (($status -eq 500 -or $status -eq 502) -and $attempt -le 2) { Wait-Ui 2; continue }
            $ex = New-Object System.Exception("HTTP $status - $(Get-ErrorText $_)")
            $ex.Data['status'] = $status
            throw $ex
        }
    }
}

# GET/POST against Graph. -AllPages follows @odata.nextLink and returns the combined 'value' array.
function Invoke-Graph {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'POST')][string]$Method = 'GET',
        $Body,
        [switch]$AllPages,
        [switch]$AllowNotFound,
        [ValidateSet('beta', 'v1.0')][string]$Version = 'beta'
    )
    $url = if ($Uri -match '^https?://') { $Uri } else { "$($script:GraphBase)/$Version/$Uri" }
    if (-not $AllPages) { return (Invoke-GraphRaw -Url $url -Method $Method -Body $Body -AllowNotFound:$AllowNotFound) }
    $all = New-Object System.Collections.Generic.List[object]
    while ($url) {
        $resp = Invoke-GraphRaw -Url $url -Method $Method -Body $Body -AllowNotFound:$AllowNotFound
        if ($null -eq $resp) { break }
        foreach ($v in @($resp.value)) { if ($null -ne $v) { $all.Add($v) } }
        $url = $resp.'@odata.nextLink'
    }
    return $all.ToArray()
}

# Intune reporting API (POST .../reports/<name>). Returns rows as ordered hashtables keyed by the Schema column names,
# so nothing depends on column order.
function Invoke-ReportQuery {
    param([string]$Report, [string[]]$Select, [string]$Filter, [string[]]$OrderBy = @())
    $rows = New-Object System.Collections.Generic.List[object]
    $skip = 0
    while ($true) {
        $top = $script:ReportPageSize
        $body = @{ select = $Select; filter = $Filter; skip = $skip; top = $top; orderBy = @($OrderBy) }
        try {
            $resp = Invoke-Graph -Method POST -Uri "deviceManagement/reports/$Report" -Body $body
        }
        catch {
            if ($top -gt 50) { $script:ReportPageSize = 50; continue }   # some reports cap the page size
            throw
        }
        $cols = @($resp.Schema | ForEach-Object { $_.Column })
        $vals = @($resp.Values)
        foreach ($v in $vals) {
            if ($null -eq $v) { continue }
            $o = [ordered]@{}
            for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $v[$i] }
            $rows.Add($o)
        }
        if ($vals.Count -lt $top -or $vals.Count -eq 0) { break }
        $skip += $vals.Count
        if ($skip -ge 20000) { break }
    }
    return $rows.ToArray()
}
#endregion

#region ------------------------------------------------------------------ small utilities
function Format-Dt {
    param($Value)
    if (-not $Value) { return '' }
    try {
        $d = if ($Value -is [datetime]) { $Value } else {
            [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal))
        }
        if ($d.Year -lt 2000) { return '' }
        return $d.ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC'
    }
    catch { return [string]$Value }
}

function Format-ErrorCode {
    param($Code)
    if ($null -eq $Code -or "$Code" -eq '' -or "$Code" -eq '0') { return '' }
    $n = 0L
    if ([int64]::TryParse("$Code", [ref]$n)) {
        try { return ('0x{0:X8}' -f [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$n), 0)) } catch { }
    }
    return [string]$Code
}

function Split-CamelCase {
    param([string]$Text)
    if (-not $Text) { return '' }
    return ([regex]::Replace($Text, '(?<=[a-z0-9])(?=[A-Z])', ' '))
}

function ConvertTo-Title {
    param([string]$Text)
    $t = Split-CamelCase $Text
    if ($t.Length -gt 0) { return ($t.Substring(0, 1).ToUpper() + $t.Substring(1)) }
    return $t
}

function Get-PlatformFromText {
    param([string]$Text)
    if (-not $Text) { return '*' }
    if ($Text -match '(?i)mac') { return 'macOS' }
    if ($Text -match '(?i)ios|ipados') { return 'iOS' }
    if ($Text -match '(?i)android|aosp') { return 'Android' }
    if ($Text -match '(?i)linux') { return 'Linux' }
    if ($Text -match '(?i)windows|win32|winget|sharedpc|editionupgrade|officesuiteapp|microsoftstoreforbusiness') { return 'Windows' }
    return '*'
}

function Get-StatusInfo {
    param([string]$Code)
    switch ($Code) {
        '0' { return @{ Label = 'Unknown'; Class = 'unknown' } }
        '1' { return @{ Label = 'Not applicable'; Class = 'na' } }
        '2' { return @{ Label = 'Succeeded'; Class = 'ok' } }
        '3' { return @{ Label = 'Remediated'; Class = 'ok' } }
        '4' { return @{ Label = 'Not compliant'; Class = 'bad' } }
        '5' { return @{ Label = 'Error'; Class = 'bad' } }
        '6' { return @{ Label = 'Conflict'; Class = 'warn' } }
        '7' { return @{ Label = 'Pending'; Class = 'pending' } }
        default { return @{ Label = "Unknown ($Code)"; Class = 'unknown' } }
    }
}

function Get-NamedStatus {
    # Maps the text states returned by documented Graph resources to a label and a UI class.
    param([string]$State)
    switch -Regex ($State) {
        '^(compliant|success|installed)$' { return @{ Label = $(if ($State -eq 'installed') { 'Installed' } elseif ($State -eq 'success') { 'Succeeded' } else { 'Compliant' }); Class = 'ok' } }
        '^remediated$' { return @{ Label = 'Remediated'; Class = 'ok' } }
        '^(nonCompliant)$' { return @{ Label = 'Not compliant'; Class = 'bad' } }
        '^(error|failed|fail|scriptError|uninstallFailed|remediationFailed)$' { return @{ Label = $(if ($State -eq 'fail') { 'Failed' } else { ConvertTo-Title $State }); Class = 'bad' } }
        '^conflict$' { return @{ Label = 'Conflict'; Class = 'warn' } }
        '^inGracePeriod$' { return @{ Label = 'In grace period'; Class = 'warn' } }
        '^(pending|pendingInstall)$' { return @{ Label = $(if ($State -eq 'pendingInstall') { 'Pending install' } else { 'Pending' }); Class = 'pending' } }
        '^notInstalled$' { return @{ Label = 'Not installed'; Class = 'warn' } }
        '^(notApplicable|skipped)$' { return @{ Label = $(if ($State -eq 'skipped') { 'Skipped' } else { 'Not applicable' }); Class = 'na' } }
        default { return @{ Label = $(if ($State) { ConvertTo-Title $State } else { 'Unknown' }); Class = 'unknown' } }
    }
}

function New-RsopItem {
    param($Id, $Name, $Category, $Type, $Platform, $Status, $StatusClass, $User = '', $Modified = '', $Source = 'device', $BaseType = '')
    return [ordered]@{
        id = [string]$Id; name = [string]$Name; category = $Category; type = $Type; platform = $Platform
        status = $Status; statusClass = $StatusClass; user = $User; modified = $Modified; modifiedKind = $(if ($Source -eq 'assignment') { 'definition' } else { 'reported' }); source = $Source
        baseType = $BaseType; intent = ''; assigned = @(); excludedBy = @(); settings = @(); details = @(); notes = @()
    }
}
#endregion

#region ------------------------------------------------------------------ tenant catalogue (what exists + who it is assigned to)
$script:CatalogDefs = @(
    @{ Key = 'Config'; Uri = 'deviceManagement/deviceConfigurations'; Kind = 'deviceConfiguration' }
    @{ Key = 'Config'; Uri = 'deviceManagement/configurationPolicies'; Kind = 'configurationPolicy' }
    @{ Key = 'Config'; Uri = 'deviceManagement/groupPolicyConfigurations'; Kind = 'admx' }
    @{ Key = 'Compliance'; Uri = 'deviceManagement/deviceCompliancePolicies'; Kind = 'compliance' }
    @{ Key = 'Compliance'; Uri = 'deviceManagement/compliancePolicies'; Kind = 'compliance2'; Optional = $true }
    @{ Key = 'Apps'; Uri = 'deviceAppManagement/mobileApps'; Kind = 'app'; Variants = @('?$filter=isAssigned eq true&$expand=assignments', '?$expand=assignments') }
    @{ Key = 'Scripts'; Uri = 'deviceManagement/deviceManagementScripts'; Kind = 'scriptWin' }
    @{ Key = 'Scripts'; Uri = 'deviceManagement/deviceShellScripts'; Kind = 'scriptMac' }
    @{ Key = 'Scripts'; Uri = 'deviceManagement/deviceCustomAttributeShellScripts'; Kind = 'scriptMacAttr' }
    @{ Key = 'Remediations'; Uri = 'deviceManagement/deviceHealthScripts'; Kind = 'remediation' }
    @{ Key = 'Updates'; Uri = 'deviceManagement/windowsFeatureUpdateProfiles'; Kind = 'featureUpdate'; Optional = $true }
    @{ Key = 'Updates'; Uri = 'deviceManagement/windowsQualityUpdateProfiles'; Kind = 'qualityUpdate'; Optional = $true }
    @{ Key = 'Updates'; Uri = 'deviceManagement/windowsDriverUpdateProfiles'; Kind = 'driverUpdate'; Optional = $true }
    @{ Key = 'Enrollment'; Uri = 'deviceManagement/deviceEnrollmentConfigurations'; Kind = 'enrollment' }
    @{ Key = 'Enrollment'; Uri = 'deviceManagement/windowsAutopilotDeploymentProfiles'; Kind = 'autopilot'; Optional = $true }
    @{ Key = 'AppConfig'; Uri = 'deviceAppManagement/mobileAppConfigurations'; Kind = 'appConfig'; Optional = $true }
)

$script:TemplateFamilyNames = @{
    endpointSecurityAntivirus                   = 'Endpoint security: Antivirus'
    endpointSecurityDiskEncryption              = 'Endpoint security: Disk encryption'
    endpointSecurityFirewall                    = 'Endpoint security: Firewall'
    endpointSecurityEndpointDetectionAndResponse = 'Endpoint security: EDR'
    endpointSecurityAttackSurfaceReduction      = 'Endpoint security: Attack surface reduction'
    endpointSecurityAccountProtection           = 'Endpoint security: Account protection'
    endpointSecurityApplicationControl          = 'Endpoint security: App control'
    endpointSecurityEndpointPrivilegeManagement = 'Endpoint security: Privilege management'
    baseline                                    = 'Security baseline'
}

function ConvertTo-CatalogObject {
    param($Raw, $Def)
    $odata = ([string]$Raw.'@odata.type') -replace '^#microsoft\.graph\.', ''
    $name = $(if ($Raw.displayName) { [string]$Raw.displayName } else { [string]$Raw.name })
    $o = [ordered]@{ Id = [string]$Raw.id; Name = $name; Category = ''; Type = (Split-CamelCase $odata); Platform = '*'; Modified = (Format-Dt $Raw.lastModifiedDateTime); Assignments = @($Raw.assignments); Kind = $Def.Kind; Key = $Def.Key }
    switch ($Def.Kind) {
        'deviceConfiguration' {
            $o.Category = $(if ($odata -eq 'windowsUpdateForBusinessConfiguration') { 'Windows update ring' } else { 'Configuration profile' })
            $o.Platform = Get-PlatformFromText $odata
        }
        { $_ -eq 'configurationPolicy' -or $_ -eq 'compliance2' } {
            $fam = [string]$Raw.templateReference.templateFamily
            $o.Category = $(if ($Def.Kind -eq 'compliance2') { 'Compliance policy' } elseif ($script:TemplateFamilyNames.ContainsKey($fam)) { $script:TemplateFamilyNames[$fam] } else { 'Settings catalog' })
            $o.Type = $(if ($Raw.templateReference.templateDisplayName) { [string]$Raw.templateReference.templateDisplayName } else { "$($Raw.platforms) / $($Raw.technologies)" })
            $o.Platform = Get-PlatformFromText ([string]$Raw.platforms)
        }
        'admx' { $o.Category = 'Administrative template'; $o.Type = 'Administrative template (ADMX)'; $o.Platform = 'Windows' }
        'compliance' { $o.Category = 'Compliance policy'; $o.Platform = Get-PlatformFromText $odata }
        'app' { $o.Category = 'App'; $o.Platform = Get-PlatformFromText $odata }
        'scriptWin' { $o.Category = 'Platform script'; $o.Type = 'PowerShell script'; $o.Platform = 'Windows' }
        'scriptMac' { $o.Category = 'Platform script'; $o.Type = 'macOS shell script'; $o.Platform = 'macOS' }
        'scriptMacAttr' { $o.Category = 'Platform script'; $o.Type = 'macOS custom attribute'; $o.Platform = 'macOS' }
        'remediation' { $o.Category = 'Remediation'; $o.Type = 'Remediation script'; $o.Platform = 'Windows' }
        'featureUpdate' { $o.Category = 'Windows update profile'; $o.Type = 'Feature update'; $o.Platform = 'Windows' }
        'qualityUpdate' { $o.Category = 'Windows update profile'; $o.Type = 'Quality update (expedite)'; $o.Platform = 'Windows' }
        'driverUpdate' { $o.Category = 'Windows update profile'; $o.Type = 'Driver update'; $o.Platform = 'Windows' }
        'enrollment' { $o.Category = 'Enrollment configuration'; $o.Platform = Get-PlatformFromText $odata }
        'autopilot' { $o.Category = 'Autopilot deployment profile'; $o.Type = 'Autopilot'; $o.Platform = 'Windows' }
        'appConfig' { $o.Category = 'App configuration'; $o.Platform = Get-PlatformFromText $odata }
    }
    return $o
}

function Get-CatalogRaw {
    param($Def)
    $variants = @('?$expand=assignments')
    if ($Def.Variants) { $variants = @($Def.Variants) }
    foreach ($v in $variants) {
        try { return @(Invoke-Graph -Uri ($Def.Uri + $v) -AllPages) } catch { $last = $_ }
    }
    # Last resort: list without expand, then fetch assignments one by one.
    try {
        $list = @(Invoke-Graph -Uri $Def.Uri -AllPages)
        foreach ($item in $list) {
            try { $item | Add-Member -NotePropertyName assignments -NotePropertyValue @(Invoke-Graph -Uri "$($Def.Uri)/$($item.id)/assignments" -AllPages) -Force } catch { }
        }
        return $list
    }
    catch { throw $last }
}

function Get-TenantCatalog {
    param([string[]]$Keys)
    Write-Step 'Reading the tenant policy catalogue (once per run)...'
    $catalog = New-Object System.Collections.Generic.List[object]
    foreach ($def in $script:CatalogDefs) {
        if ($Keys -notcontains $def.Key) { continue }
        $label = ($def.Uri -split '/')[-1]
        try {
            $raws = @(Get-CatalogRaw $def)
            foreach ($r in $raws) { $catalog.Add((ConvertTo-CatalogObject $r $def)) }
            Write-Host ("  {0,-42} {1}" -f $label, $raws.Count)
        }
        catch {
            $m = $_.Exception.Message
            if ($def.Optional -and $m -match 'HTTP (400|404|501)') { Write-Host ("  {0,-42} not available in this tenant" -f $label) -ForegroundColor DarkGray; continue }
            if ($m -match 'HTTP 403') { Add-Note "No permission to read $label. Policies of this type can only be shown if the device reports them." }
            else { Add-Note "Could not read $label ($m)" }
        }
    }
    $filters = @{}
    try {
        foreach ($f in @(Invoke-Graph -Uri 'deviceManagement/assignmentFilters' -AllPages)) { $filters[[string]$f.id] = $f }
    }
    catch { Add-Note "Could not read assignment filters ($($_.Exception.Message)); filter names will not be shown." -Quiet }
    return @{ Objects = $catalog.ToArray(); Filters = $filters }
}
#endregion

#region ------------------------------------------------------------------ device + group membership
function Get-ManagedDevices {
    param([string]$Name)
    $sel = 'id,deviceName,azureADDeviceId,userPrincipalName,userId,operatingSystem,osVersion,complianceState,lastSyncDateTime,enrolledDateTime,model,manufacturer,serialNumber,managedDeviceOwnerType,joinType,managementAgent,deviceEnrollmentType'
    if ($Name -match '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') {
        $d = Invoke-Graph -Uri "deviceManagement/managedDevices/$Name" -AllowNotFound
        if ($d) { return @($d) }
    }
    $safe = $Name.Replace("'", "''")
    if ($Name -match '@') { $flt = "userPrincipalName eq '$safe'" }
    elseif ($Name.EndsWith('*')) { $flt = "startswith(deviceName,'" + $safe.TrimEnd('*') + "')" }
    else { $flt = "deviceName eq '$safe'" }
    $f = [uri]::EscapeDataString($flt)
    return @(Invoke-Graph -Uri "deviceManagement/managedDevices?`$filter=$f&`$select=$sel" -AllPages)
}

function Get-GroupMembership {
    param([string]$ObjectPath)
    $groups = @(Invoke-Graph -Version v1.0 -AllPages -Uri "$ObjectPath/transitiveMemberOf/microsoft.graph.group?`$select=id,displayName&`$top=999")
    return $groups
}

function Get-DeviceContext {
    param($Dev, $Filters)
    $ctx = @{ DeviceGroups = @{}; UserGroups = @{}; HasUser = $false; Filters = $Filters; GroupList = @() }
    $aad = [string]$Dev.azureADDeviceId
    if ($aad -and $aad -ne $script:ZeroGuid) {
        try {
            $f = [uri]::EscapeDataString("deviceId eq '$aad'")
            $d = @(Invoke-Graph -Version v1.0 -Uri "devices?`$filter=$f&`$select=id,displayName" -AllPages)
            if ($d.Count -gt 0) {
                foreach ($g in (Get-GroupMembership "devices/$($d[0].id)")) { $ctx.DeviceGroups[[string]$g.id] = [string]$g.displayName }
            }
            else { Add-Note 'The device was not found in Entra ID, so device group membership is unknown.' }
        }
        catch { Add-Note "Could not read device group membership ($($_.Exception.Message)). Only All devices / All users assignments can be evaluated for device groups." }
    }
    $uids = New-Object System.Collections.Generic.List[string]
    if ($Dev.userId -and [string]$Dev.userId -ne $script:ZeroGuid) { $uids.Add([string]$Dev.userId) }
    foreach ($u in $uids) {
        $ctx.HasUser = $true
        try { foreach ($g in (Get-GroupMembership "users/$u")) { $ctx.UserGroups[[string]$g.id] = [string]$g.displayName } }
        catch { Add-Note "Could not read primary user group membership ($($_.Exception.Message))." }
    }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($k in $ctx.DeviceGroups.Keys) { $list.Add([ordered]@{ id = $k; name = $ctx.DeviceGroups[$k]; via = 'device' }) }
    foreach ($k in $ctx.UserGroups.Keys) { $list.Add([ordered]@{ id = $k; name = $ctx.UserGroups[$k]; via = 'user' }) }
    $ctx.GroupList = @($list.ToArray() | Sort-Object { $_.name })
    return $ctx
}

function Get-DevicePlatform {
    param($Dev)
    return (Get-PlatformFromText ([string]$Dev.operatingSystem))
}
#endregion

#region ------------------------------------------------------------------ assignment evaluation
function Test-Targeting {
    param($Obj, $Ctx)
    $incl = New-Object System.Collections.Generic.List[object]
    $exclDev = $false; $exclUser = $false
    $exclNames = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($Obj.Assignments)) {
        if ($null -eq $a -or $null -eq $a.target) { continue }
        $t = $a.target
        $ty = ([string]$t.'@odata.type') -replace '^#microsoft\.graph\.', ''
        $gid = [string]$t.groupId
        $filterText = ''
        $fid = [string]$t.deviceAndAppManagementAssignmentFilterId
        $ftype = [string]$t.deviceAndAppManagementAssignmentFilterType
        if ($fid -and $fid -ne $script:ZeroGuid -and $ftype -and $ftype -ne 'none') {
            $fn = $fid
            if ($Ctx.Filters.ContainsKey($fid)) { $fn = [string]$Ctx.Filters[$fid].displayName }
            $filterText = "$ftype filter: $fn (not evaluated)"
        }
        $intent = [string]$a.intent
        switch ($ty) {
            'allDevicesAssignmentTarget' { $incl.Add([ordered]@{ actor = 'device'; target = 'All devices'; group = ''; intent = $intent; filter = $filterText }) }
            'allLicensedUsersAssignmentTarget' { if ($Ctx.HasUser) { $incl.Add([ordered]@{ actor = 'user'; target = 'All users'; group = ''; intent = $intent; filter = $filterText }) } }
            'groupAssignmentTarget' {
                if ($Ctx.DeviceGroups.ContainsKey($gid)) { $incl.Add([ordered]@{ actor = 'device'; target = 'Device group'; group = $Ctx.DeviceGroups[$gid]; intent = $intent; filter = $filterText }) }
                elseif ($Ctx.UserGroups.ContainsKey($gid)) { $incl.Add([ordered]@{ actor = 'user'; target = 'User group'; group = $Ctx.UserGroups[$gid]; intent = $intent; filter = $filterText }) }
            }
            'exclusionGroupAssignmentTarget' {
                if ($Ctx.DeviceGroups.ContainsKey($gid)) { $exclDev = $true; $exclNames.Add($Ctx.DeviceGroups[$gid]) }
                elseif ($Ctx.UserGroups.ContainsKey($gid)) { $exclUser = $true; $exclNames.Add($Ctx.UserGroups[$gid]) }
            }
        }
    }
    $effective = @($incl.ToArray() | Where-Object { ($_.actor -eq 'device' -and -not $exclDev) -or ($_.actor -eq 'user' -and -not $exclUser) })
    # Apps: an explicit "exclude" intent is an exclusion, not an include.
    $effective = @($effective | Where-Object { $_.intent -ne 'exclude' })
    return @{
        Targeted  = ($effective.Count -gt 0)
        Via       = $effective
        Excluded  = ($effective.Count -eq 0 -and $incl.Count -gt 0 -and ($exclDev -or $exclUser))
        ExcludedBy = @($exclNames.ToArray() | Select-Object -Unique)
    }
}
#endregion

#region ------------------------------------------------------------------ per-device collectors
$script:SettingReports = @{
    'DeviceManagementConfigurationPolicy'                   = @{ Report = 'getConfigurationSettingsReport'; Select = @('SettingName', 'SettingStatus', 'ErrorCode', 'SettingId', 'SettingInstanceId'); Key = 'PolicyId' }
    'Microsoft.Management.Services.Api.DeviceConfiguration' = @{ Report = 'getConfigurationSettingNoncomplianceReport'; Select = @('SettingName', 'SettingStatus', 'ErrorCode', 'SettingInstanceId', 'SettingInstancePath'); Key = 'PolicyId' }
    'DeviceConfigurationAdmxPolicy'                         = @{ Report = 'getGroupPolicySettingsDeviceSettingsReport'; Select = @('SettingName', 'SettingStatus', 'ErrorCode', 'SettingInstanceId', 'SettingInstancePath'); Key = 'PolicyId' }
    'Microsoft.Management.Services.Api.DeviceManagementIntent' = @{ Report = 'getDeviceManagementIntentSettingsReport'; Select = @('SettingName', 'SettingStatus', 'ErrorCode', 'SettingInstanceId'); Key = 'IntentId'; BestEffort = $true }
}

function Get-ReportedPolicies {
    param([string]$DeviceId)
    $select = @('IntuneDeviceId', 'PolicyBaseTypeName', 'PolicyId', 'PolicyStatus', 'UPN', 'UserId', 'PspdpuLastModifiedTimeUtc', 'PolicyName', 'UnifiedPolicyType')
    $known = "((PolicyBaseTypeName eq 'Microsoft.Management.Services.Api.DeviceConfiguration') or (PolicyBaseTypeName eq 'DeviceManagementConfigurationPolicy') or (PolicyBaseTypeName eq 'DeviceConfigurationAdmxPolicy') or (PolicyBaseTypeName eq 'Microsoft.Management.Services.Api.DeviceManagementIntent')) and (IntuneDeviceId eq '$DeviceId')"
    $rows = @(Invoke-ReportQuery -Report 'getConfigurationPoliciesReportForDevice' -Select $select -Filter $known -OrderBy @('PolicyName'))
    # Second pass without the type filter, in case Intune has added policy types since the filter above was written.
    try {
        $extra = @(Invoke-ReportQuery -Report 'getConfigurationPoliciesReportForDevice' -Select $select -Filter "(IntuneDeviceId eq '$DeviceId')")
        $seen = @{}
        foreach ($r in $rows) { $seen["$($r.PolicyId)|$($r.UserId)"] = $true }
        foreach ($r in $extra) { if (-not $seen.ContainsKey("$($r.PolicyId)|$($r.UserId)")) { $rows += $r } }
    }
    catch { }
    if ($rows.Count -eq 0) {
        $raw = [string]$script:LastRaw
        if ($raw.Length -gt 400) { $raw = $raw.Substring(0, 400) }
        Add-Note "The device report returned no policy rows for device id $DeviceId. Last response started with: $raw"
    }
    return $rows
}

function Add-SettingDetail {
    param($Item, $Row, [string]$DeviceId)
    $spec = $script:SettingReports[[string]$Row.PolicyBaseTypeName]
    if (-not $spec) { return }
    $uid = $(if ($Row.UserId) { [string]$Row.UserId } else { $script:ZeroGuid })
    $filter = "($($spec.Key) eq '$($Row.PolicyId)') and (DeviceId eq '$DeviceId') and (UserId eq '$uid')"
    try {
        $srows = @(Invoke-ReportQuery -Report $spec.Report -Select $spec.Select -Filter $filter)
    }
    catch {
        if ($spec.BestEffort) { $Item.notes += 'Per-setting status is not available for this legacy endpoint security policy type.' }
        else { Add-Note "Settings for '$($Item.name)' could not be read ($($_.Exception.Message))" -Quiet; $Item.notes += 'Per-setting status could not be read.' }
        return
    }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($s in $srows) {
        $st = Get-StatusInfo ([string]$s.SettingStatus)
        $list.Add([ordered]@{ n = [string]$s.SettingName; p = [string]$s.SettingInstancePath; s = $st.Label; sc = $st.Class; e = (Format-ErrorCode $s.ErrorCode) })
    }
    $Item.settings = $list.ToArray()
}

function Get-BaseTypeCategory {
    param([string]$BaseType)
    switch ($BaseType) {
        'Microsoft.Management.Services.Api.DeviceConfiguration' { return 'Configuration profile' }
        'DeviceManagementConfigurationPolicy' { return 'Settings catalog' }
        'DeviceConfigurationAdmxPolicy' { return 'Administrative template' }
        'Microsoft.Management.Services.Api.DeviceManagementIntent' { return 'Endpoint security (legacy)' }
        default { return $(if ($BaseType) { Split-CamelCase ($BaseType -replace '^Microsoft\.Management\.Services\.Api\.', '') } else { 'Policy' }) }
    }
}

function Get-ComplianceItems {
    param($Dev)
    $out = New-Object System.Collections.Generic.List[object]
    $states = @(Invoke-Graph -Uri "deviceManagement/managedDevices/$($Dev.id)/deviceCompliancePolicyStates" -AllPages)
    foreach ($s in $states) {
        $st = Get-NamedStatus ([string]$s.state)
        $it = New-RsopItem -Id $s.id -Name $s.displayName -Category 'Compliance policy' -Type (Split-CamelCase ([string]$s.platformType)) -Platform '*' -Status $st.Label -StatusClass $st.Class -User ([string]$s.userPrincipalName) -Source 'device'
        $it.baseType = 'compliance'
        if (-not $SkipSettingDetail) {
            try {
                $ss = @($s.settingStates | Where-Object { $null -ne $_ })
                if ($ss.Count -eq 0) { $ss = @(Invoke-Graph -Uri "deviceManagement/managedDevices/$($Dev.id)/deviceCompliancePolicyStates/$($s.id)/settingStates" -AllPages -AllowNotFound) }
                # the same policy can be reported for the device context and for the user; keep only this context's rows
                $mine = @($ss | Where-Object { $u = [string]$_.userPrincipalName; if (-not $u) { $u = [string]$_.userEmail }; $u -and $s.userPrincipalName -and ($u -eq [string]$s.userPrincipalName) })
                if ($mine.Count -gt 0) { $ss = $mine }
                $list = New-Object System.Collections.Generic.List[object]
                foreach ($x in $ss) {
                    $xs = Get-NamedStatus ([string]$x.state)
                    $nm = $(if ($x.settingName) { [string]$x.settingName } else { [string]$x.setting })
                    $list.Add([ordered]@{ n = $nm; p = [string]$x.setting; s = $xs.Label; sc = $xs.Class; e = $(if ($x.errorDescription) { [string]$x.errorDescription } else { Format-ErrorCode $x.errorCode }) })
                }
                $it.settings = $list.ToArray()
            }
            catch { $it.notes += 'Per-setting compliance state could not be read.' }
        }
        $out.Add($it)
    }
    return $out.ToArray()
}

function Get-AppItems {
    param($Dev)
    $out = @{}
    $uids = New-Object System.Collections.Generic.List[string]
    if ($Dev.userId -and [string]$Dev.userId -ne $script:ZeroGuid) { $uids.Add([string]$Dev.userId) }
    $uids.Add($script:ZeroGuid)
    $intentNames = @{ available = 'Available'; requiredInstall = 'Required'; requiredUninstall = 'Uninstall'; requiredAndAvailableInstall = 'Required and available'; availableInstallWithoutEnrollment = 'Available (no enrollment)'; exclude = 'Excluded' }
    foreach ($u in $uids) {
        $r = $null
        try { $r = Invoke-Graph -Uri "users('$u')/mobileAppIntentAndStates('$($Dev.id)')" -AllowNotFound } catch { continue }
        if (-not $r) { continue }
        foreach ($a in @($r.mobileAppList)) {
            $id = [string]$a.applicationId
            if (-not $id -or $out.ContainsKey($id)) { continue }
            $intent = [string]$a.mobileAppIntent
            $st = Get-NamedStatus ([string]$a.installState)
            if ($intent -eq 'exclude') { $st = @{ Label = 'Excluded'; Class = 'na' } }
            elseif ($intent -match '^available' -and [string]$a.installState -eq 'notInstalled') { $st = @{ Label = 'Available, not installed'; Class = 'na' } }
            $it = New-RsopItem -Id $id -Name $a.displayName -Category 'App' -Type $(if ($a.displayVersion) { "Version $($a.displayVersion)" } else { 'App' }) -Platform '*' -Status $st.Label -StatusClass $st.Class -Source 'device'
            $it.intent = $(if ($intentNames.ContainsKey($intent)) { $intentNames[$intent] } else { Split-CamelCase $intent })
            $out[$id] = $it
        }
    }
    return @($out.Values)
}

function Get-RemediationItems {
    param($Dev)
    $out = New-Object System.Collections.Generic.List[object]
    $rows = @(Invoke-Graph -Uri "deviceManagement/managedDevices/$($Dev.id)/deviceHealthScriptStates" -AllPages)
    foreach ($r in $rows) {
        $det = [string]$r.detectionState; $rem = [string]$r.remediationState
        $st = if ($det -eq 'scriptError' -or $rem -eq 'scriptError' -or $rem -eq 'remediationFailed') { @{ Label = 'Error'; Class = 'bad' } }
        elseif ($det -eq 'success') { @{ Label = 'No issues found'; Class = 'ok' } }
        elseif ($det -eq 'fail' -and $rem -eq 'success') { @{ Label = 'Issue found, remediated'; Class = 'ok' } }
        elseif ($det -eq 'fail') { @{ Label = 'Issue found'; Class = 'warn' } }
        elseif ($det -eq 'pending') { @{ Label = 'Pending'; Class = 'pending' } }
        elseif ($det -eq 'notApplicable') { @{ Label = 'Not applicable'; Class = 'na' } }
        else { @{ Label = 'Unknown'; Class = 'unknown' } }
        $id = $(if ($r.policyId) { [string]$r.policyId } else { [string]$r.id })
        $it = New-RsopItem -Id $id -Name $r.policyName -Category 'Remediation' -Type 'Remediation script' -Platform 'Windows' -Status $st.Label -StatusClass $st.Class -User ([string]$r.userName) -Modified (Format-Dt $r.lastStateUpdateDateTime) -Source 'device'
        $d = New-Object System.Collections.Generic.List[object]
        $d.Add([ordered]@{ k = 'Detection state'; v = (Split-CamelCase $det) }); $d.Add([ordered]@{ k = 'Remediation state'; v = (Split-CamelCase $rem) })
        foreach ($pair in @(@('Last device sync', (Format-Dt $r.lastSyncDateTime)), @('Pre-remediation detection output', [string]$r.preRemediationDetectionScriptOutput), @('Pre-remediation detection error', [string]$r.preRemediationDetectionScriptError), @('Remediation script error', [string]$r.remediationScriptError), @('Post-remediation detection output', [string]$r.postRemediationDetectionScriptOutput), @('Post-remediation detection error', [string]$r.postRemediationDetectionScriptError))) {
            if ($pair[1]) { $d.Add([ordered]@{ k = $pair[0]; v = $pair[1] }) }
        }
        $it.details = $d.ToArray()
        $out.Add($it)
    }
    return $out.ToArray()
}

function Get-ScriptRunItems {
    param($Dev, $CatalogObjects, [string]$DevPlatform)
    $out = New-Object System.Collections.Generic.List[object]
    $scripts = @($CatalogObjects | Where-Object { $_.Kind -like 'script*' -and ($_.Platform -eq $DevPlatform -or $_.Platform -eq '*') })
    $i = 0
    foreach ($s in $scripts) {
        $i++
        $seg = switch ($s.Kind) { 'scriptWin' { 'deviceManagementScripts' } 'scriptMac' { 'deviceShellScripts' } 'scriptMacAttr' { 'deviceCustomAttributeShellScripts' } }
        Write-Progress -Activity 'Platform script run states' -Status $s.Name -PercentComplete ([int](100 * $i / [Math]::Max(1, $scripts.Count)))
        try { $rs = Invoke-Graph -Uri "deviceManagement/$seg/$($s.Id)/deviceRunStates/$($s.Id):$($Dev.id)" -AllowNotFound } catch { continue }
        if (-not $rs -or -not $rs.runState) { continue }
        $st = Get-NamedStatus ([string]$rs.runState)
        $it = New-RsopItem -Id $s.Id -Name $s.Name -Category 'Platform script' -Type $s.Type -Platform $s.Platform -Status $st.Label -StatusClass $st.Class -Modified (Format-Dt $rs.lastStateUpdateDateTime) -Source 'device'
        $d = New-Object System.Collections.Generic.List[object]
        if ($rs.resultMessage) { $d.Add([ordered]@{ k = 'Result message'; v = [string]$rs.resultMessage }) }
        if ($rs.errorCode -and "$($rs.errorCode)" -ne '0') { $d.Add([ordered]@{ k = 'Error code'; v = (Format-ErrorCode $rs.errorCode) }) }
        $it.details = $d.ToArray()
        $out.Add($it)
    }
    Write-Progress -Activity 'Platform script run states' -Completed
    return $out.ToArray()
}
#endregion

#region ------------------------------------------------------------------ build one device's RSOP
function Invoke-DeviceRsop {
    param($Dev, $Catalog)
    $script:Notes.Clear()
    $devPlatform = Get-DevicePlatform $Dev
    $items = New-Object System.Collections.Generic.List[object]

    if ($Categories -contains 'Config') {
        Write-Step '  Reading policies reported by the device...'
        $rows = @(Get-ReportedPolicies -DeviceId $Dev.id)
        Write-Host "    $($rows.Count) policy rows"
        $n = 0
        foreach ($row in $rows) {
            $n++
            $st = Get-StatusInfo ([string]$row.PolicyStatus)
            $bt = [string]$row.PolicyBaseTypeName
            $type = $(if ($row.UnifiedPolicyType) { [string]$row.UnifiedPolicyType } else { '' })
            $it = New-RsopItem -Id $row.PolicyId -Name $row.PolicyName -Category (Get-BaseTypeCategory $bt) -Type $type -Platform '*' -Status $st.Label -StatusClass $st.Class -User ([string]$row.UPN) -Modified (Format-Dt $row.PspdpuLastModifiedTimeUtc) -Source 'device' -BaseType $bt
            if (-not $SkipSettingDetail) {
                Write-Progress -Activity 'Reading per-setting status' -Status $it.name -PercentComplete ([int](100 * $n / [Math]::Max(1, $rows.Count)))
                Add-SettingDetail -Item $it -Row $row -DeviceId $Dev.id
            }
            $items.Add($it)
        }
        Write-Progress -Activity 'Reading per-setting status' -Completed
    }
    if ($Categories -contains 'Compliance') {
        Write-Step '  Reading compliance state...'
        try { foreach ($x in (Get-ComplianceItems $Dev)) { $items.Add($x) } } catch { Add-Note "Compliance state could not be read ($($_.Exception.Message))" }
    }
    if ($Categories -contains 'Apps') {
        Write-Step '  Reading app install state...'
        try { foreach ($x in (Get-AppItems $Dev)) { $items.Add($x) } } catch { Add-Note "App state could not be read ($($_.Exception.Message))" }
    }
    if ($Categories -contains 'Remediations' -and $devPlatform -eq 'Windows') {
        Write-Step '  Reading remediation state...'
        try { foreach ($x in (Get-RemediationItems $Dev)) { $items.Add($x) } } catch { Add-Note "Remediation state could not be read ($($_.Exception.Message))" }
    }
    if ($Categories -contains 'Scripts' -and $Catalog -and ($devPlatform -eq 'Windows' -or $devPlatform -eq 'macOS')) {
        Write-Step '  Reading platform script run state...'
        try { foreach ($x in (Get-ScriptRunItems -Dev $Dev -CatalogObjects $Catalog.Objects -DevPlatform $devPlatform)) { $items.Add($x) } } catch { Add-Note "Script run state could not be read ($($_.Exception.Message))" }
    }

    # ---- the device report lists a policy once per context (device and each user); show one row when the result is the same
    $seen = @{}
    $ctxs = @{}
    $unique = New-Object System.Collections.Generic.List[object]
    foreach ($it in $items) {
        if ($it.source -ne 'device' -or $it.category -eq 'Compliance policy') { $unique.Add($it); continue }
        $k = "$($it.id)|$($it.category)|$($it.status)"
        $label = $(if ($it.user) { [string]$it.user } else { 'device' })
        if ($seen.ContainsKey($k)) {
            if ($ctxs[$k] -notcontains $label) { $ctxs[$k] += $label }
            $first = $seen[$k]
            if ($first.settings.Count -eq 0 -and $it.settings.Count -gt 0) { $first.settings = $it.settings }
            if ($it.modified -and "$($it.modified)" -gt "$($first.modified)") { $first.modified = $it.modified }
            continue
        }
        $seen[$k] = $it
        $ctxs[$k] = @($label)
        $unique.Add($it)
    }
    foreach ($k in @($seen.Keys)) {
        if ($ctxs[$k].Count -gt 1) {
            $seen[$k].user = ($ctxs[$k] -join ', ')
            $seen[$k].notes += "Reported by the device for $($ctxs[$k].Count) contexts ($($ctxs[$k] -join ', ')) with the same result; shown once."
        }
    }
    $items.Clear()
    foreach ($it in $unique) { $items.Add($it) }

    # ---- group membership + assignment evaluation
    $groupList = @()
    if ($Catalog) {
        Write-Step '  Reading group membership and evaluating assignments...'
        $ctx = Get-DeviceContext -Dev $Dev -Filters $Catalog.Filters
        $groupList = $ctx.GroupList
        $byId = @{}
        foreach ($it in $items) { if (-not $byId.ContainsKey($it.id)) { $byId[$it.id] = New-Object System.Collections.Generic.List[object] }; $byId[$it.id].Add($it) }
        $byName = @{}
        foreach ($it in $items) { if ($it.category -eq 'Compliance policy' -and -not $byName.ContainsKey($it.name)) { $byName[$it.name] = $it } }

        foreach ($obj in $Catalog.Objects) {
            if ($obj.Platform -ne '*' -and $obj.Platform -ne $devPlatform) { continue }
            try { $tg = Test-Targeting -Obj $obj -Ctx $ctx }
            catch {
                $script:EvalErrors++
                Add-Note "Could not evaluate assignments for '$($obj.Name)' ($($obj.Category)): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber): $(([string]$_.InvocationInfo.Line).Trim())]" -Quiet:($script:EvalErrors -gt 3)
                continue
            }
            try {
            $existing = [object[]]@()
            if ($byId.ContainsKey($obj.Id)) { $existing = $byId[$obj.Id].ToArray() }
            elseif ($obj.Category -eq 'Compliance policy' -and $byName.ContainsKey($obj.Name)) { $existing = [object[]]@(, $byName[$obj.Name]) }

            if ($tg.Targeted) {
                $via = @($tg.Via | ForEach-Object { [ordered]@{ target = $_.target; group = $_.group; intent = $_.intent; filter = $_.filter } })
                $hasFilter = @($via | Where-Object { $_.filter }).Count -gt 0
                if ($existing.Count -eq 0) {
                    $it = New-RsopItem -Id $obj.Id -Name $obj.Name -Category $obj.Category -Type $obj.Type -Platform $obj.Platform -Status 'Targeted' -StatusClass 'info' -Modified $obj.Modified -Source 'assignment'
                    if ($obj.Category -eq 'App' -or $obj.Category -eq 'Remediation' -or $obj.Category -eq 'Platform script') { $it.notes += 'Assigned to this device, but no state has been reported for it yet.' }
                    elseif ($obj.Category -ne 'Windows update profile' -and $obj.Category -ne 'Autopilot deployment profile' -and $obj.Category -ne 'Enrollment configuration' -and $obj.Category -ne 'App configuration') { $it.notes += 'Assigned to this device, but the device has not reported a status for it yet.' }
                    if ($obj.Category -eq 'Windows update profile') { $it.notes += 'Update profiles do not report per-device policy state here. Targeting is evaluated from assignments.' }
                    $existing = [object[]]@(, $it)
                    $items.Add($it)
                }
                foreach ($it in $existing) {
                    $it.assigned = $via
                    if ($obj.Category -and $it.source -eq 'device') { $it.category = $obj.Category }
                    if ($obj.Type -and -not $it.type) { $it.type = $obj.Type }
                    if ($obj.Platform) { $it.platform = $obj.Platform }
                    if (-not $it.modified) { $it.modified = $obj.Modified; $it.modifiedKind = 'definition' }
                    if ($obj.Category -eq 'App' -and -not $it.intent) { $it.intent = (@($via | ForEach-Object { $_.intent } | Where-Object { $_ } | Select-Object -Unique) -join ', ') }
                    if ($hasFilter) { $it.notes += 'An assignment filter is on at least one matching assignment; filters are not evaluated here, so the policy may not apply.' }
                }
            }
            elseif ($tg.Excluded) {
                if ($existing.Count -gt 0) { foreach ($it in $existing) { $it.excludedBy = $tg.ExcludedBy } }
                elseif (-not $HideExcluded) {
                    $it = New-RsopItem -Id $obj.Id -Name $obj.Name -Category $obj.Category -Type $obj.Type -Platform $obj.Platform -Status 'Excluded' -StatusClass 'na' -Modified $obj.Modified -Source 'assignment'
                    $it.excludedBy = $tg.ExcludedBy
                    $it.notes += 'Assigned to a group this device or its user belongs to, but excluded by: ' + ($tg.ExcludedBy -join ', ')
                    $items.Add($it)
                }
            }
            elseif ($existing.Count -gt 0) {
                foreach ($it in $existing) {
                    if ($it.category -ne 'Compliance policy' -and $it.category -ne 'App') { $it.notes += 'Reported by the device, but not matched by the assignment evaluation (for example a nested/other logged-on user, a policy set, or a group the evaluation could not read).' }
                    if ($obj.Category -and $it.source -eq 'device') { $it.category = $obj.Category }
                }
            }
            }
            catch {
                $script:EvalErrors++
                Add-Note "Could not merge '$($obj.Name)' ($($obj.Category)): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber): $(([string]$_.InvocationInfo.Line).Trim())]" -Quiet:($script:EvalErrors -gt 3)
            }
        }

        # Autopilot / ESP style items should say they are tenant or enrolment-time settings
        foreach ($it in $items) { if ($it.category -eq 'Enrollment configuration' -and $it.notes.Count -eq 0) { $it.notes += 'Applies at enrollment; shown here from assignments.' } }
    }

    $sorted = @($items.ToArray() | Sort-Object { $_.category }, { $_.name })
    $data = [ordered]@{
        schema       = 1
        tool         = "Get-IntuneRSOP $($script:Version)"
        generatedUtc = [datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm') + ' UTC'
        tenantId     = $script:Auth.TenantId
        signedInAs   = $script:Auth.Upn
        evaluated    = [bool]$Catalog
        device       = [ordered]@{
            name = [string]$Dev.deviceName; id = [string]$Dev.id; azureAdDeviceId = [string]$Dev.azureADDeviceId
            os = [string]$Dev.operatingSystem; osVersion = [string]$Dev.osVersion; user = [string]$Dev.userPrincipalName
            compliance = [string]$Dev.complianceState; lastSync = (Format-Dt $Dev.lastSyncDateTime); enrolled = (Format-Dt $Dev.enrolledDateTime)
            model = ("$($Dev.manufacturer) $($Dev.model)").Trim(); serial = [string]$Dev.serialNumber; ownership = [string]$Dev.managedDeviceOwnerType
            join = [string]$Dev.joinType
        }
        groups       = $groupList
        items        = $sorted
        notes        = @($script:Notes.ToArray())
    }
    return $data
}
#endregion

#region ------------------------------------------------------------------ output
function Get-SafeName {
    param([string]$Text)
    return ([regex]::Replace($Text, '[^\p{L}\p{Nd}\._-]', '_'))
}

function ConvertTo-RsopCsvRows {
    param($Data)
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($it in $Data.items) {
        $assigned = (@($it.assigned | ForEach-Object { $x = $_.target; if ($_.group) { $x += ": $($_.group)" }; if ($_.intent) { $x += " [$($_.intent)]" }; $x }) -join '; ')
        $base = [ordered]@{
            Device = $Data.device.name; Category = $it.category; PolicyType = $it.type; PolicyName = $it.name; PolicyId = $it.id
            PolicyStatus = $it.status; AssignedVia = $assigned; ExcludedBy = (@($it.excludedBy) -join '; '); AppIntent = $it.intent
            User = $it.user; LastReported = $it.modified; DateMeaning = $(if ($it.modifiedKind -eq 'definition') { 'Policy last modified' } else { 'Last reported by device' }); Source = $it.source
        }
        $settings = @($it.settings)
        if ($settings.Count -eq 0) {
            $r = [ordered]@{}; foreach ($k in $base.Keys) { $r[$k] = $base[$k] }
            $r.SettingName = ''; $r.SettingPath = ''; $r.SettingStatus = ''; $r.ErrorCode = ''; $r.Notes = ((@($it.notes) + @($it.details | ForEach-Object { "$($_.k): $($_.v)" })) -join ' | ')
            $rows.Add([pscustomobject]$r)
        }
        else {
            foreach ($s in $settings) {
                $r = [ordered]@{}; foreach ($k in $base.Keys) { $r[$k] = $base[$k] }
                $r.SettingName = $s.n; $r.SettingPath = $s.p; $r.SettingStatus = $s.s; $r.ErrorCode = $s.e; $r.Notes = ''
                $rows.Add([pscustomobject]$r)
            }
        }
    }
    return $rows.ToArray()
}

function Get-StatusCounts {
    param($Data)
    $c = [ordered]@{ total = @($Data.items).Count; ok = 0; bad = 0; warn = 0; pending = 0; na = 0; info = 0; unknown = 0 }
    foreach ($it in $Data.items) { $c[[string]$it.statusClass]++ }
    return $c
}

function Write-HtmlReport {
    param($Data, [string]$Path)
    $json = ConvertTo-Json -InputObject $Data -Depth 12 -Compress
    $json = $json.Replace('</', '<\/').Replace([string][char]0x2028, '\u2028').Replace([string][char]0x2029, '\u2029')
    $html = $script:HtmlTemplate.Replace('/*__RSOP_DATA__*/null', $json)
    [IO.File]::WriteAllText($Path, $html, (New-Object Text.UTF8Encoding($true)))
}

function Write-IndexReport {
    param($Summaries, [string]$Path)
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Intune RSOP - devices</title>')
    [void]$sb.Append('<style>body{font:14px/1.5 system-ui,Segoe UI,Arial,sans-serif;margin:0;background:#f6f7f9;color:#1b1f24}main{max-width:1100px;margin:0 auto;padding:28px 20px}h1{font-size:22px;margin:0 0 4px}p{color:#5b6672;margin:0 0 18px}table{width:100%;border-collapse:collapse;background:#fff;border:1px solid #e1e5ea;border-radius:8px;overflow:hidden}th,td{padding:9px 12px;text-align:left;border-bottom:1px solid #e1e5ea}th{font-size:12px;text-transform:uppercase;letter-spacing:.04em;color:#5b6672;background:#fafbfc}td.n{text-align:right;font-variant-numeric:tabular-nums}.bad{color:#c62828;font-weight:600}a{color:#0f62fe;text-decoration:none}a:hover{text-decoration:underline}@media(prefers-color-scheme:dark){body{background:#14171a;color:#e8eaed}table{background:#1c2025;border-color:#2d333b}th{background:#23282e;color:#9aa5b1}th,td{border-color:#2d333b}a{color:#6ea8fe}.bad{color:#ff7b72}}</style></head><body><main>')
    [void]$sb.Append("<h1>Intune RSOP</h1><p>$(& $enc $Summaries.Count) devices. Generated $(& $enc ([datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm'))) UTC by $(& $enc $script:Auth.Upn).</p>")
    [void]$sb.Append('<table><thead><tr><th>Device</th><th>User</th><th>OS</th><th>Compliance</th><th>Items</th><th>Problems</th><th>Conflicts</th><th>Pending</th><th>Report</th></tr></thead><tbody>')
    foreach ($s in $Summaries) {
        $link = $(if ($s.Html) { "<a href=""$(& $enc $s.Html)"">Open</a>" } else { '' })
        if ($s.Error) { [void]$sb.Append("<tr><td>$(& $enc $s.Name)</td><td colspan=""8"" class=""bad"">$(& $enc $s.Error)</td></tr>"); continue }
        $badCls = $(if ($s.Counts.bad -gt 0) { ' bad' } else { '' })
        [void]$sb.Append("<tr><td>$(& $enc $s.Name)</td><td>$(& $enc $s.User)</td><td>$(& $enc $s.OS)</td><td>$(& $enc $s.Compliance)</td><td class=""n"">$($s.Counts.total)</td><td class=""n$badCls"">$($s.Counts.bad)</td><td class=""n"">$($s.Counts.warn)</td><td class=""n"">$($s.Counts.pending)</td><td>$link</td></tr>")
    }
    [void]$sb.Append('</tbody></table></main></body></html>')
    [IO.File]::WriteAllText($Path, $sb.ToString(), (New-Object Text.UTF8Encoding($true)))
}
#endregion

#region ------------------------------------------------------------------ HTML viewer template (self-contained, no external requests)
$script:HtmlTemplate = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Intune RSOP</title>
<style>
:root{
  --bg:#f5f6f8;--surface:#fff;--surface2:#fafbfc;--ink:#1b1f24;--muted:#5b6672;--line:#e1e5ea;--accent:#0f62fe;--accent-bg:#e8f0ff;
  --ok:#17692f;--ok-bg:#e4f3e8;--bad:#b3261e;--bad-bg:#fcebe9;--warn:#8a5300;--warn-bg:#fff1cf;
  --pending:#1b5fb4;--pending-bg:#e6effc;--na:#56616d;--na-bg:#edf0f3;--info:#6a3fb5;--info-bg:#f0eafb;--unknown:#56616d;--unknown-bg:#edf0f3;
  --mark:#ffe58a;--radius:8px;
}
@media (prefers-color-scheme:dark){:root{
  --bg:#121518;--surface:#1a1e23;--surface2:#1f242a;--ink:#e8eaed;--muted:#9aa5b1;--line:#2c333b;--accent:#78aefc;--accent-bg:#17263d;
  --ok:#5fd37a;--ok-bg:#12281a;--bad:#ff8a80;--bad-bg:#2e1819;--warn:#f0c04d;--warn-bg:#2c2410;
  --pending:#7db8ff;--pending-bg:#14253b;--na:#9aa5b1;--na-bg:#252a31;--info:#d1a9ff;--info-bg:#271e35;--unknown:#9aa5b1;--unknown-bg:#252a31;
  --mark:#6b5a10;}}
*{box-sizing:border-box}
html{scroll-padding-top:150px}
body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,Arial,sans-serif}
button,input,select{font:inherit;color:inherit}
button{cursor:pointer}
code,.mono{font-family:ui-monospace,SFMono-Regular,Consolas,Menlo,monospace;font-size:12px}
mark{background:var(--mark);color:inherit;border-radius:2px;padding:0 1px}
a{color:var(--accent)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}

header.top{background:var(--surface);border-bottom:1px solid var(--line);padding:18px 24px 14px}
.top h1{margin:0;font-size:22px;font-weight:650;letter-spacing:-.01em}
.top .sub{color:var(--muted);margin-top:2px}
.meta{display:flex;flex-wrap:wrap;gap:6px 22px;margin-top:12px;color:var(--muted);font-size:13px}
.meta b{color:var(--ink);font-weight:550}
.banner{background:var(--warn-bg);color:var(--warn);border-bottom:1px solid var(--line);padding:8px 24px;font-size:13px}

.tiles{display:flex;flex-wrap:wrap;gap:10px;padding:14px 24px 0}
.tile{background:var(--surface);border:1px solid var(--line);border-left-width:4px;border-radius:var(--radius);padding:8px 14px;min-width:112px;text-align:left}
.tile .n{font-size:22px;font-weight:650;line-height:1.1;font-variant-numeric:tabular-nums}
.tile .l{font-size:12px;color:var(--muted)}
.tile[aria-pressed=true]{background:var(--accent-bg);border-color:var(--accent)}
.tile.ok{border-left-color:var(--ok)}.tile.bad{border-left-color:var(--bad)}.tile.warn{border-left-color:var(--warn)}.tile.pending{border-left-color:var(--pending)}
.tile.info{border-left-color:var(--info)}.tile.na{border-left-color:var(--na)}.tile.all{border-left-color:var(--accent)}.tile.unknown{border-left-color:var(--unknown)}

.layout{display:grid;grid-template-columns:260px minmax(0,1fr);gap:18px;padding:14px 24px 40px;align-items:start}
@media(max-width:900px){.layout{grid-template-columns:1fr}.side{position:static!important;max-height:none!important}}
.side{position:sticky;top:12px;max-height:calc(100vh - 24px);overflow:auto;background:var(--surface);border:1px solid var(--line);border-radius:var(--radius);padding:8px}
.side h3{font-size:11px;letter-spacing:.06em;text-transform:uppercase;color:var(--muted);margin:10px 8px 4px;font-weight:600}
.cat{display:flex;justify-content:space-between;gap:8px;width:100%;background:none;border:0;border-radius:6px;padding:6px 8px;text-align:left}
.cat:hover{background:var(--surface2)}
.cat[aria-current=true]{background:var(--accent-bg);color:var(--accent);font-weight:600}
.cat .c{color:var(--muted);font-variant-numeric:tabular-nums}
.grp{display:flex;gap:8px;align-items:center;padding:3px 8px;font-size:12.5px}
.grp .tag{flex:none;font-size:10px;text-transform:uppercase;letter-spacing:.04em;border-radius:4px;padding:0 5px;background:var(--na-bg);color:var(--na)}
.grp .tag.user{background:var(--info-bg);color:var(--info)}
.grp span.t{overflow-wrap:anywhere}
.side input{width:calc(100% - 16px);margin:4px 8px;padding:5px 8px;border:1px solid var(--line);border-radius:6px;background:var(--surface2)}

.toolbar{position:sticky;top:0;z-index:5;background:var(--bg);padding:2px 0 10px;display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.search{flex:1 1 280px;position:relative}
.search input{width:100%;padding:8px 10px 8px 32px;border:1px solid var(--line);border-radius:var(--radius);background:var(--surface)}
.search:before{content:"";position:absolute;left:11px;top:11px;width:9px;height:9px;border:2px solid var(--muted);border-radius:50%}
.search:after{content:"";position:absolute;left:21px;top:20px;width:6px;height:2px;background:var(--muted);transform:rotate(45deg)}
.seg{display:inline-flex;border:1px solid var(--line);border-radius:var(--radius);overflow:hidden;background:var(--surface)}
.seg button{border:0;background:none;padding:7px 12px}
.seg button[aria-pressed=true]{background:var(--accent-bg);color:var(--accent);font-weight:600}
.btn{border:1px solid var(--line);background:var(--surface);border-radius:var(--radius);padding:7px 12px}
.btn:hover{border-color:var(--accent)}
.chk{display:inline-flex;gap:6px;align-items:center;color:var(--muted);user-select:none}
.count{color:var(--muted);margin:0 2px 8px;font-size:13px}

h2.catname{font-size:13px;letter-spacing:.04em;text-transform:uppercase;color:var(--muted);margin:18px 0 8px;font-weight:600}
details.pol{background:var(--surface);border:1px solid var(--line);border-radius:var(--radius);margin-bottom:6px}
details.pol[open]{border-color:var(--accent)}
details.pol>summary{list-style:none;display:grid;grid-template-columns:150px minmax(0,1.6fr) minmax(0,1.4fr) minmax(120px,.7fr);gap:12px;align-items:center;padding:9px 12px;cursor:pointer}
details.pol>summary::-webkit-details-marker{display:none}
details.pol>summary:hover{background:var(--surface2);border-radius:var(--radius)}
.pname{font-weight:550;overflow-wrap:anywhere}
.ptype{color:var(--muted);font-size:12px;overflow-wrap:anywhere}
.chips{display:flex;flex-wrap:wrap;gap:4px}
.chip{background:var(--na-bg);color:var(--ink);border-radius:999px;padding:1px 9px;font-size:12px;max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.chip.all{background:var(--accent-bg);color:var(--accent)}
.chip.ex{background:var(--bad-bg);color:var(--bad)}
.pmeta{color:var(--muted);font-size:12px;text-align:right;overflow-wrap:anywhere}
@media(max-width:1100px){details.pol>summary{grid-template-columns:130px 1fr}.chips,.pmeta{grid-column:2;text-align:left}}

.badge{display:inline-flex;align-items:center;gap:5px;border-radius:999px;padding:1px 10px 1px 8px;font-size:12px;font-weight:600;white-space:nowrap}
.badge:before{content:"";width:7px;height:7px;border-radius:50%;background:currentColor}
.badge.ok{color:var(--ok);background:var(--ok-bg)}.badge.bad{color:var(--bad);background:var(--bad-bg)}.badge.warn{color:var(--warn);background:var(--warn-bg)}
.badge.pending{color:var(--pending);background:var(--pending-bg)}.badge.na{color:var(--na);background:var(--na-bg)}.badge.info{color:var(--info);background:var(--info-bg)}.badge.unknown{color:var(--unknown);background:var(--unknown-bg)}
.badge.bad:before{border-radius:1px}.badge.warn:before{border-radius:0;clip-path:polygon(50% 0,100% 100%,0 100%);width:9px;height:8px}
.badge.pending:before{background:none;border:2px solid currentColor;width:8px;height:8px}.badge.na:before{height:2px;border-radius:0;width:8px}

.body{border-top:1px solid var(--line);padding:12px 14px 14px}
.kv{display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:6px 20px;margin-bottom:12px}
.kv div{min-width:0}.kv dt{font-size:11px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted)}.kv dd{margin:0;overflow-wrap:anywhere}
.callout{border-left:3px solid var(--info);background:var(--info-bg);padding:6px 10px;margin:8px 0;border-radius:0 6px 6px 0;font-size:13px}
.callout.ex{border-color:var(--bad);background:var(--bad-bg)}
table{width:100%;border-collapse:collapse}
th,td{text-align:left;padding:6px 10px;border-bottom:1px solid var(--line);vertical-align:top}
th{font-size:11px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);background:var(--surface2);position:sticky;top:0}
td.wrap{overflow-wrap:anywhere}
.tbl{border:1px solid var(--line);border-radius:6px;overflow:auto;max-height:520px;margin:8px 0}
.sh{margin:14px 0 4px;font-weight:600;font-size:13px}
.det{white-space:pre-wrap;overflow-wrap:anywhere}
.row2{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin:6px 0}
.row2 input[type=search]{padding:5px 8px;border:1px solid var(--line);border-radius:6px;background:var(--surface2);min-width:200px}
.more{width:100%;margin-top:6px}
.empty{padding:40px;text-align:center;color:var(--muted);background:var(--surface);border:1px dashed var(--line);border-radius:var(--radius)}
.dup{font-size:11px;color:var(--warn);background:var(--warn-bg);border-radius:4px;padding:0 5px;margin-left:6px;white-space:nowrap}
.notes{margin:14px 24px 0;background:var(--surface);border:1px solid var(--line);border-radius:var(--radius);padding:6px 12px}
.notes summary{cursor:pointer;color:var(--warn);font-weight:600}
.notes ul{margin:6px 0 4px;padding-left:20px}
@media print{.side,.toolbar,.tiles,.notes,.btn{display:none!important}.layout{display:block;padding:0}body{background:#fff}}
</style>
</head>
<body>
<div id="app"></div>
<script>
"use strict";
const RAW = /*__RSOP_DATA__*/null;
(function(){
const arr = x => Array.isArray(x) ? x : (x == null || x === '' ? [] : [x]);
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const D = RAW || {device:{},items:[],groups:[],notes:[]};
D.device = D.device || {};
D.items = arr(D.items).map((it, i) => Object.assign({_i:i}, it, {assigned:arr(it.assigned), settings:arr(it.settings), details:arr(it.details), notes:arr(it.notes), excludedBy:arr(it.excludedBy)}));
D.groups = arr(D.groups); D.notes = arr(D.notes);

const CLASS_LABEL = {bad:'Problems', warn:'Warnings', pending:'Pending', ok:'OK', info:'Targeted only', na:'Not applicable / excluded', unknown:'Unknown'};
const RANK = {bad:0, warn:1, pending:2, unknown:3, info:4, na:5, ok:6};
const sevRank = c => (c in RANK ? RANK[c] : 3);

const S = {q:'', cls:'all', cat:'all', view:'policy', problemsOnly:false, hideExcluded:false, settingsLimit:500};

// ---- derived data
const lc = s => String(s == null ? '' : s).toLowerCase();
const dupMap = {};
D.items.forEach(it => {
  it.settings.sort((a, b) => sevRank(a.sc) - sevRank(b.sc) || lc(a.n).localeCompare(lc(b.n)));
  it._hay = lc([it.name, it.category, it.type, it.status, it.user, it.id, it.intent, it.platform, arr(it.excludedBy).join(' '),
    it.assigned.map(a => [a.target, a.group, a.intent, a.filter].join(' ')).join(' '),
    it.details.map(d => d.k + ' ' + d.v).join(' '), it.notes.join(' ')].join(' | '));
  it._set = lc(it.settings.map(s => s.n + ' ' + s.p + ' ' + s.s + ' ' + s.e).join(' | '));
  it.settings.forEach(s => { const k = lc(s.n); (dupMap[k] = dupMap[k] || new Set()).add(it._i); });
});
const counts = {all: D.items.length};
D.items.forEach(it => { counts[it.statusClass] = (counts[it.statusClass] || 0) + 1; });
const cats = {};
D.items.forEach(it => { cats[it.category] = (cats[it.category] || 0) + 1; });
const catNames = Object.keys(cats).sort((a, b) => a.localeCompare(b));

function tokens(){ return lc(S.q).split(/\s+/).filter(Boolean); }
function filtered(){
  const t = tokens();
  return D.items.filter(it => {
    if (S.cls !== 'all' && it.statusClass !== S.cls) return false;
    if (S.cat !== 'all' && it.category !== S.cat) return false;
    if (S.problemsOnly && it.statusClass !== 'bad' && it.statusClass !== 'warn') return false;
    if (S.hideExcluded && it.status === 'Excluded') return false;
    return t.every(w => it._hay.indexOf(w) >= 0 || it._set.indexOf(w) >= 0);
  });
}
function hl(text, t){
  const s = String(text == null ? '' : text);
  if (!t.length || !s) return esc(s);
  const re = new RegExp('(' + t.map(w => w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|') + ')', 'ig');
  return s.split(re).map((p, i) => i % 2 ? '<mark>' + esc(p) + '</mark>' : esc(p)).join('');
}
const badge = (label, cls) => '<span class="badge ' + esc(cls) + '">' + esc(label) + '</span>';

// ---- layout
function shell(){
  const d = D.device;
  const metaPairs = [['User', d.user], ['OS', [d.os, d.osVersion].filter(Boolean).join(' ')], ['Compliance', d.compliance], ['Last sync', d.lastSync], ['Model', d.model], ['Serial', d.serial], ['Ownership', d.ownership], ['Enrolled', d.enrolled]].filter(p => p[1]);
  document.title = 'Intune RSOP - ' + (d.name || 'device');
  document.getElementById('app').innerHTML =
    (D.sample ? '<div class="banner"><b>Sample data.</b> This report was generated from made-up values to show the layout. It is not from a real tenant.</div>' : '') +
    '<header class="top"><h1>' + esc(d.name || 'Device') + '</h1>' +
    '<div class="sub">Intune resultant set of policy' + (D.evaluated === false ? ' (device-reported only; assignments not evaluated)' : '') + '</div>' +
    '<div class="meta">' + metaPairs.map(p => '<span>' + esc(p[0]) + ' <b>' + esc(p[1]) + '</b></span>').join('') + '</div>' +
    '<div class="meta"><span>Generated <b>' + esc(D.generatedUtc || '') + '</b></span>' + (D.signedInAs ? '<span>By <b>' + esc(D.signedInAs) + '</b></span>' : '') + (D.tool ? '<span>' + esc(D.tool) + '</span>' : '') + '</div></header>' +
    '<div class="tiles" id="tiles"></div>' +
    (D.notes.length ? '<details class="notes"><summary>Collection notes (' + D.notes.length + ')</summary><ul>' + D.notes.map(n => '<li>' + esc(n) + '</li>').join('') + '</ul></details>' : '') +
    '<div class="layout"><aside class="side" id="side"></aside><main><div class="toolbar" id="toolbar"></div><div class="count" id="count"></div><div id="list"></div></main></div>';
}

function renderTiles(){
  const order = [['all','All items'],['bad','Problems'],['warn','Warnings'],['pending','Pending'],['ok','OK'],['info','Targeted only'],['na','N/A or excluded'],['unknown','Unknown']];
  document.getElementById('tiles').innerHTML = order.filter(o => o[0] === 'all' || counts[o[0]]).map(o =>
    '<button class="tile ' + o[0] + '" data-cls="' + o[0] + '" aria-pressed="' + (S.cls === o[0]) + '"><div class="n">' + (counts[o[0]] || 0) + '</div><div class="l">' + o[1] + '</div></button>').join('');
}
function renderSide(){
  const el = document.getElementById('side');
  const mk = (k, label, n) => '<button class="cat" data-cat="' + esc(k) + '" aria-current="' + (S.cat === k) + '"><span>' + esc(label) + '</span><span class="c">' + n + '</span></button>';
  el.innerHTML = '<h3>Category</h3>' + mk('all', 'All categories', D.items.length) + catNames.map(c => mk(c, c, cats[c])).join('') +
    '<h3>Groups this device matches (' + D.groups.length + ')</h3>' +
    (D.groups.length ? '<input id="gq" type="search" placeholder="Filter groups" aria-label="Filter groups"><div id="glist"></div>' : '<div class="grp"><span class="t" style="color:var(--muted)">Group membership was not read.</span></div>');
  renderGroups('');
  const gq = document.getElementById('gq'); if (gq) gq.addEventListener('input', e => renderGroups(e.target.value));
}
function renderGroups(q){
  const el = document.getElementById('glist'); if (!el) return;
  q = lc(q);
  el.innerHTML = D.groups.filter(g => !q || lc(g.name).indexOf(q) >= 0).map(g => '<div class="grp"><span class="tag ' + esc(g.via) + '">' + esc(g.via) + '</span><span class="t">' + esc(g.name) + '</span></div>').join('');
}
function renderToolbar(){
  document.getElementById('toolbar').innerHTML =
    '<div class="search"><input id="q" type="search" placeholder="Search policies, settings, groups, ids   ( / )" aria-label="Search" value="' + esc(S.q) + '"></div>' +
    '<div class="seg" role="group" aria-label="View"><button data-view="policy" aria-pressed="' + (S.view === 'policy') + '">By policy</button><button data-view="settings" aria-pressed="' + (S.view === 'settings') + '">All settings</button></div>' +
    '<label class="chk"><input type="checkbox" id="po"' + (S.problemsOnly ? ' checked' : '') + '> Problems and warnings only</label>' +
    '<label class="chk"><input type="checkbox" id="he"' + (S.hideExcluded ? ' checked' : '') + '> Hide excluded</label>' +
    '<button class="btn" id="exp">Expand all</button><button class="btn" id="col">Collapse all</button>' +
    '<button class="btn" id="csv">Export CSV</button><button class="btn" id="json">Export JSON</button><button class="btn" id="prn">Print</button>';
  const q = document.getElementById('q');
  q.addEventListener('input', e => { S.q = e.target.value; S.settingsLimit = 500; renderList(); });
  document.getElementById('po').addEventListener('change', e => { S.problemsOnly = e.target.checked; renderList(); });
  document.getElementById('he').addEventListener('change', e => { S.hideExcluded = e.target.checked; renderList(); });
  document.getElementById('exp').addEventListener('click', () => toggleAll(true));
  document.getElementById('col').addEventListener('click', () => toggleAll(false));
  document.getElementById('csv').addEventListener('click', exportCsv);
  document.getElementById('json').addEventListener('click', () => download('RSOP_' + (D.device.name || 'device') + '.json', JSON.stringify(RAW, null, 2), 'application/json'));
  document.getElementById('prn').addEventListener('click', () => { toggleAll(true); setTimeout(() => window.print(), 50); });
}

// ---- list
function renderList(){
  const items = filtered();
  const t = tokens();
  const el = document.getElementById('list');
  const total = items.length;
  if (S.view === 'settings') {
    const rows = [];
    items.forEach(it => it.settings.forEach(s => {
      if (S.problemsOnly && s.sc !== 'bad' && s.sc !== 'warn') return;
      if (S.cls !== 'all' && it.statusClass !== S.cls) return;
      if (t.length) { const h = lc(s.n + ' ' + s.p + ' ' + s.s + ' ' + s.e + ' ' + it.name + ' ' + it.category); if (!t.every(w => h.indexOf(w) >= 0)) return; }
      rows.push({it, s});
    }));
    rows.sort((a, b) => sevRank(a.s.sc) - sevRank(b.s.sc) || lc(a.s.n).localeCompare(lc(b.s.n)));
    document.getElementById('count').textContent = rows.length + ' settings in ' + total + ' policies';
    if (!rows.length) { el.innerHTML = '<div class="empty">No settings match. Per-setting detail is only available for policies where Intune reports it.</div>'; return; }
    const shown = rows.slice(0, S.settingsLimit);
    el.innerHTML = '<div class="tbl" style="max-height:none"><table><thead><tr><th>Setting</th><th>Status</th><th>Policy</th><th>Category</th><th>Setting path</th><th>Error</th></tr></thead><tbody>' +
      shown.map(r => { const n = dupMap[lc(r.s.n)].size;
        return '<tr><td class="wrap">' + hl(r.s.n, t) + (n > 1 ? '<span class="dup" title="The same setting name appears in ' + n + ' policies on this device">in ' + n + ' policies</span>' : '') + '</td><td>' + badge(r.s.s, r.s.sc) + '</td><td class="wrap">' + hl(r.it.name, t) + '</td><td>' + esc(r.it.category) + '</td><td class="wrap mono">' + hl(r.s.p, t) + '</td><td class="mono">' + esc(r.s.e) + '</td></tr>'; }).join('') +
      '</tbody></table></div>' + (rows.length > shown.length ? '<button class="btn more" id="more">Show ' + Math.min(500, rows.length - shown.length) + ' more (' + (rows.length - shown.length) + ' hidden)</button>' : '');
    const m = document.getElementById('more'); if (m) m.addEventListener('click', () => { S.settingsLimit += 500; renderList(); });
    return;
  }
  document.getElementById('count').textContent = total + ' of ' + D.items.length + ' items';
  if (!total) { el.innerHTML = '<div class="empty">Nothing matches the current filters.</div>'; return; }
  const by = {};
  items.forEach(it => (by[it.category] = by[it.category] || []).push(it));
  const autoOpen = t.length > 0 && total <= 6;
  el.innerHTML = Object.keys(by).sort((a, b) => a.localeCompare(b)).map(c =>
    '<h2 class="catname">' + esc(c) + ' (' + by[c].length + ')</h2>' +
    by[c].sort((a, b) => sevRank(a.statusClass) - sevRank(b.statusClass) || lc(a.name).localeCompare(lc(b.name))).map(it => policyHtml(it, t, autoOpen)).join('')).join('');
  el.querySelectorAll('details.pol').forEach(d => { d.addEventListener('toggle', () => { if (d.open && !d.dataset.built) buildBody(d); }); if (d.open) buildBody(d); });
}
function policyHtml(it, t, open){
  const chips = it.assigned.length
    ? it.assigned.slice(0, 4).map(a => '<span class="chip ' + (a.group ? '' : 'all') + '" title="' + esc([a.target, a.intent, a.filter].filter(Boolean).join(' - ')) + '">' + esc(a.group || a.target) + (a.intent ? ' · ' + esc(a.intent) : '') + '</span>').join('') + (it.assigned.length > 4 ? '<span class="chip">+' + (it.assigned.length - 4) + '</span>' : '')
    : (it.excludedBy.length ? '<span class="chip ex">excluded: ' + esc(it.excludedBy.join(', ')) + '</span>' : (it.intent ? '<span class="chip">' + esc(it.intent) + '</span>' : ''));
  const sub = [it.type, it.settings.length ? it.settings.length + ' settings' : ''].filter(Boolean).join(' · ');
  return '<details class="pol" data-i="' + it._i + '"' + (open ? ' open' : '') + '><summary>' + badge(it.status, it.statusClass) +
    '<div><div class="pname">' + hl(it.name, t) + '</div><div class="ptype">' + esc(sub) + '</div></div><div class="chips">' + chips + '</div>' +
    '<div class="pmeta">' + (it.modified ? (it.modifiedKind === 'definition' ? 'modified ' : 'reported ') + esc(it.modified) : '') + '</div></summary></details>';
}
function buildBody(d){
  d.dataset.built = '1';
  const it = D.items[+d.dataset.i]; const t = tokens();
  let h = '<div class="body"><dl class="kv">' +
    [['Policy ID', it.id, true], ['Source', it.source === 'device' ? 'Reported by the device' : 'Evaluated from assignments'], ['Platform', it.platform === '*' ? '' : it.platform], ['Intent', it.intent], ['User', it.user], [it.modifiedKind === 'definition' ? 'Policy last modified' : 'Last reported by device', it.modified]]
      .filter(r => r[1]).map(r => '<div><dt>' + esc(r[0]) + '</dt><dd' + (r[2] ? ' class="mono"' : '') + '>' + esc(r[1]) + '</dd></div>').join('') + '</dl>';
  if (it.excludedBy.length) h += '<div class="callout ex">Excluded for this device by group: <b>' + esc(it.excludedBy.join(', ')) + '</b></div>';
  it.notes.forEach(n => { h += '<div class="callout">' + esc(n) + '</div>'; });
  if (it.assigned.length) {
    h += '<div class="sh">Why it is targeted</div><div class="tbl"><table><thead><tr><th>Target</th><th>Group</th><th>Intent</th><th>Assignment filter</th></tr></thead><tbody>' +
      it.assigned.map(a => '<tr><td>' + esc(a.target) + '</td><td class="wrap">' + esc(a.group) + '</td><td>' + esc(a.intent) + '</td><td class="wrap">' + esc(a.filter) + '</td></tr>').join('') + '</tbody></table></div>';
  }
  if (it.details.length) h += '<div class="sh">Details</div><div class="tbl"><table><tbody>' + it.details.map(x => '<tr><th style="width:240px;position:static">' + esc(x.k) + '</th><td class="det">' + esc(x.v) + '</td></tr>').join('') + '</tbody></table></div>';
  if (it.settings.length) {
    h += '<div class="sh">Settings (' + it.settings.length + ')</div><div class="row2"><input type="search" class="sq" placeholder="Filter these settings" aria-label="Filter settings of this policy"><label class="chk"><input type="checkbox" class="sp"> Problems only</label></div><div class="sbox"></div>';
  } else if (!it.details.length && it.source === 'device') h += '<div class="callout">No per-setting detail was returned for this policy.</div>';
  d.insertAdjacentHTML('beforeend', h + '</div>');
  if (it.settings.length) {
    const box = d.querySelector('.sbox'), sq = d.querySelector('.sq'), sp = d.querySelector('.sp'); let lim = 200;
    const draw = () => {
      const w = lc(sq.value).split(/\s+/).filter(Boolean).concat(t);
      const rows = it.settings.filter(s => (!sp.checked || s.sc === 'bad' || s.sc === 'warn') && w.every(x => lc(s.n + ' ' + s.p + ' ' + s.s + ' ' + s.e).indexOf(x) >= 0));
      const shown = rows.slice(0, lim);
      box.innerHTML = '<div class="tbl"><table><thead><tr><th>Setting</th><th>Status</th><th>Setting path</th><th>Error</th></tr></thead><tbody>' +
        shown.map(s => '<tr><td class="wrap">' + hl(s.n, w) + '</td><td>' + badge(s.s, s.sc) + '</td><td class="wrap mono">' + hl(s.p, w) + '</td><td class="mono">' + esc(s.e) + '</td></tr>').join('') +
        (rows.length ? '' : '<tr><td colspan="4" style="color:var(--muted)">No settings match.</td></tr>') + '</tbody></table></div>' +
        (rows.length > shown.length ? '<button class="btn more">Show all ' + rows.length + ' settings</button>' : '');
      const mb = box.querySelector('.more'); if (mb) mb.addEventListener('click', () => { lim = 1e9; draw(); });
    };
    sq.addEventListener('input', draw); sp.addEventListener('change', draw); draw();
  }
}
function toggleAll(open){
  const ds = document.querySelectorAll('details.pol');
  if (open && ds.length > 80 && !confirm('Expanding ' + ds.length + ' policies can be slow. Continue?')) return;
  ds.forEach(d => { d.open = open; });
}

// ---- export
function csvCell(v){ v = String(v == null ? '' : v); return /[",\r\n]/.test(v) ? '"' + v.replace(/"/g, '""') + '"' : v; }
function download(name, text, type){
  const a = document.createElement('a');
  a.href = URL.createObjectURL(new Blob([type === 'text/csv' ? '﻿' + text : text], {type: type + ';charset=utf-8'}));
  a.download = name.replace(/[^\w.\-]+/g, '_'); document.body.appendChild(a); a.click(); a.remove();
}
function exportCsv(){
  const head = ['Device','Category','PolicyType','PolicyName','PolicyId','PolicyStatus','AssignedVia','ExcludedBy','User','LastReported','SettingName','SettingPath','SettingStatus','ErrorCode'];
  const lines = [head.join(',')];
  filtered().forEach(it => {
    const via = it.assigned.map(a => a.target + (a.group ? ': ' + a.group : '') + (a.intent ? ' [' + a.intent + ']' : '')).join('; ');
    const base = [D.device.name, it.category, it.type, it.name, it.id, it.status, via, it.excludedBy.join('; '), it.user, it.modified];
    const ss = it.settings.filter(s => !S.problemsOnly || s.sc === 'bad' || s.sc === 'warn');
    if (!ss.length) lines.push(base.concat(['', '', '', '']).map(csvCell).join(','));
    else ss.forEach(s => lines.push(base.concat([s.n, s.p, s.s, s.e]).map(csvCell).join(',')));
  });
  download('RSOP_' + (D.device.name || 'device') + '_view.csv', lines.join('\r\n'), 'text/csv');
}

// ---- wiring
shell(); renderTiles(); renderSide(); renderToolbar(); renderList();
document.getElementById('tiles').addEventListener('click', e => { const b = e.target.closest('.tile'); if (!b) return; S.cls = b.dataset.cls; renderTiles(); renderList(); });
document.getElementById('side').addEventListener('click', e => { const b = e.target.closest('.cat'); if (!b) return; S.cat = b.dataset.cat; renderSide(); renderList(); });
document.getElementById('toolbar').addEventListener('click', e => { const b = e.target.closest('[data-view]'); if (!b) return; S.view = b.dataset.view; renderToolbar(); renderList(); });
document.addEventListener('keydown', e => { if (e.key === '/' && !/INPUT|TEXTAREA/.test((document.activeElement || {}).tagName)) { e.preventDefault(); document.getElementById('q').focus(); } });
})();
</script>
</body>
</html>
'@
#endregion

#region ------------------------------------------------------------------ run engine (shared by the console and the window)
function Read-DeviceFile {
    param([string]$Path)
    $names = New-Object System.Collections.Generic.List[string]
    if ($Path -match '\.csv$') {
        $rows = @(Import-Csv -LiteralPath $Path)
        if ($rows.Count -gt 0) {
            $props = @($rows[0].PSObject.Properties.Name)
            $col = $null
            foreach ($c in @('DeviceName', 'Device name', 'Device', 'ComputerName', 'Computer', 'Name')) { if ($props -contains $c) { $col = $c; break } }
            if (-not $col) { $col = $props[0] }
            foreach ($r in $rows) {
                $v = ([string]$r.$col).Trim()
                if ($v) { $names.Add($v) }
            }
        }
    }
    else {
        foreach ($line in (Get-Content -LiteralPath $Path)) {
            $l = $line.Trim()
            if ($l -and -not $l.StartsWith('#')) { $names.Add($l) }
        }
    }
    return $names.ToArray()
}

function ConvertTo-DeviceList {
    param([string]$Text)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in ($Text -split '[\r\n,;]+')) {
        $v = $p.Trim()
        if ($v -and -not $v.StartsWith('#')) { $out.Add($v) }
    }
    return @($out.ToArray() | Select-Object -Unique)
}

function Resolve-DeviceInput {
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($n in @($DeviceName)) { if ($n -and $n.Trim()) { $names.Add($n.Trim()) } }
    $listPath = $DeviceListPath
    if (-not $listPath -and $names.Count -eq 0) {
        Write-Host "Enter an Intune device name, or the name of a .txt/.csv file (one device per line) in the script folder:" -ForegroundColor Yellow
        $in = (Read-Host).Trim()
        if ($in -match '\.(txt|csv)$') { $listPath = $in } elseif ($in) { $names.Add($in) }
    }
    if ($listPath) {
        $resolved = $null
        foreach ($c in @($listPath, (Join-Path $script:Dir $listPath))) { if (Test-Path -LiteralPath $c) { $resolved = $c; break } }
        if (-not $resolved) { throw "Device list '$listPath' was not found." }
        foreach ($n in (Read-DeviceFile $resolved)) { $names.Add($n) }
    }
    $unique = @($names.ToArray() | Select-Object -Unique)
    if ($unique.Count -eq 0) { throw 'No device names were provided.' }
    return $unique
}

function Invoke-RsopRun {
    param([string[]]$Names)
    $outDir = $OutputPath
    if (-not $outDir) { $outDir = Join-Path (Join-Path $script:Dir 'Output') ([datetime]::Now.ToString('yyyyMMdd')) }
    if (-not (Test-Path -LiteralPath $outDir)) { [void](New-Item -ItemType Directory -Path $outDir -Force) }

    if (-not $script:Auth.AccessToken) { Connect-Intune }

    $catalog = $null
    $catalogNotes = @()
    if (-not $SkipAssignmentEvaluation) {
        $key = ($Categories -join ',')
        if ($script:CatalogCache -and $script:CatalogCache.Key -eq $key) {
            Write-Host 'Using the policy catalogue already loaded in this session.' -ForegroundColor DarkGray
        }
        else {
            $script:Notes.Clear()
            $loaded = Get-TenantCatalog -Keys $Categories
            $script:CatalogCache = @{ Key = $key; Catalog = $loaded; Notes = @($script:Notes.ToArray()) }
        }
        $catalog = $script:CatalogCache.Catalog
        $catalogNotes = @($script:CatalogCache.Notes)
    }

    $summaries = New-Object System.Collections.Generic.List[object]
    $stamp = [datetime]::Now.ToString('yyyyMMdd_HHmmss')
    $idx = 0
    foreach ($name in $Names) {
        $idx++
        Test-Cancel
        Write-Host ''
        Write-Step "[$idx/$($Names.Count)] $name"
        if ($script:Ui) { Set-UiOverall ($idx - 1) $Names.Count }
        try {
            $devs = @(Get-ManagedDevices -Name $name)
            if ($devs.Count -eq 0) {
                Write-Host "  '$name' was not found in Intune." -ForegroundColor Red
                $summaries.Add([pscustomobject]@{ Name = $name; Error = 'Not found in Intune' })
                continue
            }
            foreach ($dev in $devs) {
                $suffix = $(if ($devs.Count -gt 1) { '_' + ([string]$dev.id).Substring(0, 8) } else { '' })
                $base = "RSOP_$(Get-SafeName $dev.deviceName)${suffix}_$stamp"
                $data = Invoke-DeviceRsop -Dev $dev -Catalog $catalog
                $data.notes = @($catalogNotes + @($data.notes) | Select-Object -Unique)
                $files = @{}
                if ($Format -contains 'Html') { $p = Join-Path $outDir "$base.html"; Write-HtmlReport -Data $data -Path $p; $files.Html = "$base.html" }
                if ($Format -contains 'Csv') { $p = Join-Path $outDir "$base.csv"; @(ConvertTo-RsopCsvRows $data) | Export-Csv -LiteralPath $p -NoTypeInformation -Encoding UTF8; $files.Csv = "$base.csv" }
                if ($Format -contains 'Json') { $p = Join-Path $outDir "$base.json"; [IO.File]::WriteAllText($p, (ConvertTo-Json -InputObject $data -Depth 12), (New-Object Text.UTF8Encoding($true))); $files.Json = "$base.json" }
                $counts = Get-StatusCounts $data
                Write-Ok ("  Done: {0} items, {1} problems, {2} warnings" -f $counts.total, $counts.bad, $counts.warn)
                $summaries.Add([pscustomobject]@{ Name = $dev.deviceName; User = $dev.userPrincipalName; OS = "$($dev.operatingSystem) $($dev.osVersion)"; Compliance = $dev.complianceState; Counts = $counts; Html = $files.Html })
            }
        }
        catch {
            if ($_.Exception.Message -eq 'Cancelled by user.') { throw }
            Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "    at line $($_.InvocationInfo.ScriptLineNumber): $(([string]$_.InvocationInfo.Line).Trim())" -ForegroundColor DarkGray
            Write-Host "    $(([string]$_.ScriptStackTrace -split '\r?\n' | Select-Object -First 4) -join ' | ')" -ForegroundColor DarkGray
            $summaries.Add([pscustomobject]@{ Name = $name; Error = $_.Exception.Message })
        }
    }
    if ($script:Ui) { Set-UiOverall $Names.Count $Names.Count }

    $openTarget = $null
    $good = @($summaries | Where-Object { -not $_.Error })
    if ($summaries.Count -gt 1 -and ($Format -contains 'Html')) {
        $openTarget = Join-Path $outDir "index_$stamp.html"
        Write-IndexReport -Summaries $summaries.ToArray() -Path $openTarget
    }
    elseif ($good.Count -eq 1 -and $good[0].Html) { $openTarget = Join-Path $outDir $good[0].Html }

    Write-Host ''
    Write-Ok "Finished. Output folder: $outDir"
    return @{ OutputPath = $outDir; OpenTarget = $openTarget; Summaries = $summaries.ToArray() }
}
#endregion

#region ------------------------------------------------------------------ window (Windows only)
function Add-UiLog {
    param([string]$Text, $Color)
    if (-not $script:Ui) { return }
    $map = @{ Cyan = '#0b7285'; Green = '#2b8a3e'; Yellow = '#b36b00'; Red = '#c92a2a'; DarkGray = '#868e96'; Gray = '#868e96' }
    $hex = '#212529'
    if ($Color -and $map.ContainsKey([string]$Color)) { $hex = $map[[string]$Color] }
    $rtb = $script:Ui.Log
    $rtb.SelectionStart = $rtb.TextLength
    $rtb.SelectionLength = 0
    $rtb.SelectionColor = [System.Drawing.ColorTranslator]::FromHtml($hex)
    $rtb.AppendText($Text + "`r`n")
    $rtb.ScrollToCaret()
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-UiOverall {
    param([int]$Done, [int]$Total)
    if (-not $script:Ui -or $Total -lt 1) { return }
    $script:Ui.Bar.Style = 'Continuous'
    $script:Ui.Bar.Value = [Math]::Min(100, [int](100 * $Done / $Total))
}

function Set-UiBusy {
    param([bool]$Busy)
    $script:Busy = $Busy
    foreach ($k in @('Group1', 'Group2', 'Group3', 'Run')) { $script:Ui[$k].Enabled = -not $Busy }
    $script:Ui.Cancel.Enabled = $Busy
    if ($Busy) { $script:CancelRequested = $false; $script:Ui.Bar.Style = 'Marquee' } else { $script:Ui.Bar.Style = 'Continuous' }
    [System.Windows.Forms.Application]::DoEvents()
}

function Update-UiSignIn {
    $u = $script:Ui
    if ($script:Auth.AccessToken) {
        $u.Who.ForeColor = [System.Drawing.Color]::FromArgb(43, 138, 62)
        $u.Who.Text = "Signed in as $($script:Auth.Upn)"
        $u.SignIn.Text = 'Sign in again'
    }
    else {
        $u.Who.ForeColor = [System.Drawing.Color]::FromArgb(110, 110, 110)
        $u.Who.Text = 'Not signed in. Pick a method and click Sign in.'
        $u.SignIn.Text = 'Sign in'
    }
}

function Show-DeviceCodeUi {
    param($Dc)
    try { [System.Windows.Forms.Clipboard]::SetText([string]$Dc.user_code) } catch { }
    try { Start-Process ([string]$Dc.verification_uri) } catch { }
    $script:Ui.Who.ForeColor = [System.Drawing.Color]::FromArgb(179, 107, 0)
    $script:Ui.Who.Text = "Enter code $($Dc.user_code) at $($Dc.verification_uri)  (code copied to the clipboard)"
}

function Invoke-UiGuarded {
    param([scriptblock]$Action)
    try { & $Action }
    catch {
        $m = $_.Exception.Message
        if ($m -eq 'Cancelled by user.') { Add-UiLog 'Cancelled.' 'Yellow' } else { Add-UiLog "Error: $m" 'Red' }
    }
}

function Show-RsopGui {
    if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
        $exe = (Get-Process -Id $PID).Path
        Start-Process $exe -WindowStyle Hidden -ArgumentList @('-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-Gui')
        return
    }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    try {
        Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public class RsopDpi { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }' -ErrorAction SilentlyContinue
        [void][RsopDpi]::SetProcessDPIAware()
    }
    catch { }
    [System.Windows.Forms.Application]::EnableVisualStyles()

    function New-Ctl {
        param([string]$Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '')
        $c = New-Object "System.Windows.Forms.$Type"
        $c.Location = New-Object System.Drawing.Point($X, $Y)
        $c.Size = New-Object System.Drawing.Size($W, $H)
        if ($Text) { $c.Text = $Text }
        return $c
    }

    $u = @{}
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "Intune RSOP  $($script:Version)"
    $f.StartPosition = 'CenterScreen'
    $f.ClientSize = New-Object System.Drawing.Size(980, 780)
    $f.MinimumSize = New-Object System.Drawing.Size(1000, 700)
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $tip = New-Object System.Windows.Forms.ToolTip

    # ---- 1. sign in
    $g1 = New-Ctl 'GroupBox' 10 8 960 104 '1. Sign in'
    $g1.Anchor = 'Top,Left,Right'
    $rbBrowser = New-Ctl 'RadioButton' 15 24 480 22 'Browser (recommended)'
    $rbBrowser.Checked = $true
    $rbCode = New-Ctl 'RadioButton' 15 48 520 22 'Device code (if the browser cannot open, or to sign in on another device)'
    $lblTenant = New-Ctl 'Label' 560 27 55 20 'Tenant:'
    $txtTenant = New-Ctl 'TextBox' 618 24 190 23
    $tip.SetToolTip($txtTenant, 'Leave empty for your own organization. Enter a tenant ID or domain (contoso.onmicrosoft.com) if you are a guest or a partner.')
    $btnSignIn = New-Ctl 'Button' 560 48 130 28 'Sign in'
    $btnSignOut = New-Ctl 'Button' 700 48 108 28 'Sign out'
    $lblWho = New-Ctl 'Label' 15 78 930 20 'Not signed in. Pick a method and click Sign in.'
    $lblWho.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $g1.Controls.AddRange(@($rbBrowser, $rbCode, $lblTenant, $txtTenant, $btnSignIn, $btnSignOut, $lblWho))

    # ---- 2. devices
    $g2 = New-Ctl 'GroupBox' 10 118 960 214 '2. Devices'
    $g2.Anchor = 'Top,Left,Right'
    $txtDev = New-Ctl 'TextBox' 12 22 380 140
    $txtDev.Multiline = $true; $txtDev.AcceptsReturn = $true; $txtDev.ScrollBars = 'Vertical'
    $txtDev.Font = New-Object System.Drawing.Font('Consolas', 10)
    $lblHint = New-Ctl 'Label' 12 166 380 40 'One device per line (or comma separated). PC-00* matches a prefix. A user''s email lists all of their devices.'
    $lblHint.ForeColor = [System.Drawing.Color]::FromArgb(110, 110, 110)
    $btnBrowse = New-Ctl 'Button' 402 22 150 28 'Browse list (.txt/.csv)...'
    $btnClear = New-Ctl 'Button' 402 56 150 28 'Clear'
    $btnCheck = New-Ctl 'Button' 402 90 150 28 'Check devices'
    $lblCount = New-Ctl 'Label' 402 126 150 36 '0 devices'
    $lv = New-Ctl 'ListView' 562 22 388 184
    $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.GridLines = $true
    [void]$lv.Columns.Add('Device', 110); [void]$lv.Columns.Add('Found', 48); [void]$lv.Columns.Add('User', 130); [void]$lv.Columns.Add('OS', 96)
    $g2.Controls.AddRange(@($txtDev, $lblHint, $btnBrowse, $btnClear, $btnCheck, $lblCount, $lv))

    # ---- 3. options
    $g3 = New-Ctl 'GroupBox' 10 338 960 150 '3. Options'
    $g3.Anchor = 'Top,Left,Right'
    $rbFull = New-Ctl 'RadioButton' 15 22 440 22 'Full: what the device reports + what is assigned to it'
    $rbFull.Checked = $true
    $rbQuick = New-Ctl 'RadioButton' 15 46 440 22 'Quick: only what the device reports (faster)'
    $chkDetail = New-Ctl 'CheckBox' 15 72 440 22 'Include per-setting status (slower, recommended)'
    $chkDetail.Checked = $true
    $lblFmt = New-Ctl 'Label' 15 104 60 20 'Save as:'
    $chkHtml = New-Ctl 'CheckBox' 78 102 62 22 'HTML'; $chkHtml.Checked = $true
    $chkCsv = New-Ctl 'CheckBox' 145 102 52 22 'CSV'; $chkCsv.Checked = $true
    $chkJson = New-Ctl 'CheckBox' 202 102 60 22 'JSON'
    $lblInc = New-Ctl 'Label' 470 20 220 18 'What to include:'
    $clb = New-Ctl 'CheckedListBox' 470 40 235 100
    $clb.CheckOnClick = $true
    $script:CatKeys = @('Config', 'Compliance', 'Apps', 'Scripts', 'Remediations', 'Updates', 'Enrollment', 'AppConfig')
    foreach ($label in @('Configuration, settings catalog, endpoint security', 'Compliance policies', 'Apps', 'Platform scripts', 'Remediations', 'Windows update profiles', 'Autopilot / enrollment', 'App configuration')) { [void]$clb.Items.Add($label, $true) }
    $lblOut = New-Ctl 'Label' 720 20 230 18 'Save reports to:'
    $defaultOut = Join-Path (Join-Path $script:Dir 'Output') ([datetime]::Now.ToString('yyyyMMdd'))
    $txtOut = New-Ctl 'TextBox' 720 40 228 23 $defaultOut
    $btnOut = New-Ctl 'Button' 720 68 100 26 'Browse...'
    $chkOpen = New-Ctl 'CheckBox' 720 104 230 22 'Open the report when finished'
    $chkOpen.Checked = $true
    $g3.Controls.AddRange(@($rbFull, $rbQuick, $chkDetail, $lblFmt, $chkHtml, $chkCsv, $chkJson, $lblInc, $clb, $lblOut, $txtOut, $btnOut, $chkOpen))

    # ---- run row + log
    $btnRun = New-Ctl 'Button' 10 496 140 34 'Run RSOP'
    $btnRun.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $btnCancel = New-Ctl 'Button' 160 496 100 34 'Cancel'
    $btnCancel.Enabled = $false
    $bar = New-Ctl 'ProgressBar' 272 502 360 22
    $bar.Anchor = 'Top,Left,Right'
    $btnFolder = New-Ctl 'Button' 650 496 150 34 'Open output folder'
    $btnFolder.Anchor = 'Top,Right'; $btnFolder.Enabled = $false
    $btnLast = New-Ctl 'Button' 810 496 160 34 'Open last report'
    $btnLast.Anchor = 'Top,Right'; $btnLast.Enabled = $false
    $lblStatus = New-Ctl 'Label' 10 534 960 20 ''
    $lblStatus.Anchor = 'Top,Left,Right'
    $log = New-Ctl 'RichTextBox' 10 558 960 212
    $log.Anchor = 'Top,Bottom,Left,Right'
    $log.ReadOnly = $true; $log.BackColor = [System.Drawing.Color]::White
    $log.Font = New-Object System.Drawing.Font('Consolas', 9)
    $f.Controls.AddRange(@($g1, $g2, $g3, $btnRun, $btnCancel, $bar, $btnFolder, $btnLast, $lblStatus, $log))
    $f.AcceptButton = $null

    $u.Group1 = $g1; $u.Group2 = $g2; $u.Group3 = $g3; $u.Run = $btnRun; $u.Cancel = $btnCancel; $u.Bar = $bar; $u.Log = $log
    $u.Who = $lblWho; $u.SignIn = $btnSignIn; $u.Status = $lblStatus; $u.Dev = $txtDev; $u.Count = $lblCount; $u.List = $lv
    $u.RbCode = $rbCode; $u.Tenant = $txtTenant; $u.RbQuick = $rbQuick; $u.Detail = $chkDetail; $u.Html = $chkHtml; $u.Csv = $chkCsv; $u.Json = $chkJson
    $u.Cats = $clb; $u.Out = $txtOut; $u.Open = $chkOpen; $u.Folder = $btnFolder; $u.Last = $btnLast
    $script:Ui = $u
    $script:LastRun = $null
    $script:Busy = $false

    $u.Dev.Add_TextChanged({
            $n = @(ConvertTo-DeviceList $script:Ui.Dev.Text).Count
            $script:Ui.Count.Text = "$n device" + $(if ($n -ne 1) { 's' } else { '' })
        })

    $btnBrowse.Add_Click({
            Invoke-UiGuarded {
                $dlg = New-Object System.Windows.Forms.OpenFileDialog
                $dlg.Filter = 'Device lists (*.txt;*.csv)|*.txt;*.csv|All files (*.*)|*.*'
                $dlg.Title = 'Choose a file with one device name per line'
                if ($dlg.ShowDialog() -eq 'OK') {
                    $names = @(Read-DeviceFile $dlg.FileName)
                    $existing = @(ConvertTo-DeviceList $script:Ui.Dev.Text)
                    $script:Ui.Dev.Text = (@($existing + $names | Select-Object -Unique) -join "`r`n")
                    Add-UiLog "Loaded $($names.Count) names from $($dlg.FileName)" 'Cyan'
                }
            }
        })
    $btnClear.Add_Click({ $script:Ui.Dev.Text = ''; $script:Ui.List.Items.Clear() })
    $btnOut.Add_Click({
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.SelectedPath = $script:Ui.Out.Text
            if ($dlg.ShowDialog() -eq 'OK') { $script:Ui.Out.Text = $dlg.SelectedPath }
        })

    $btnSignIn.Add_Click({
            Invoke-UiGuarded {
                Set-UiBusy $true
                try {
                    $script:AuthMode = $(if ($script:Ui.RbCode.Checked) { 'DeviceCode' } else { 'Interactive' })
                    $t = $script:Ui.Tenant.Text.Trim()
                    $script:TenantId = $(if ($t) { $t } else { 'organizations' })
                    $script:Auth = @{ Mode = $script:AuthMode; AccessToken = $null; RefreshToken = $null; Expires = [datetime]::MinValue; CanRefresh = $false; Upn = ''; TenantId = '' }
                    $script:CatalogCache = $null
                    Connect-Intune
                }
                finally { Set-UiBusy $false; Update-UiSignIn }
            }
        })
    $btnSignOut.Add_Click({
            $script:Auth = @{ Mode = 'Interactive'; AccessToken = $null; RefreshToken = $null; Expires = [datetime]::MinValue; CanRefresh = $false; Upn = ''; TenantId = '' }
            $script:CatalogCache = $null
            Update-UiSignIn
            Add-UiLog 'Signed out. Tokens were discarded.' 'Gray'
        })

    $btnCheck.Add_Click({
            Invoke-UiGuarded {
                $names = @(ConvertTo-DeviceList $script:Ui.Dev.Text)
                if ($names.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Enter or load at least one device name first.', 'Intune RSOP'); return }
                Set-UiBusy $true
                try {
                    if (-not $script:Auth.AccessToken) { Connect-Intune; Update-UiSignIn }
                    $script:Ui.List.Items.Clear()
                    foreach ($n in $names) {
                        Test-Cancel
                        $devs = @(Get-ManagedDevices -Name $n)
                        if ($devs.Count -eq 0) {
                            $row = New-Object System.Windows.Forms.ListViewItem($n)
                            [void]$row.SubItems.Add('No'); [void]$row.SubItems.Add(''); [void]$row.SubItems.Add('')
                            $row.ForeColor = [System.Drawing.Color]::FromArgb(201, 42, 42)
                            [void]$script:Ui.List.Items.Add($row)
                        }
                        foreach ($d in $devs) {
                            $row = New-Object System.Windows.Forms.ListViewItem([string]$d.deviceName)
                            [void]$row.SubItems.Add('Yes'); [void]$row.SubItems.Add([string]$d.userPrincipalName); [void]$row.SubItems.Add("$($d.operatingSystem) $($d.osVersion)")
                            [void]$script:Ui.List.Items.Add($row)
                        }
                        [System.Windows.Forms.Application]::DoEvents()
                    }
                }
                finally { Set-UiBusy $false }
            }
        })

    $btnCancel.Add_Click({ $script:CancelRequested = $true; Add-UiLog 'Cancelling after the current step...' 'Yellow' })
    $btnFolder.Add_Click({ if ($script:LastRun) { try { Start-Process $script:LastRun.OutputPath } catch { } } })
    $btnLast.Add_Click({ if ($script:LastRun -and $script:LastRun.OpenTarget) { try { Start-Process $script:LastRun.OpenTarget } catch { } } })

    $btnRun.Add_Click({
            Invoke-UiGuarded {
                $names = @(ConvertTo-DeviceList $script:Ui.Dev.Text)
                if ($names.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Enter or load at least one device name first.', 'Intune RSOP'); return }
                $fmt = @()
                if ($script:Ui.Html.Checked) { $fmt += 'Html' }
                if ($script:Ui.Csv.Checked) { $fmt += 'Csv' }
                if ($script:Ui.Json.Checked) { $fmt += 'Json' }
                if ($fmt.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Choose at least one output format.', 'Intune RSOP'); return }
                $cats = @()
                for ($i = 0; $i -lt $script:CatKeys.Count; $i++) { if ($script:Ui.Cats.GetItemChecked($i)) { $cats += $script:CatKeys[$i] } }
                if ($cats.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Choose at least one thing to include.', 'Intune RSOP'); return }

                $script:Format = $fmt
                $script:Categories = $cats
                $script:SkipAssignmentEvaluation = [bool]$script:Ui.RbQuick.Checked
                $script:SkipSettingDetail = -not [bool]$script:Ui.Detail.Checked
                $script:OutputPath = $script:Ui.Out.Text.Trim()
                $script:Ui.Log.Clear()
                Set-UiBusy $true
                try {
                    if (-not $script:Auth.AccessToken) {
                        $script:AuthMode = $(if ($script:Ui.RbCode.Checked) { 'DeviceCode' } else { 'Interactive' })
                        $t = $script:Ui.Tenant.Text.Trim()
                        $script:TenantId = $(if ($t) { $t } else { 'organizations' })
                        $script:Auth.Mode = $script:AuthMode
                        Connect-Intune
                        Update-UiSignIn
                    }
                    $res = Invoke-RsopRun -Names $names
                    $script:LastRun = $res
                    $script:Ui.Folder.Enabled = $true
                    $script:Ui.Last.Enabled = [bool]$res.OpenTarget
                    if ($script:Ui.Open.Checked -and $res.OpenTarget -and ($fmt -contains 'Html')) { try { Start-Process $res.OpenTarget } catch { } }
                }
                finally { Set-UiBusy $false; $script:Ui.Status.Text = '' }
            }
        })

    $f.Add_FormClosing({
            param($s, $e)
            if ($script:Busy) { $script:CancelRequested = $true; $e.Cancel = $true; Add-UiLog 'Stopping... close the window again once it has stopped.' 'Yellow' }
        })
    $f.Add_Shown({ Update-UiSignIn; $script:Ui.Dev.Focus() })
    [void]$f.ShowDialog()
}
#endregion

#region ------------------------------------------------------------------ start
$useGui = $false
if ($Gui) { $useGui = $true }
elseif (-not $NoGui -and $PSBoundParameters.Count -eq 0 -and [Environment]::OSVersion.Platform -eq 'Win32NT') { $useGui = $true }

if ($useGui -and -not $ShowConsole -and -not $env:RSOP_HIDDEN -and $PSCommandPath -and -not (Test-Path variable:psISE)) {
    # Start again with no console window so only the tool window is visible. The console you launched from can be closed or ignored.
    $env:RSOP_HIDDEN = '1'
    try {
        $exe = (Get-Process -Id $PID).Path
        Start-Process $exe -WindowStyle Hidden -ArgumentList @('-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-Gui')
        return
    }
    catch { $env:RSOP_HIDDEN = $null }
}

if ($useGui) {
    # In window mode every Write-Host / Write-Progress in the script is routed into the log box and progress bar.
    function Write-Host {
        [CmdletBinding()]
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline, $Separator)
        Add-UiLog ((@($Object) | ForEach-Object { "$_" }) -join ' ') $ForegroundColor
    }
    function Write-Progress {
        param($Activity, $Status, $PercentComplete, [switch]$Completed, $Id, $ParentId, $SecondsRemaining, $CurrentOperation)
        if ($script:Ui) {
            $script:Ui.Status.Text = $(if ($Completed) { '' } else { "$Activity - $Status" })
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    try { Show-RsopGui }
    catch {
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Intune RSOP')
        exit 1
    }
}
else {
    try {
        $deviceNames = @(Resolve-DeviceInput)
        Connect-Intune
        $res = Invoke-RsopRun -Names $deviceNames
        if ($res.OpenTarget -and -not $NoOpen -and ($Format -contains 'Html')) { try { Start-Process $res.OpenTarget } catch { } }
    }
    catch {
        Write-Host ''
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}
#endregion
