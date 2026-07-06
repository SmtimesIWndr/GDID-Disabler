# What "disable" does:
#   1. Stops and disables CDPSvc and CDPUserSvc
#   2. Turns off Activity History via policy
#   3. Blocks the DDS / Activity / WNS-notify domains in the hosts file
#   4. Clears %LOCALAPPDATA%\ConnectedDevicesPlatform.

param(
  [ValidateSet('disable','enable','status','menu')]
  [string]$Mode = 'menu'
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
  ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
  Start-Process powershell -Verb RunAs -Wait -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode $Mode"
  exit
}

$ErrorActionPreference = 'Continue'
$StateDir = "$env:ProgramData\GdidDisabler"
$SvcState = "$StateDir\services.json"
$HostsBak = "$StateDir\hosts.backup"
$Hosts    = "$env:WINDIR\System32\drivers\etc\hosts"
$MarkA    = '#GDID-BLOCKER START'
$MarkB    = '#GDID-BLOCKER END'
New-Item -ItemType Directory -Force $StateDir | Out-Null

$Services = 'CDPSvc','CDPUserSvc'
$PolKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
$PolVals = 'EnableActivityFeed','PublishUserActivities','UploadUserActivities'
$Domains = @(
  'dds.microsoft.com','fd.dds.microsoft.com','cs.dds.microsoft.com',
  'aad.cs.dds.microsoft.com','continuum.dds.microsoft.com','cdpcs.access.microsoft.com',
  'activity.windows.com','activity.microsoft.com','assets.activity.windows.com',
  'ppe.activity.windows.com',
  'client.wns.windows.com','global.notify.windows.com','sinnc-df.notify.windows.com',
  'bn2-df.notify.windows.com','bn3p.notify.windows.com','db3p.notify.windows.com'
) # I think there are more but disabling the svcs should fully disable GDID sending

function Stop-And-Disable {
  if (-not (Test-Path $SvcState)) {
    $orig = @{}
    foreach ($s in $Services) {
      $st = (Get-Service $s -EA SilentlyContinue).StartType
      if ($st) { $orig[$s] = "$st" }
    }
    $orig | ConvertTo-Json | Set-Content $SvcState
  }
  Get-Service | Where-Object { $_.Name -match '^CDPUserSvc' } | ForEach-Object { & sc.exe stop $_.Name | Out-Null }
  & sc.exe stop CDPSvc | Out-Null
  Start-Sleep 2
  foreach ($s in $Services) { & sc.exe config $s start= disabled | Out-Null }
}

function Restore-Services {
  $map = @{ Automatic='auto'; Manual='demand'; Disabled='disabled'; AutomaticDelayedStart='delayed-auto' }
  $orig = @{}
  if (Test-Path $SvcState) { (Get-Content $SvcState -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $orig[$_.Name] = $_.Value } }
  foreach ($s in $Services) {
    $want = if ($orig.ContainsKey($s)) { $map[$orig[$s]] } else { 'demand' }
    if (-not $want) { $want = 'demand' }
    & sc.exe config $s start= $want | Out-Null
  }
  & sc.exe start CDPSvc | Out-Null
}

function Set-ActivityHistory([int]$on) {
  New-Item -Path $PolKey -Force | Out-Null
  foreach ($v in $PolVals) { New-ItemProperty -Path $PolKey -Name $v -Value $on -PropertyType DWord -Force | Out-Null }
}
function Clear-ActivityHistory {
  foreach ($v in $PolVals) { Remove-ItemProperty -Path $PolKey -Name $v -EA SilentlyContinue }
}

