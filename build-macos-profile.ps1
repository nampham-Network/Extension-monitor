<#
  build-macos-profile.ps1 — make the macOS equivalent of deploy-all.ps1: one
  configuration profile (.mobileconfig) to upload in Intune as
  Devices > macOS > Configuration > Create > Templates > Custom.

  The .crx / .xpi packages are the same on macOS; only the delivery differs
  (managed preferences instead of the Windows registry). Server URL, token and
  package location are read from deploy-all.ps1, so they are edited in one place.

  Payloads:
    Edge     com.microsoft.Edge                 force-install, Guest off (InPrivate unrestricted)
             com.microsoft.Edge.extensions.<id> server_url, token, hostname
    Chrome   com.google.Chrome (+ .extensions.<id>)  same
    Brave    com.brave.Browser (+ .extensions.<id>)  same
    Firefox  org.mozilla.firefox                force-install, private windows, server_url/token/hostname

  hostname = {{devicename}}: Intune replaces it with each Mac's device name.

  Output: repo\dist\macos\URLMonitor-macOS.mobileconfig
  Usually run by build-packages.ps1; can also be run alone.
#>
$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
$repo = Split-Path (Split-Path $here -Parent) -Parent

# Values from deploy-all.ps1 (single place to edit).
$ps = Get-Content -Raw -Encoding UTF8 (Join-Path $here "deploy-all.ps1")
function Get-Default([string]$name) {
    $m = [regex]::Match($ps, '\[string\]\$' + $name + '\s*=\s*"([^"]*)"')
    if (-not $m.Success) { throw "Cannot read `$$name from deploy-all.ps1" }
    return $m.Groups[1].Value
}
$BaseUrl    = (Get-Default "BaseUrl").TrimEnd("/")
$ServerUrl  = Get-Default "ServerUrl"
$Token      = Get-Default "Token"
$ChromiumId = Get-Default "ChromiumId"
$FirefoxId  = Get-Default "FirefoxId"
$FirefoxXpi = Get-Default "FirefoxXpi"
if (-not $Token) { Write-Warning "Token is empty in deploy-all.ps1: the extension will not be able to send logs." }

$manifest = Get-Content -Raw -Encoding UTF8 (Join-Path (Split-Path $here -Parent) "manifest.json") | ConvertFrom-Json

# ---------------------------------------------------------------- plist helpers
function X([string]$s) { [Security.SecurityElement]::Escape($s) }
function PStr([string]$k, [string]$v) { "<key>$(X $k)</key><string>$(X $v)</string>" }
function PBool([string]$k, [bool]$v) { "<key>$(X $k)</key>" + $(if ($v) { "<true/>" } else { "<false/>" }) }
function PDict([string]$k, [string]$inner) { "<key>$(X $k)</key><dict>$inner</dict>" }
function PArr([string]$k, [string[]]$items) { "<key>$(X $k)</key><array>" + (($items | ForEach-Object { "<string>$(X $_)</string>" }) -join "") + "</array>" }

$payloads = New-Object System.Collections.Generic.List[string]
function Add-Payload([string]$type, [string]$name, [string]$body) {
    $uuid = [guid]::NewGuid().ToString().ToUpper()
    $payloads.Add("<dict>" +
        (PStr "PayloadType" $type) + (PStr "PayloadIdentifier" "com.company.urlmonitor.$type") +
        (PStr "PayloadUUID" $uuid) + "<key>PayloadVersion</key><integer>1</integer>" +
        (PStr "PayloadDisplayName" $name) + $body + "</dict>")
}

# browser = which browser reads this config (Brave reports itself like Chrome).
function Get-ExtConfig([string]$browser) {
    (PStr "server_url" $ServerUrl) + (PStr "token" $Token) + (PStr "hostname" "{{devicename}}") +
    (PStr "browser" $browser)
}

# Chromium family: browser policies + per-extension managed config domain.
$chromium = @(
    @{ Tag = "Edge";   Name = "Microsoft Edge"; Domain = "com.microsoft.Edge" },
    @{ Tag = "Chrome"; Name = "Google Chrome";  Domain = "com.google.Chrome" },
    @{ Tag = "Brave";  Name = "Brave";          Domain = "com.brave.Browser" }
)
foreach ($b in $chromium) {
    $ext = PDict "ExtensionSettings" (PDict $ChromiumId (
        (PStr "installation_mode" "force_installed") + (PStr "update_url" "$BaseUrl/updates.xml") +
        (PBool "override_update_url" $true)))
    # Private windows left unrestricted (no mandatory-extension list, incognito on).
    Add-Payload $b.Domain "URL Monitor - $($b.Name)" (
        $ext + (PBool "BrowserGuestModeEnabled" $false))
    Add-Payload "$($b.Domain).extensions.$ChromiumId" "URL Monitor - $($b.Name) config" (Get-ExtConfig $b.Tag)
}

# Firefox: enterprise policies in org.mozilla.firefox.
$ffExt = PDict "ExtensionSettings" (PDict $FirefoxId (
    (PStr "installation_mode" "force_installed") + (PStr "install_url" "$BaseUrl/$FirefoxXpi") +
    (PBool "private_browsing" $true)))
$ff3p = PDict "3rdparty" (PDict "Extensions" (PDict $FirefoxId (Get-ExtConfig "Firefox")))
# Keep the http:// server reachable: Firefox otherwise upgrades it to https://.
$httpOrigins = @($ServerUrl, $BaseUrl) | Where-Object { $_ -like "http://*" } |
    ForEach-Object { $u = [Uri]$_; "http://$($u.Authority)" } | Select-Object -Unique
$ffAllow = ""
if ($httpOrigins) {
    # Also turn off (locked) HTTPS-First / HTTPS-Only, which rewrite http:// to https://.
    $locked = (PBool "Value" $false) + (PStr "Status" "locked")
    $prefs = (@("dom.security.https_first", "dom.security.https_first_pbm",
                "dom.security.https_first_schemeless",
                "dom.security.https_only_mode", "dom.security.https_only_mode_pbm") |
              ForEach-Object { PDict $_ $locked }) -join ""
    $ffAllow = (PArr "HttpAllowlist" @($httpOrigins)) + (PDict "Preferences" $prefs)
}
Add-Payload "org.mozilla.firefox" "URL Monitor - Firefox" ((PBool "EnterprisePoliciesEnabled" $true) + $ffExt + $ff3p + $ffAllow)

$profileUuid = [guid]::NewGuid().ToString().ToUpper()
$xml = @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>PayloadType</key><string>Configuration</string>
<key>PayloadVersion</key><integer>1</integer>
<key>PayloadIdentifier</key><string>com.company.urlmonitor</string>
<key>PayloadUUID</key><string>$profileUuid</string>
<key>PayloadDisplayName</key><string>Company URL Monitor $(X $manifest.version)</string>
<key>PayloadDescription</key><string>Cài và cấu hình tiện ích giám sát truy cập web của công ty cho Edge, Chrome, Brave, Firefox.</string>
<key>PayloadOrganization</key><string>IT</string>
<key>PayloadScope</key><string>System</string>
<key>PayloadContent</key><array>
$($payloads -join "`n")
</array>
</dict></plist>
"@

$out = Join-Path $repo "dist\macos"
New-Item -ItemType Directory -Force -Path $out | Out-Null
$file = Join-Path $out "URLMonitor-macOS.mobileconfig"
[IO.File]::WriteAllText($file, $xml, (New-Object System.Text.UTF8Encoding($false)))
Write-Output "macOS profile  : $file  (Intune: macOS > Configuration > Templates > Custom)"
