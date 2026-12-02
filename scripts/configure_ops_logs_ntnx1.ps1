# Day 2: points NTNX1's components at Log Management (uk-bhr-p-vcf-logs-1)
# after deploy_ops_logs_ntnx1.ps1, as syslog over TCP 514.
#
#   ESX hosts      Syslog.global.logHost (appended to any existing targets),
#                  the outgoing "syslog" firewall rule, syslog reload, and a
#                  test mark message
#   vCenter        VAMI log forwarding (appended; max 3 targets), with a
#                  connection test
#   NSX Manager    a node syslog exporter on each manager node
#   NSX Edges      a node syslog exporter, through the manager API
#   Ops for networks  the platform's syslog server setting (UDP: it rejects TCP)
#   VCF Operations read-only: Fleet LCM already forwards its logs (CFAPI, 9543)
#
# Not covered: SDDC Manager has no API for its syslog target (it's rsyslog
# over SSH), so it isn't configured here.
#
# Targets that are already set are left alone, so it's safe to re-run.
#   pwsh scripts/configure_ops_logs_ntnx1.ps1            # check + plan only
#   pwsh scripts/configure_ops_logs_ntnx1.ps1 -Apply     # configure
# Needs pwsh 7 with VMware PowerCLI (for the ESX hosts).
param([switch]$Apply)

$LogsFQDN = "uk-bhr-p-vcf-logs-1.jameskilby.cloud"     # 192.168.100.25
$LogsPort = 514
$LogsProtocol = "TCP"

$VCenterFQDN = "uk-bhr-p-vc-2.jameskilby.cloud"
$VCenterUser = "administrator@vsphere.local"
$VCenterPassword = "VMware123!VMware123!"
$ClusterName = "ntnx1-mgmt-cl01"

$NSXFQDN = "uk-bhr-p-nsx-1.jameskilby.cloud"          # cluster VIP
$NSXUser = "admin"
$NSXPassword = "VMware123!VMware123!"
$NSXLevel = "INFO"

$NetPlatformFQDN = "uk-bhr-p-vcfnet-1.jameskilby.cloud"
$NetSyslogProtocol = "UDP"   # 9.1.2 rejects TCP and TLS ("Protocol type is invalid")
$NetUser = "admin@local"
$NetPassword = "VMware123!VMware123!"

$OpsFQDN = "uk-bhr-p-vcfops-1.jameskilby.cloud"
$OpsUser = "admin"
$OpsPassword = "VMware123!VMware123!"

#### DO NOT EDIT BEYOND HERE ####

$ErrorActionPreference = "Stop"
$problems = 0
$marker = "ntnx1-syslog-test-$(Get-Date -Format yyyyMMddHHmmss)"

Function My-Logger {
    param(
        [Parameter(Mandatory=$true)][String]$message,
        [Parameter(Mandatory=$false)][String]$color="green"
    )
    $timeStamp = Get-Date -Format "MM-dd-yyyy_hh:mm:ss"
    Write-Host -NoNewline -ForegroundColor White "[$timestamp]"
    Write-Host -ForegroundColor $color " $message"
}

Function Get-ErrorDetail($err) {
    $d = $err.ErrorDetails.Message
    if ($d) {
        try {
            $j = $d | ConvertFrom-Json
            if ($j.error_message) { return $j.error_message }
            if ($j.details) { return ($j.details | ForEach-Object { $_.message }) -join "; " }
            if ($j.messages) { return ($j.messages | ForEach-Object { $_.default_message }) -join "; " }
            if ($j.message) { return $j.message }
        } catch {}
        return $d
    }
    $err.Exception.Message
}

# Runs one section; a failure is counted and reported, and the others still run
Function Invoke-Step([String]$what, [ScriptBlock]$block) {
    try { & $block } catch {
        $script:problems++
        My-Logger "${what}: $(Get-ErrorDetail $_)" "red"
    }
}

$esxTarget = "$($LogsProtocol.ToLower())://${LogsFQDN}:${LogsPort}"

#### ESX hosts ####

