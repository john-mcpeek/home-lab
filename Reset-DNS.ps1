#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Safety net: remove everything the home-lab Windows scripts (old or new) may have
    changed, returning DNS/network settings to Windows defaults.

.DESCRIPTION
    Removes / restores, in this order:

      1. NRPT rules created by Set-LabDNS.ps1 (comment "home-lab"), plus any NRPT rule
         for .lab or the lab reverse zone pointing at the lab DNS server.
      2. "lab" from the global DNS suffix search list (only that entry).
      3. Leftovers from the OLD scripts, on adapters that carry the lab signature
         (DNS server list contains the lab DNS server, or connection-specific suffix
         is "lab"):
           - DNS servers reset to automatic (DHCP)
           - connection-specific suffix cleared
           - if the adapter was left on a static IPv4 address (Set-StaticIPandDNS.ps1):
             DHCP re-enabled, static address/gateway removed
      4. IPv6 re-enabled on adapters where the old Set-StaticIPandDNS.ps1 disabled it
         (use -SkipIPv6 to leave IPv6 bindings alone).
      5. DNS-over-HTTPS defaults restored: removes the EnableAutoDoh=0 registry value
         the old scripts wrote and re-adds the built-in Cloudflare / Google / Quad9 DoH
         server entries if they are missing. A reboot may be needed for the registry
         change to take effect.
      6. DNS client cache flushed.

    Adapters that do not carry the lab signature are not touched, so unrelated manual
    DNS settings (e.g. a static DNS on another NIC) are preserved. Use -AllAdapters to
    force every adapter back to automatic DNS regardless.

    Does not release/renew DHCP leases by default (that can drop your connection);
    use -RenewDhcp if an adapter is still without DNS afterwards.

.PARAMETER DnsServer
    Lab DNS server IP used to recognise leftovers. Default: 10.0.0.10.

.PARAMETER AdapterName
    Limit step 3 to one adapter (e.g. "Wi-Fi"). Default: all adapters (including ones
    that are currently disconnected).

.PARAMETER AllAdapters
    Reset DNS servers and suffix to automatic on every selected adapter, not just
    those with the lab signature.

.PARAMETER RenewDhcp
    Run ipconfig /renew for each adapter that was changed.

.PARAMETER SkipIPv6
    Do not re-enable IPv6 bindings.

.EXAMPLE
    .\Reset-DNS.ps1

.EXAMPLE
    .\Reset-DNS.ps1 -WhatIf

.EXAMPLE
    .\Reset-DNS.ps1 -AllAdapters -RenewDhcp
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$DnsServer = '10.0.0.10',

    [Parameter(Mandatory = $false)]
    [string]$AdapterName,

    [Parameter(Mandatory = $false)]
    [switch]$AllAdapters,

    [Parameter(Mandatory = $false)]
    [switch]$RenewDhcp,

    [Parameter(Mandatory = $false)]
    [switch]$SkipIPv6
)

$ErrorActionPreference = 'Continue'
$RuleTag = 'home-lab'
$labNamespaces = @('.lab', 'lab', '.0.0.10.in-addr.arpa', '0.0.10.in-addr.arpa')

Write-Host "`n=== Reset home-lab Windows network changes ===" -ForegroundColor Cyan

