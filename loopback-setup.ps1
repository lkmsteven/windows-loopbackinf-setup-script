#requires -RunAsAdministrator
<#
.SYNOPSIS
Interactive script to create and configure a Microsoft KM-TEST Loopback Adapter for Direct Route Mode.

.STEPS
1) Prompts for VIP (IPv4) and subnet mask
2) Checks if the VIP/mask already exists and reports adapter if found
3) Creates the loopback adapter (pnputil -> fallback to devcon if available)
4) Renames loopback to "KM-TEST Loopback"
5) Assigns VIP/mask to loopback
6) Enables weak host receive/send on loopback and weak host receive on ingress interface
7) Reports success or detailed error code

.NOTE
Run in an elevated PowerShell session (Administrator).

Enhanced: If the VIP/prefix already exists, report adapter and proceed to enforce weak host settings
for Direct Route Mode on the VIP’s adapter and the ingress adapter (no duplicate creation).

How to run the script:
1) Open PowerShell as Administrator
2) cd to the script directory
3) Set execution policy if needed: Set-ExecutionPolicy RemoteSigned -Scope Process
4) Run the script: .\loopback-setup.ps1

#>

function Convert-MaskToPrefix {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$Mask
    )
    $octets = $Mask.Split('.')
    if ($octets.Count -ne 4) { throw "Invalid subnet mask format: $Mask" }
    $prefix = 0
    foreach ($octet in $octets) {
        [int]$o = 0
        if (-not [int]::TryParse($octet, [ref]$o) -or $o -lt 0 -or $o -gt 255) {
            throw "Invalid subnet mask octet: $octet"
        }
        $bits = [Convert]::ToString($o,2).PadLeft(8,'0')
        if ($bits.Contains('01')) { throw "Non-contiguous subnet mask: $Mask" }
        $prefix += ($bits.ToCharArray() | Where-Object { $_ -eq '1' }).Count
    }
    return [byte]$prefix
}

function Get-IngressInterfaceAlias {
    # pick best default route for IPv4
    $defaultRoute = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "0.0.0.0/0" `
        | Sort-Object -Property RouteMetric, InterfaceMetric `
        | Select-Object -First 1
    return $defaultRoute.InterfaceAlias
}

function Ensure-WeakHost {
    param(
        [Parameter(Mandatory=$true)][string]$VipAlias,
        [Parameter(Mandatory=$false)][string]$IngressAlias
    )
    # Enable weak host on VIP adapter
    Set-NetIPInterface -InterfaceAlias $VipAlias -AddressFamily IPv4 `
        -WeakHostReceive Enabled -WeakHostSend Enabled -ErrorAction Stop
    # Enable weak host receive on ingress adapter if different from VIP adapter
    if ($IngressAlias -and $IngressAlias -ne $VipAlias) {
        Set-NetIPInterface -InterfaceAlias $IngressAlias -AddressFamily IPv4 `
            -WeakHostReceive Enabled -ErrorAction Stop
    }
}

# Check elevation
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "This script must be run as Administrator."
    exit 1
}