Invoke-Step "ESX" {
    $null = Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false -ParticipateInCEIP $false
    $vi = Connect-VIServer $VCenterFQDN -User $VCenterUser -Password $VCenterPassword -WarningAction SilentlyContinue
    try {
        foreach ($vmhost in (Get-Cluster -Server $vi -Name $ClusterName | Get-VMHost | Sort-Object Name)) {
            $setting = Get-AdvancedSetting -Entity $vmhost -Name "Syslog.global.logHost"
            $current = @("$($setting.Value)".Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $fw = Get-VMHostFirewallException -VMHost $vmhost -Name "syslog"
            $hasTarget = $current | Where-Object { $_ -match [Regex]::Escape($LogsFQDN) }
            if ($hasTarget -and $fw.Enabled) {
                My-Logger "ESX $($vmhost.Name): already sends to ${hasTarget}" "yellow"
                continue
            }
            if (-not $Apply) {
                My-Logger "ESX $($vmhost.Name): would set logHost to $((@($current) + $esxTarget) -join ',') and open the syslog firewall rule" "yellow"
                continue
            }
            if (-not $hasTarget) {
                $value = (@($current) + $esxTarget) -join ","
                $null = $setting | Set-AdvancedSetting -Value $value -Confirm:$false
            }
            if (-not $fw.Enabled) { $null = $fw | Set-VMHostFirewallException -Enabled $true }
            $esxcli = Get-EsxCli -VMHost $vmhost -V2
            $null = $esxcli.system.syslog.reload.Invoke()
            $null = $esxcli.system.syslog.mark.Invoke(@{ message = $marker })
            My-Logger "ESX $($vmhost.Name): logHost=$((Get-AdvancedSetting -Entity $vmhost -Name 'Syslog.global.logHost').Value), firewall open, test mark sent"
        }
    } finally {
        Disconnect-VIServer -Server $vi -Confirm:$false
    }
}

#### vCenter (VAMI log forwarding) ####

Invoke-Step "vCenter" {
    $vcBase = "https://${VCenterFQDN}/api"
    $cred = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${VCenterUser}:${VCenterPassword}"))
    $session = Invoke-RestMethod -Uri "${vcBase}/session" -Method POST -Headers @{ Authorization = "Basic $cred" } -SkipCertificateCheck
    $vcHeaders = @{ "vmware-api-session-id" = $session }
    try {
        # An empty config comes back as [], which @() would turn into one blank entry
        $cfg = @(Invoke-RestMethod -Uri "${vcBase}/appliance/logging/forwarding" -Headers $vcHeaders -SkipCertificateCheck |
            ForEach-Object { $_ } | Where-Object { $_.hostname })
        if ($cfg | Where-Object { $_.hostname -eq $LogsFQDN }) {
            My-Logger "vCenter: already forwards to ${LogsFQDN}" "yellow"
        } elseif ($cfg.Count -ge 3) {
            throw "already has 3 forwarding targets ($(($cfg.hostname) -join ', ')); remove one first"
        } elseif (-not $Apply) {
            My-Logger "vCenter: would add ${LogsProtocol} ${LogsFQDN}:${LogsPort} to log forwarding" "yellow"
        } else {
            $list = @($cfg | ForEach-Object { @{ hostname = $_.hostname; port = $_.port; protocol = $_.protocol } })
            $list += @{ hostname = $LogsFQDN; port = $LogsPort; protocol = $LogsProtocol }
            Invoke-RestMethod -Uri "${vcBase}/appliance/logging/forwarding" -Method PUT -Headers $vcHeaders -SkipCertificateCheck `
                -ContentType "application/json" -Body (@{ cfg_list = $list } | ConvertTo-Json -Depth 5) | Out-Null
            My-Logger "vCenter: added ${LogsProtocol} ${LogsFQDN}:${LogsPort}"
        }
        if ($Apply -or ($cfg | Where-Object { $_.hostname -eq $LogsFQDN })) {
            $test = Invoke-RestMethod -Uri "${vcBase}/appliance/logging/forwarding?action=test" -Method POST -Headers $vcHeaders `
                -SkipCertificateCheck -ContentType "application/json" -Body (@{ send_test_message = $true } | ConvertTo-Json)
            foreach ($t in @($test | Where-Object { $_.hostname -eq $LogsFQDN })) {
                $color = if ($t.state -eq "UP") { "green" } else { $script:problems++; "red" }
                My-Logger "vCenter: connection test to $($t.hostname): $($t.state) $($t.message.default_message)" $color
            }
        }
    } finally {
        Invoke-RestMethod -Uri "${vcBase}/session" -Method DELETE -Headers $vcHeaders -SkipCertificateCheck | Out-Null
    }
}

#### NSX Manager nodes and Edges ####

$nsxCred = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${NSXUser}:${NSXPassword}"))
$nsxHeaders = @{ Authorization = "Basic $nsxCred"; Accept = "application/json" }

# $base is the node API root: https://<manager-node>/api/v1/node or
# https://<vip>/api/v1/transport-nodes/<edge-id>/node
Function Add-NsxExporter([String]$what, [String]$base) {
    $list = (Invoke-RestMethod -Uri "${base}/services/syslog/exporters" -Headers $nsxHeaders -SkipCertificateCheck).results
    if ($list | Where-Object { $_.server -eq $LogsFQDN }) {
        My-Logger "${what}: already exports to ${LogsFQDN}" "yellow"
        return
    }
    if (-not $Apply) {
        My-Logger "${what}: would add syslog exporter ${LogsProtocol} ${LogsFQDN}:${LogsPort} (${NSXLevel})" "yellow"
        return
    }
    $body = @{
        exporter_name = "vcf-logs"
        server = $LogsFQDN
        port = $LogsPort
        protocol = $LogsProtocol
        level = $NSXLevel
    } | ConvertTo-Json
    Invoke-RestMethod -Uri "${base}/services/syslog/exporters" -Method POST -Headers $nsxHeaders -SkipCertificateCheck `
        -ContentType "application/json" -Body $body | Out-Null
    My-Logger "${what}: added syslog exporter ${LogsFQDN}:${LogsPort}"
}

Invoke-Step "NSX" {
    $nodes = (Invoke-RestMethod -Uri "https://${NSXFQDN}/api/v1/cluster/nodes" -Headers $nsxHeaders -SkipCertificateCheck).results |
        Where-Object { $_.manager_role }
    foreach ($n in $nodes) {
        # Talk to each manager node directly: node settings are per node, not cluster-wide
        $addr = if ($n.fqdn) { $n.fqdn } else { ($n.manager_role.api_listen_addr.ip_address) }
        Invoke-Step "NSX Manager ${addr}" { Add-NsxExporter "NSX Manager ${addr}" "https://${addr}/api/v1/node" }
    }
    $edges = (Invoke-RestMethod -Uri "https://${NSXFQDN}/api/v1/transport-nodes?node_types=EdgeNode" -Headers $nsxHeaders -SkipCertificateCheck).results
    foreach ($e in $edges) {
        Invoke-Step "NSX Edge $($e.display_name)" {
            Add-NsxExporter "NSX Edge $($e.display_name)" "https://${NSXFQDN}/api/v1/transport-nodes/$($e.id)/node"
        }
    }
}

#### Operations for networks ####

Invoke-Step "Operations for networks" {
    $NetBase = "https://${NetPlatformFQDN}/api/ni"
    $token = (Invoke-RestMethod -Uri "${NetBase}/auth/token" -Method POST -SkipCertificateCheck -ContentType "application/json" `
        -Body (@{ username = $NetUser; password = $NetPassword; domain = @{ domain_type = "LOCAL" } } | ConvertTo-Json)).token
    $niHeaders = @{ Authorization = "NetworkInsight $token"; Accept = "application/json" }
    $current = (Invoke-RestMethod -Uri "${NetBase}/settings/syslog" -Headers $niHeaders -SkipCertificateCheck).data
    if ($current | Where-Object { $_.ip_or_fqdn -eq $LogsFQDN }) {
        My-Logger "Operations for networks: already sends syslog to ${LogsFQDN}" "yellow"
    } elseif (-not $Apply) {
        My-Logger "Operations for networks: would add syslog server ${NetSyslogProtocol} ${LogsFQDN}:${LogsPort}" "yellow"
    } else {
        Invoke-RestMethod -Uri "${NetBase}/settings/syslog" -Method POST -Headers $niHeaders -SkipCertificateCheck -ContentType "application/json" `
            -Body (@{ ip_or_fqdn = $LogsFQDN; port = $LogsPort; protocol = $NetSyslogProtocol } | ConvertTo-Json) | Out-Null
        $saved = (Invoke-RestMethod -Uri "${NetBase}/settings/syslog" -Headers $niHeaders -SkipCertificateCheck).data |
            Where-Object { $_.ip_or_fqdn -eq $LogsFQDN }
        My-Logger "Operations for networks: added syslog server ($($saved | ConvertTo-Json -Compress))"
    }
}

#### VCF Operations (read-only) ####

Invoke-Step "VCF Operations" {
    $OpsBase = "https://${OpsFQDN}/suite-api/api"
    $opsToken = (Invoke-RestMethod -Uri "${OpsBase}/auth/token/acquire" -Method POST -SkipCertificateCheck `
        -ContentType "application/json" -Headers @{ Accept = "application/json" } `
        -Body (@{ username = $OpsUser; password = $OpsPassword } | ConvertTo-Json)).token
    $fwd = Invoke-RestMethod -Uri "${OpsBase}/logs/forwarding" -SkipCertificateCheck `
        -Headers @{ Authorization = "OpsToken $opsToken"; Accept = "application/json" }
    if ($fwd.enabled -and $fwd.host -eq $LogsFQDN) {
        My-Logger "VCF Operations: forwards $($fwd.entities -join ', ') to $($fwd.host):$($fwd.port) ($($fwd.protocol))"
    } else {
        $script:problems++
        My-Logger "VCF Operations: log forwarding is enabled=$($fwd.enabled) to '$($fwd.host)'; set it in Administration > Management > Log Forwarding" "red"
    }
}

if ($problems -gt 0) {
    My-Logger "Finished with ${problems} problem(s)" "red"
    exit 1
}
if (-not $Apply) {
    My-Logger "Checks passed. Re-run with -Apply to configure forwarding." "yellow"
} else {
    My-Logger "Done. In Log Management, search for '${marker}' to see the ESX test marks arrive."
}