# ---------------------------------------------------------------- 1. NRPT rules
Write-Host "`n[1/6] NRPT rules" -ForegroundColor Yellow
$rules = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
    ($_.Comment -eq $RuleTag) -or
    ((@($_.Namespace) | Where-Object { $labNamespaces -contains $_ }) -and (@($_.NameServers) -contains $DnsServer))
})
if ($rules.Count -eq 0) {
    Write-Host "  none found" -ForegroundColor Gray
}
foreach ($rule in $rules) {
    if ($PSCmdlet.ShouldProcess("NRPT rule $($rule.Namespace -join ',') -> $($rule.NameServers -join ',')", 'Remove')) {
        try {
            Remove-DnsClientNrptRule -Name $rule.Name -Force -ErrorAction Stop
            Write-Host "  removed: $($rule.Namespace -join ', ') -> $($rule.NameServers -join ', ')" -ForegroundColor Green
        } catch {
            Write-Host "  ERROR removing rule: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

# ------------------------------------------------------------ 2. search suffix list
Write-Host "`n[2/6] Global DNS suffix search list" -ForegroundColor Yellow
try {
    $globalDns = Get-DnsClientGlobalSetting
    $list = @($globalDns.SuffixSearchList)
    if ($list -contains 'lab') {
        if ($PSCmdlet.ShouldProcess('Global DNS suffix search list', "Remove 'lab'")) {
            $newList = @($list | Where-Object { $_ -ne 'lab' })
            Set-DnsClientGlobalSetting -SuffixSearchList $newList
            Write-Host "  removed 'lab' (remaining: $($newList -join ', '))" -ForegroundColor Green
        }
    } else {
        Write-Host "  'lab' not present" -ForegroundColor Gray
    }
} catch {
    Write-Host "  WARNING: $($_.Exception.Message)" -ForegroundColor Yellow
}

# ------------------------------------------------------------ 3. adapters
Write-Host "`n[3/6] Adapters (old script leftovers)" -ForegroundColor Yellow
if ($AdapterName) {
    $adapters = @(Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue)
    if ($adapters.Count -eq 0) {
        Write-Host "ERROR: Adapter '$AdapterName' not found" -ForegroundColor Red
        Get-NetAdapter | Format-Table Name, Status, InterfaceDescription -AutoSize
        exit 1
    }
} else {
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
}

$changed = @()
foreach ($adapter in $adapters) {
    $idx = $adapter.InterfaceIndex
    $dns = Get-DnsClientServerAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $client = Get-DnsClient -InterfaceIndex $idx -ErrorAction SilentlyContinue
    $dnsList = @($dns.ServerAddresses)
    $suffix = $client.ConnectionSpecificSuffix

    $hasLabDns = $dnsList -contains $DnsServer
    $hasLabSuffix = ($suffix -eq 'lab')
    if (-not ($AllAdapters -or $hasLabDns -or $hasLabSuffix)) {
        Write-Host "  $($adapter.Name): untouched (DNS: $(if ($dnsList.Count) { $dnsList -join ', ' } else { 'automatic' }))" -ForegroundColor Gray
        continue
    }

    Write-Host "  $($adapter.Name) ($($adapter.Status)): DNS=[$($dnsList -join ', ')] suffix='$suffix'" -ForegroundColor Cyan

    # Static IPv4 left behind by the old Set-StaticIPandDNS.ps1?
    $ipif = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $isStatic = $ipif -and $ipif.Dhcp -eq 'Disabled'
    $isVirtualOrLoopback = $adapter.Virtual -or $adapter.InterfaceDescription -match 'Loopback'
    if ($isStatic -and ($hasLabDns -or $hasLabSuffix) -and -not $isVirtualOrLoopback) {
        if ($PSCmdlet.ShouldProcess($adapter.Name, 'Re-enable DHCP and remove static IPv4 address/gateway')) {
            try {
                Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                    Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
                Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.PrefixOrigin -eq 'Manual' } |
                    Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
                Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -Dhcp Enabled
                Write-Host "    static IPv4 removed, DHCP enabled" -ForegroundColor Green
            } catch {
                Write-Host "    ERROR restoring DHCP: $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }

    if ($PSCmdlet.ShouldProcess($adapter.Name, 'Reset DNS servers to automatic and clear connection-specific suffix')) {
        try {
            Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction Stop
            Write-Host "    DNS servers -> automatic (DHCP)" -ForegroundColor Green
            Set-DnsClient -InterfaceIndex $idx -ConnectionSpecificSuffix '' -RegisterThisConnectionsAddress $true -UseSuffixWhenRegistering $false -ErrorAction Stop
            Write-Host "    connection-specific suffix cleared" -ForegroundColor Green
            $changed += $adapter
        } catch {
            Write-Host "    ERROR: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

# ------------------------------------------------------------ 4. IPv6
Write-Host "`n[4/6] IPv6 bindings" -ForegroundColor Yellow
if ($SkipIPv6) {
    Write-Host "  skipped (-SkipIPv6)" -ForegroundColor Gray
} else {
    $v6off = @(Get-NetAdapterBinding -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue | Where-Object { -not $_.Enabled })
    if ($AdapterName) { $v6off = @($v6off | Where-Object { $_.Name -eq $AdapterName }) }
    if ($v6off.Count -eq 0) {
        Write-Host "  all adapters already have IPv6 enabled" -ForegroundColor Gray
    }
    foreach ($b in $v6off) {
        if ($PSCmdlet.ShouldProcess($b.Name, 'Enable IPv6 binding')) {
            try {
                Enable-NetAdapterBinding -Name $b.Name -ComponentID ms_tcpip6 -ErrorAction Stop
                Write-Host "  $($b.Name): IPv6 re-enabled" -ForegroundColor Green
            } catch {
                Write-Host "  $($b.Name): ERROR $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }
}

# ------------------------------------------------------------ 5. DoH
Write-Host "`n[5/6] DNS-over-HTTPS defaults" -ForegroundColor Yellow
$dohKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters'
try {
    $cur = Get-ItemProperty -Path $dohKey -Name EnableAutoDoh -ErrorAction SilentlyContinue
    if ($null -ne $cur -and $cur.EnableAutoDoh -eq 0) {
        if ($PSCmdlet.ShouldProcess("$dohKey\EnableAutoDoh", 'Remove (restore Windows default)')) {
            Remove-ItemProperty -Path $dohKey -Name EnableAutoDoh -ErrorAction Stop
            Write-Host "  removed EnableAutoDoh=0 (reboot may be needed to take effect)" -ForegroundColor Green
        }
    } elseif ($null -ne $cur) {
        Write-Host "  EnableAutoDoh=$($cur.EnableAutoDoh) was not set by these scripts - left alone" -ForegroundColor Gray
    } else {
        Write-Host "  EnableAutoDoh not set (default)" -ForegroundColor Gray
    }
} catch {
    Write-Host "  WARNING: $($_.Exception.Message)" -ForegroundColor Yellow
}

if (Get-Command Add-DnsClientDohServerAddress -ErrorAction SilentlyContinue) {
    $wellKnown = @(
        @{ Addr = '1.1.1.1';              Tpl = 'https://cloudflare-dns.com/dns-query' },
        @{ Addr = '1.0.0.1';              Tpl = 'https://cloudflare-dns.com/dns-query' },
        @{ Addr = '2606:4700:4700::1111'; Tpl = 'https://cloudflare-dns.com/dns-query' },
        @{ Addr = '2606:4700:4700::1001'; Tpl = 'https://cloudflare-dns.com/dns-query' },
        @{ Addr = '8.8.8.8';              Tpl = 'https://dns.google/dns-query' },
        @{ Addr = '8.8.4.4';              Tpl = 'https://dns.google/dns-query' },
        @{ Addr = '2001:4860:4860::8888'; Tpl = 'https://dns.google/dns-query' },
        @{ Addr = '2001:4860:4860::8844'; Tpl = 'https://dns.google/dns-query' },
        @{ Addr = '9.9.9.9';              Tpl = 'https://dns.quad9.net/dns-query' },
        @{ Addr = '149.112.112.112';      Tpl = 'https://dns.quad9.net/dns-query' },
        @{ Addr = '2620:fe::fe';          Tpl = 'https://dns.quad9.net/dns-query' },
        @{ Addr = '2620:fe::9';           Tpl = 'https://dns.quad9.net/dns-query' }
    )
    $have = @(Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddress })
    $missing = @($wellKnown | Where-Object { $have -notcontains $_.Addr })
    if ($missing.Count -eq 0) {
        Write-Host "  built-in DoH server list intact" -ForegroundColor Gray
    }
    foreach ($m in $missing) {
        if ($PSCmdlet.ShouldProcess("DoH server $($m.Addr)", 'Restore built-in entry')) {
            try {
                Add-DnsClientDohServerAddress -ServerAddress $m.Addr -DohTemplate $m.Tpl -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction Stop | Out-Null
                Write-Host "  restored DoH server $($m.Addr)" -ForegroundColor Green
            } catch {
                Write-Host "  could not restore $($m.Addr): $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }
}

# ------------------------------------------------------------ 6. cache / renew
Write-Host "`n[6/6] Cache" -ForegroundColor Yellow
if ($WhatIfPreference) {
    Write-Host "`n(-WhatIf: no changes were made)`n" -ForegroundColor Yellow
    return
}
Clear-DnsClientCache
Write-Host "  DNS cache flushed" -ForegroundColor Green

if ($RenewDhcp) {
    foreach ($a in $changed) {
        Write-Host "  renewing DHCP on $($a.Name)..." -ForegroundColor Gray
        ipconfig /renew "$($a.Name)" 2>&1 | Out-Null
    }
}

Write-Host "`n=== Result ===" -ForegroundColor Cyan
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -notmatch 'Loopback' } |
    Format-Table InterfaceAlias, @{ n = 'DNS (empty = automatic/no lease)'; e = { $_.ServerAddresses -join ', ' } } -AutoSize
$left = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object { $_.Comment -eq $RuleTag })
Write-Host "Remaining home-lab NRPT rules: $($left.Count)" -ForegroundColor $(if ($left.Count -eq 0) { 'Green' } else { 'Yellow' })
Write-Host "`nDone. Re-apply lab name resolution any time with .\Set-LabDNS.ps1`n" -ForegroundColor Green
