#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Make lab names (*.lab) resolve through the Proxmox BIND9 server, without
    touching any network adapter settings.

.DESCRIPTION
    Adds Windows DNS Client NRPT (Name Resolution Policy Table) rules:

        .lab                  -> 10.0.0.10
        .0.0.10.in-addr.arpa  -> 10.0.0.10   (reverse lookups for 10.0.0.x)

    Only queries for those namespaces are sent to the lab server. Everything else
    keeps using whatever DNS the current network hands out (DHCP), exactly as before.

    This script does NOT:
      - change adapter DNS servers, IP address, gateway, DHCP or IPv6 settings
      - change DNS-over-HTTPS settings
      - touch Wi-Fi / VPN / Hyper-V / WSL adapters in any way

    Because the rules are purely "if the name ends in .lab, ask 10.0.0.10", the
    laptop works normally on any other network: *.lab lookups simply fail there and
    nothing needs to be reset. The rules persist across reboots; run it once.

    Safe to re-run (idempotent): rules created by this script are tagged with the
    comment "home-lab" and are replaced, never duplicated.

    Optional -AddSearchSuffix also appends "lab" to the global DNS suffix search
    list so that short names such as "pve" resolve to pve.lab. Trade-off: on other
    networks a mistyped single-word name is also tried as <name>.lab (which fails
    harmlessly, but may add a short delay). Reset-DNS.ps1 removes only that entry.

.PARAMETER DnsServer
    Lab DNS server IP (Proxmox / BIND9). Default: 10.0.0.10.

.PARAMETER Namespace
    Forward namespaces to send to the lab DNS server. Default: .lab and
    .0.0.10.in-addr.arpa. A leading dot means "this domain and everything below it".

.PARAMETER AddSearchSuffix
    Also add "lab" to the global DNS suffix search list (see description).

.EXAMPLE
    .\Set-LabDNS.ps1

.EXAMPLE
    .\Set-LabDNS.ps1 -WhatIf
    Show what would change without changing anything.

.EXAMPLE
    .\Set-LabDNS.ps1 -AddSearchSuffix

.NOTES
    Test with Resolve-DnsName or ping. nslookup bypasses NRPT by design and will
    not show the lab rules working; use "nslookup pve.lab 10.0.0.10" to test BIND
    directly instead.

    Undo with .\Reset-DNS.ps1 (or Remove-DnsClientNrptRule -Name <guid>).
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$DnsServer = '10.0.0.10',

    [Parameter(Mandatory = $false)]
    [string[]]$Namespace = @('.lab', '.0.0.10.in-addr.arpa'),

    [Parameter(Mandatory = $false)]
    [switch]$AddSearchSuffix
)

$ErrorActionPreference = 'Stop'
$RuleTag = 'home-lab'

$parsed = $null
if (-not [System.Net.IPAddress]::TryParse($DnsServer, [ref]$parsed) -or
    $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
    Write-Host "ERROR: Invalid IPv4 DNS server address: $DnsServer" -ForegroundColor Red
    exit 1
}

Write-Host "`n=== Lab DNS (NRPT) ===" -ForegroundColor Cyan
Write-Host "Lab DNS server : $DnsServer"
Write-Host "Namespaces     : $($Namespace -join ', ')"
Write-Host "Adapters       : not modified (other DNS keeps coming from DHCP)"
Write-Host ""

# Warn if an old version of this script pinned adapter DNS to the lab server only.
$legacy = @()
foreach ($row in @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
    if ($row.ServerAddresses -contains $DnsServer -and $row.ServerAddresses.Count -eq 1) {
        $legacy += $row.InterfaceAlias
    }
}
if ($legacy.Count -gt 0) {
    Write-Host "WARNING: adapter(s) still pinned to $DnsServer as their ONLY DNS server: $($legacy -join ', ')" -ForegroundColor Yellow
    Write-Host "  That is left over from the old Set-LabDNS.ps1 / Set-StaticIPandDNS.ps1 and breaks" -ForegroundColor Yellow
    Write-Host "  internet DNS away from home. Run .\Reset-DNS.ps1 to restore automatic DNS." -ForegroundColor Yellow
    Write-Host ""
}