function Block-Domains {
  if (-not (Test-Path $HostsBak)) { Copy-Item $Hosts $HostsBak -Force }
  $lines = Get-Content $Hosts -EA SilentlyContinue | Where-Object { $_ -notmatch 'GDID-BLOCK' }
  $clean = @()
  $inside = $false
  foreach ($l in (Get-Content $Hosts -EA SilentlyContinue)) {
    if ($l -eq $MarkA) { $inside = $true; continue }
    if ($l -eq $MarkB) { $inside = $false; continue }
    if (-not $inside) { $clean += $l }
  }
  $block = @($MarkA) + ($Domains | ForEach-Object { "0.0.0.0 $_" }) + @($MarkB)
  Set-Content $Hosts ($clean + $block) -Encoding ASCII
  ipconfig /flushdns | Out-Null
}
function Unblock-Domains {
  $clean = @(); $inside = $false
  foreach ($l in (Get-Content $Hosts -EA SilentlyContinue)) {
    if ($l -eq $MarkA) { $inside = $true; continue }
    if ($l -eq $MarkB) { $inside = $false; continue }
    if (-not $inside) { $clean += $l }
  }
  Set-Content $Hosts $clean -Encoding ASCII
  ipconfig /flushdns | Out-Null
}

function Clear-CdpCache {
  $dir = "$env:LOCALAPPDATA\ConnectedDevicesPlatform"
  if (Test-Path $dir) {
    try { Remove-Item $dir -Recurse -Force -EA Stop; Write-Host "    cleared $dir" }
    catch { Write-Host "    could not fully clear (files locked?): $_" }
  } else { Write-Host "    $dir not present" }
}

function Show-Status {
  Write-Host "GDID pipeline status"
  foreach ($s in $Services) {
    $svc = Get-Service $s -EA SilentlyContinue
    "{0,-12} state={1,-8} start={2}" -f $s, ($svc.Status), ($svc.StartType)
  }
  Get-Service | Where-Object { $_.Name -match '^CDPUserSvc' } | ForEach-Object { "  instance {0} = {1}" -f $_.Name, $_.Status }
  Write-Host "Activity History policy:"
  foreach ($v in $PolVals) {
    $val = (Get-ItemProperty $PolKey -Name $v -EA SilentlyContinue).$v
    "  {0,-22}= {1}" -f $v, ($(if ($null -eq $val) {'(default/on)'} else {$val}))
  }
  $blocked = (Get-Content $Hosts -EA SilentlyContinue | Select-String 'GDID-BLOCK START') -ne $null
  Write-Host ("hosts block present: {0}" -f $blocked)
  Write-Host ("CDP cache present:   {0}" -f (Test-Path "$env:LOCALAPPDATA\ConnectedDevicesPlatform"))
}

function Invoke-Action([string]$m) {
  switch ($m) {
    'disable' {
      Write-Host "Disabling CDP services..."; Stop-And-Disable
      Write-Host "Turning off Activity History..."; Set-ActivityHistory 0
      Write-Host "Blocking DDS / Activity / notify domains in hosts..."; Block-Domains
      Write-Host "Clearing CDP cache..."; Clear-CdpCache
      Write-Host "`nDisabled.`n"; Show-Status
    }
    'enable' {
      Write-Host "Restoring CDP services..."; Restore-Services
      Write-Host "Restoring Activity History default..."; Clear-ActivityHistory
      Write-Host "Unblocking domains..."; Unblock-Domains
      Write-Host "`nReverted (the CDP cache rebuilds itself).`n"; Show-Status
    }
    'status' { Show-Status }
  }
}

if ($Mode -ne 'menu') { Invoke-Action $Mode; exit }
while ($true) {
  Write-Host ""
  Write-Host "   GDID disabler"  -ForegroundColor Cyan
  Write-Host "   1   Status   -  show current state"
  Write-Host "   2   Disable  -  cut off the GDID pipeline"
  Write-Host "   3   Enable   -  revert everything"
  Write-Host "   4   Quit"
  Write-Host ""
  $choice = Read-Host "   Select 1-4"
  if ($choice -eq '4') { break }
  switch ($choice) {
    '1' { Invoke-Action 'status' }
    '2' { Invoke-Action 'disable' }
    '3' { Invoke-Action 'enable' }
    default { Write-Host "Pick 1, 2, 3, or 4." -ForegroundColor Yellow }
  }
  Write-Host ""
  Read-Host "Press Enter to return to the menu" | Out-Null
}