try {
    $ip = Read-Host "Enter IPv4 address for Loopback (VIP)"
    if (-not [System.Net.IPAddress]::TryParse($ip, [ref]([System.Net.IPAddress]$null))) {
        throw "Invalid IPv4 address input: $ip"
    }

    $mask = Read-Host "Enter Subnet Mask (e.g. 255.255.255.0)"
    $prefix = Convert-MaskToPrefix -Mask $mask

    # Look for exact match VIP/prefix
    $existing = Get-NetIPAddress -AddressFamily IPv4 -IPAddress $ip -ErrorAction SilentlyContinue
    $exact = $existing | Where-Object { $_.PrefixLength -eq $prefix } | Select-Object -First 1

    if ($exact) {
        $alias = $exact.InterfaceAlias
        $adapter = Get-NetAdapter -Name $alias -ErrorAction SilentlyContinue
        Write-Warning ("Loopback (VIP) already exists on adapter '{0}' with IP {1}/{2}." -f $alias, $ip, $prefix)
        if ($adapter) {
            Write-Host ("Adapter description: {0}" -f $adapter.InterfaceDescription)
        }

        # Proceed to enforce weak host for Direct Route Mode
        $ingress = Get-IngressInterfaceAlias
        Ensure-WeakHost -VipAlias $alias -IngressAlias $ingress

        # Report
        $vipIf = Get-NetIPInterface -InterfaceAlias $alias -AddressFamily IPv4
        Write-Host "Weak host configuration applied to existing VIP:"
        Write-Host ("  Adapter Alias   : {0}" -f $alias)
        if ($adapter) { Write-Host ("  Description     : {0}" -f $adapter.InterfaceDescription) }
        Write-Host ("  VIP             : {0}/{1}" -f $ip, $prefix)
        Write-Host ("  WeakHostReceive : {0}" -f $vipIf.WeakHostReceive)
        Write-Host ("  WeakHostSend    : {0}" -f $vipIf.WeakHostSend)
        if ($ingress) { Write-Host ("Ingress interface weakhostreceive enabled on: {0}" -f $ingress) }
        return
    }

    $proceed = Read-Host "Loopback VIP not found. Proceed to create the KM-TEST Loopback Adapter and assign IP? (Y/N)"
    if ($proceed -notin @('Y','y','Yes','YES')) {
        Write-Host "Aborted by user."
        return
    }

    # Snapshot adapters before creation
    $before = Get-NetAdapter -IncludeHidden | Select-Object -ExpandProperty Name

    # Try pnputil with inbox netloop.inf
    $pnputilExe = (Get-Command pnputil.exe -ErrorAction Stop).Source
    $pnpu = Start-Process -FilePath $pnputilExe -ArgumentList @('/add-driver', "$env:WINDIR\inf\netloop.inf", '/install') -Wait -PassThru -WindowStyle Hidden
    $pnpec = $pnpu.ExitCode
    Start-Sleep -Seconds 2

    $after = Get-NetAdapter -IncludeHidden
    $loop = $after | Where-Object { $_.InterfaceDescription -like "*KM-TEST Loopback*" -and $_.Name -notin $before } | Select-Object -First 1

    if (-not $loop) {
        # Fallback to devcon if available
        $devcon = Get-Command devcon.exe -ErrorAction SilentlyContinue
        if ($devcon) {
            $devproc = Start-Process -FilePath $devcon.Source -ArgumentList @('install', "$env:WINDIR\inf\netloop.inf", '*msloop') -Wait -PassThru -WindowStyle Hidden
            $devconEC = $devproc.ExitCode
            Start-Sleep -Seconds 2
            $after2 = Get-NetAdapter -IncludeHidden
            $loop = $after2 | Where-Object { $_.InterfaceDescription -like "*KM-TEST Loopback*" -and $_.Name -notin $before } | Select-Object -First 1
            if (-not $loop) {
                throw "Failed to create KM-TEST Loopback Adapter. pnputil exit $pnpec; devcon exit $devconEC."
            }
        } else {
            throw "Failed to create KM-TEST Loopback Adapter. pnputil exit $pnpec and devcon.exe not found."
        }
    }

    # Rename to predictable alias
    $desiredAlias = "KM-TEST Loopback"
    if ($loop.Name -ne $desiredAlias) {
        Rename-NetAdapter -Name $loop.Name -NewName $desiredAlias -ErrorAction Stop
        $loop = Get-NetAdapter -Name $desiredAlias
    }

    # Remove any existing IPv4s on the loopback to avoid duplicates
    Get-NetIPAddress -InterfaceAlias $loop.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
        try { Remove-NetIPAddress -InterfaceAlias $loop.Name -IPAddress $_.IPAddress -Confirm:$false -ErrorAction Stop } catch {}
    }

    # Assign VIP
    New-NetIPAddress -InterfaceAlias $loop.Name -IPAddress $ip -PrefixLength $prefix -AddressFamily IPv4 -ErrorAction Stop

    # Enforce weak host
    $ingressAlias = Get-IngressInterfaceAlias
    Ensure-WeakHost -VipAlias $loop.Name -IngressAlias $ingressAlias

    # Summarize success
    $loopIP = Get-NetIPAddress -InterfaceAlias $loop.Name -AddressFamily IPv4 | Where-Object { $_.IPAddress -eq $ip }
    $loopIf = Get-NetIPInterface -InterfaceAlias $loop.Name -AddressFamily IPv4
    $ingIf = if ($ingressAlias) { Get-NetIPInterface -InterfaceAlias $ingressAlias -AddressFamily IPv4 }

    Write-Host "Success. Loopback configured:"
    Write-Host ("  Adapter Alias   : {0}" -f $loop.Name)
    Write-Host ("  Description     : {0}" -f $loop.InterfaceDescription)
    Write-Host ("  VIP             : {0}/{1}" -f $loopIP.IPAddress, $loopIP.PrefixLength)
    Write-Host ("  WeakHostReceive : {0}" -f $loopIf.WeakHostReceive)
    Write-Host ("  WeakHostSend    : {0}" -f $loopIf.WeakHostSend)
    if ($ingIf) {
        Write-Host ("Ingress interface weakhostreceive enabled on: {0}" -f $ingressAlias)
    }
}
catch {
    $hresult = if ($_.Exception -and $_.Exception.HResult) { $_.Exception.HResult } else { $LASTEXITCODE }
    Write-Error ("Failed: {0}" -f $_.Exception.Message)
    Write-Error ("Error code: {0}" -f $hresult)
    exit 1
}