# Idempotent: drop our previous rules (matched by comment tag), then recreate.
$existing = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object { $_.Comment -eq $RuleTag })
foreach ($rule in $existing) {
    if ($PSCmdlet.ShouldProcess("NRPT rule $($rule.Namespace -join ',')", 'Remove existing home-lab rule')) {
        Remove-DnsClientNrptRule -Name $rule.Name -Force
        Write-Host "Removed old rule: $($rule.Namespace -join ', ')" -ForegroundColor Gray
    }
}

foreach ($ns in $Namespace) {
    if ($PSCmdlet.ShouldProcess("NRPT rule $ns -> $DnsServer", 'Add')) {
        Add-DnsClientNrptRule -Namespace $ns -NameServers $DnsServer `
            -DisplayName "home-lab $ns" -Comment $RuleTag | Out-Null
        Write-Host "Added rule: $ns -> $DnsServer" -ForegroundColor Green
    }
}

if ($AddSearchSuffix) {
    $globalDns = Get-DnsClientGlobalSetting
    $list = @($globalDns.SuffixSearchList)
    if ($list -notcontains 'lab') {
        if ($PSCmdlet.ShouldProcess('Global DNS suffix search list', "Append 'lab'")) {
            Set-DnsClientGlobalSetting -SuffixSearchList ($list + 'lab')
            Write-Host "Appended 'lab' to the DNS suffix search list" -ForegroundColor Green
        }
    } else {
        Write-Host "'lab' already in the DNS suffix search list" -ForegroundColor Gray
    }
}

if ($WhatIfPreference) {
    Write-Host "`n(-WhatIf: no changes were made)`n" -ForegroundColor Yellow
    return
}

Clear-DnsClientCache
Write-Host "DNS cache flushed" -ForegroundColor Green

Write-Host "`n=== Active home-lab NRPT rules ===" -ForegroundColor Cyan
Get-DnsClientNrptRule | Where-Object { $_.Comment -eq $RuleTag } |
    Format-Table Namespace, NameServers, Comment -AutoSize

Write-Host "=== Tests ===" -ForegroundColor Cyan
$labReachable = $false
try {
    $direct = Resolve-DnsName -Name 'pve.lab' -Server $DnsServer -Type A -DnsOnly -ErrorAction Stop |
        Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
    if ($direct) {
        $labReachable = $true
        Write-Host "BIND direct   : pve.lab -> $($direct.IPAddress)" -ForegroundColor Green
    }
} catch {
    Write-Host "BIND direct   : no answer from $DnsServer ($($_.Exception.Message))" -ForegroundColor Yellow
    Write-Host "                Not on the home network? That is fine - the rules do nothing until you are." -ForegroundColor Yellow
}

if ($labReachable) {
    try {
        $sys = Resolve-DnsName -Name 'pve.lab' -Type A -DnsOnly -ErrorAction Stop |
            Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        Write-Host "System (NRPT) : pve.lab -> $($sys.IPAddress)" -ForegroundColor Green
    } catch {
        Write-Host "System (NRPT) : FAILED ($($_.Exception.Message))" -ForegroundColor Red
        Write-Host "                See README > Troubleshooting (Windows)." -ForegroundColor Yellow
    }
}

try {
    $null = Resolve-DnsName -Name 'www.microsoft.com' -Type A -DnsOnly -ErrorAction Stop
    Write-Host "Internet DNS  : www.microsoft.com resolves (normal adapter DNS)" -ForegroundColor Green
} catch {
    Write-Host "Internet DNS  : could not resolve www.microsoft.com ($($_.Exception.Message))" -ForegroundColor Yellow
}

Write-Host "`nDone. Nothing to undo when you leave home. Remove everything with: .\Reset-DNS.ps1`n" -ForegroundColor Green
