#Requires -Version 5.1
<#
  ClusterVMStorageMigration
  -------------------------
  Moves VM storage in SCVMM with ONE storage migration per cluster host at a time, all hosts in parallel.
  Example with 3 hosts: 3 migrations run together (one on each host). As soon as a host finishes its VM,
  it starts the next VM that runs on that host - it does NOT wait for the other hosts.
  When everything is done it lists the storage path of every VM.

  Needs the VirtualMachineManager module (VMM console installed).
  Try -WhatIf and one pilot VM first.

  How the file is laid out:
    PART 1  small helper functions (each does one job)
    PART 2  Get-VMStoragePath      - shows where VMs live now
    PART 3  Move-ClusterVMStorage  - the main function (read the numbered steps)
#>

# =====================================================================================
# PART 1 - HELPERS
# =====================================================================================

$script:LogPath  = $null   # where the log file is written
$script:Results  = $null   # one result line per VM (Completed / Failed / Skipped)
$script:JobCount = 0       # used to give every migration job a unique variable name


# Write one line on screen and in the log file.
function Write-Log {
    param($VM, $State, $Message)

    $line = [pscustomobject]@{ Time = Get-Date; VM = $VM; State = $State; Message = $Message }
    $line | Export-Csv -Path $script:LogPath -Append -NoTypeInformation -WhatIf:$false -Confirm:$false

    $colour = switch ($State) {
        'DONE' { 'Green' }  'FAILED' { 'Red' }  'ERROR' { 'Red' }
        'SKIP' { 'Yellow' } 'WARN'   { 'Yellow' } 'STARTED' { 'Cyan' }
        default { 'Gray' }
    }
    Write-Host ("{0:HH:mm:ss} {1,-8} {2,-22} {3}" -f $line.Time, $State, $VM, $Message) -ForegroundColor $colour
}


# Remember the outcome for one VM (shown in the table at the end).
function Add-Result {
    param($VM, $HostName, $Path, $Status, $Minutes = $null, $Error = $null)

    $script:Results.Add([pscustomobject]@{
        VM = $VM; Host = $HostName; Path = $Path; Status = $Status; Minutes = $Minutes; Error = $Error
    })
}


# Turn the three ways of giving input (names+path / map / CSV) into one simple list of VMName + Path.
function Get-RequestList {
    param($ParameterSet, $VMName, $Path, $Map, $CsvPath)

    switch ($ParameterSet) {
        'ByName' {
            foreach ($name in $VMName) {
                $clean = "$name".Trim()                                    # remove spaces around the name
                if ($clean -eq '' -or $clean.StartsWith('#')) { continue } # ignore blank lines and #comments
                [pscustomobject]@{ VMName = $clean; Path = $Path }
            }
        }
        'ByMap'  { foreach ($item in $Map) { [pscustomobject]@{ VMName = $item.VMName; Path = $item.Path } } }
        'ByCsv'  { Import-Csv -Path $CsvPath | ForEach-Object { [pscustomobject]@{ VMName = $_.VMName; Path = $_.Path } } }
    }
}


# Return the list of disk locations a VM is using right now.
function Get-VMDiskPaths {
    param($VMId)

    $vm = Get-SCVirtualMachine -ID $VMId
    Get-SCVirtualDiskDrive -VM $vm | ForEach-Object {
        if ($_.VirtualHardDisk) { $_.VirtualHardDisk.Location } else { '(pass-through)' }
    }
}


# Is this host in maintenance mode right now? (asks VMM again each time, so it is always current)
function Test-HostInMaintenance {
    param($VMHost)

    $fresh = Get-SCVMHost -ID $VMHost.ID
    return [bool]($fresh.MaintenanceHost -or "$($fresh.OverallState)" -match 'Maintenance')
}


# Check one VM before we queue it. Returns the REASON text if it must be skipped, or $null if it is fine.
function Get-SkipReason {
    param($VM, $Path, $ClusterHostNames, [switch]$RequireRunning)

    if ($VM.VMHost.Name -notin $ClusterHostNames)                    { return "Runs on $($VM.VMHost.Name), which is not being used (excluded, in maintenance mode, or outside the cluster)" }
    if ($VM.Status -match 'Failed|Migrating|UnderCreation|Missing')  { return "VM status is '$($VM.Status)'" }
    if ($RequireRunning -and $VM.Status -ne 'Running')               { return "Not running (status '$($VM.Status)')" }

    $drives = @(Get-SCVirtualDiskDrive -VM $VM)
    if ($drives | Where-Object { -not $_.VirtualHardDisk })          { return 'Has a pass-through disk - cannot be moved live' }

    # Already on the destination? (every disk path starts with the destination path)
    $destination = $Path.TrimEnd('\')
    $disks = @($drives | ForEach-Object { $_.VirtualHardDisk })
    if (($disks | Where-Object { $_.Location -notlike "$destination\*" }).Count -eq 0) { return 'All disks are already on the destination path' }

    # Not a reason to skip, only a warning
    if ($disks | Where-Object { $_.IsShared -or $_.SharePath })      { Write-Log $VM.Name 'WARN' 'Shared VHDX - live storage migration is not supported for it' }
    if (@(Get-SCVMCheckpoint -VM $VM).Count -gt 0)                   { Write-Log $VM.Name 'WARN' 'Has checkpoints - consider merging them first' }

    return $null
}


# For ONE host: find the first VM in the remaining list that is running on that host right now.
# Returns $null if this host has no VM left to move.
function Get-NextVMForHost {
    param($Remaining, $VMHost)

    # Ask VMM which of the remaining VMs run on this host RIGHT NOW (they may have moved).
    $remainingNames = $Remaining | ForEach-Object { $_.VMName }
    $onThisHost = @{}
    Get-SCVirtualMachine -VMHost $VMHost |
        Where-Object { $_.Name -in $remainingNames } |
        ForEach-Object { $onThisHost[$_.Name] = $_ }

    # Walk the list in the order given and take the first match.
    foreach ($request in $Remaining) {
        $vm = $onThisHost[$request.VMName]
        if (-not $vm) { continue }                                                   # not on this host
        if ($vm.Status -match 'Failed|Migrating|UnderCreation|Missing') { continue } # not safe to move now

        return [pscustomobject]@{ Request = $request; VM = $vm; HostName = $VMHost.Name; Path = $request.Path }
    }
    return $null
}


# Start the storage migration of ONE VM (does not wait). Returns the VMM job, or $null if it could not start.
function Start-StorageMove {
    param($Item, [switch]$UseLAN)

    try {
        $script:JobCount++
        $jobVariableName = "storageMoveJob$($script:JobCount)"

        $moveParams = @{
            VM                      = $Item.VM
            VMHost                  = Get-SCVMHost -ComputerName $Item.HostName       # stay on the same host
            Path                    = $Item.Path
            RunAsynchronously       = $true                                           # return straight away
            UseDiffDiskOptimization = $true
            JobVariable             = $jobVariableName
            ErrorAction             = 'Stop'
        }
        if ($UseLAN) { $moveParams.UseLAN = $true }

        $null = Move-SCVirtualMachine @moveParams
        return (Get-Variable -Name $jobVariableName -ValueOnly)
    }
    catch {
        Write-Log $Item.VM.Name 'ERROR' $_.Exception.Message
        Add-Result $Item.VM.Name $Item.HostName $Item.Path 'Failed' -Error $_.Exception.Message
        return $null
    }
}


# Look at the running jobs once. Finished ones are recorded and removed from the list,
# which frees their host for the next VM. Returns $true if any migration failed in this check.
function Update-FinishedJobs {
    param($ActiveJobs)

    $anyFailed = $false

    foreach ($jobId in @($ActiveJobs.Keys)) {
        $job  = Get-SCJob -ID $jobId
        $item = $ActiveJobs[$jobId]

        if ($job.Status -in 'Completed', 'SucceedWithInfo') {
            $minutes = [math]::Round(($job.EndTime - $job.StartTime).TotalMinutes, 1)

            # Double-check: are all disks really under the destination now?
            $null = Read-SCVirtualMachine -VM (Get-SCVirtualMachine -ID $item.VM.ID) -ErrorAction SilentlyContinue
            $destination = $item.Path.TrimEnd('\')
            $wrongPlace  = @(Get-VMDiskPaths -VMId $item.VM.ID | Where-Object { $_ -notlike "$destination\*" })

            if ($wrongPlace.Count -eq 0) {
                Write-Log $item.VM.Name 'DONE' "$minutes min on $($item.HostName) - all disks are on the destination"
                Add-Result $item.VM.Name $item.HostName $item.Path 'Completed' $minutes
            } else {
                Write-Log $item.VM.Name 'WARN' "Job finished in $minutes min but these disks are not on the destination: $($wrongPlace -join '; ')"
                Add-Result $item.VM.Name $item.HostName $item.Path 'CheckPaths' $minutes 'Some disks not on destination'
            }
            $ActiveJobs.Remove($jobId)
        }
        elseif ($job.Status -in 'Failed', 'Canceled', 'Stopped') {
            $reason = "$($job.ErrorInfo.DisplayableErrorCode) $($job.ErrorInfo.Problem) $($job.ErrorInfo.RecommendedAction)".Trim()
            Write-Log $item.VM.Name 'FAILED' $reason
            Add-Result $item.VM.Name $item.HostName $item.Path 'Failed' -Error $reason
            $anyFailed = $true
            $ActiveJobs.Remove($jobId)
        }
        # any other status = still running, check again next round
    }
    return $anyFailed
}


# =====================================================================================
# PART 2 - SHOW WHERE VMs LIVE
# =====================================================================================

function Get-VMStoragePath {
<#
.SYNOPSIS
  Lists the host, config path and disk paths of the given VMs.
.EXAMPLE
  Get-VMStoragePath -VMName 'APP01','APP02' | Format-Table -AutoSize
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$VMName)

    foreach ($name in $VMName) {
        $found = @(Get-SCVirtualMachine -Name $name)

        if ($found.Count -eq 0) {
            [pscustomobject]@{ VMName = $name; Host = $null; State = 'NotFound'; ConfigPath = $null; DiskPaths = $null }
            continue
        }
        foreach ($vm in $found) {
            $null = Read-SCVirtualMachine -VM $vm -ErrorAction SilentlyContinue   # refresh VMM's view first
            $vm = Get-SCVirtualMachine -ID $vm.ID
            [pscustomobject]@{
                VMName     = $vm.Name
                Host       = $vm.VMHost.Name
                State      = $vm.Status
                ConfigPath = $vm.Location
                DiskPaths  = (Get-VMDiskPaths -VMId $vm.ID) -join '; '
            }
        }
    }
}


# =====================================================================================
# PART 3 - THE MAIN FUNCTION
# =====================================================================================

function Move-ClusterVMStorage {
<#
.SYNOPSIS
  Runs one storage migration per cluster host at the same time, then lists every VM's storage path.

.DESCRIPTION
  Steps the function follows (they match the numbered comments in the code):
    1. Get the hosts of the cluster.
    2. Build the list of VMs + destination paths.
    3. Check every VM and drop the ones that cannot be moved.
    4. Loop: collect finished jobs -> give every idle host the next VM that runs on it -> wait a bit.
    5. Show results and the final storage path of every VM.

  Each host never runs more than one migration at a time. A host starts its next VM as soon as its
  own migration is finished. A host with no VMs left in your list simply stays idle - the script does
  not move VMs between hosts.

.PARAMETER ClusterName   Host cluster name as shown in VMM (Fabric > Servers).
.PARAMETER VMMServer     Name of your VMM management server.
.PARAMETER VMName        VM names (array, e.g. from Get-Content). Use together with -Path.
.PARAMETER Path          One destination path for all VMs in -VMName.
.PARAMETER Map           Array of @{VMName='x'; Path='y'} for a different path per VM.
.PARAMETER CsvPath       CSV file with VMName,Path columns.
.PARAMETER ExcludeHost   Cluster nodes to leave out (e.g. a host in maintenance).
.PARAMETER RequireRunning  Skip VMs that are powered off.
.PARAMETER StopOnFailure   After a failure, start no new VMs (running ones finish).
.PARAMETER UseLAN        Adds -UseLAN to the move (as seen in the script generated by the VMM console).

.EXAMPLE
  $vms = Get-Content 'C:\Temp\vms.txt'
  Move-ClusterVMStorage -VMMServer vmm01.contoso.local -ClusterName HV-CLUSTER01 -VMName $vms -Path 'C:\ClusterStorage\Volume1\VMs' -WhatIf
.EXAMPLE
  Move-ClusterVMStorage -VMMServer vmm01.contoso.local -ClusterName HV-CLUSTER01 -CsvPath .\vm-moves.csv -UseLAN -RequireRunning
#>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'ByName')]
    param(
        [Parameter(Mandatory)] [string] $ClusterName,

        [Parameter(Mandatory, ParameterSetName = 'ByName')] [string[]] $VMName,
        [Parameter(Mandatory, ParameterSetName = 'ByName')] [string]   $Path,
        [Parameter(Mandatory, ParameterSetName = 'ByMap')]  [object[]] $Map,
        [Parameter(Mandatory, ParameterSetName = 'ByCsv')]  [string]   $CsvPath,

        [Parameter(Mandatory)] [string] $VMMServer,
        [string[]] $ExcludeHost = @(),
        [switch]   $UseLAN,
        [switch]   $RequireRunning,
        [switch]   $StopOnFailure,
        [ValidateRange(10, 600)] [int] $PollSeconds = 30,
        [string]   $LogFile    = (Join-Path $PWD ("ClusterStorageMigration_{0:yyyyMMdd_HHmmss}.csv" -f (Get-Date))),
        [string]   $ReportFile = (Join-Path $PWD ("ClusterStoragePaths_{0:yyyyMMdd_HHmmss}.csv" -f (Get-Date)))
    )

    Import-Module VirtualMachineManager -ErrorAction Stop
    $null = Get-SCVMMServer -ComputerName $VMMServer -ErrorAction Stop

    $script:LogPath  = $LogFile
    $script:Results  = New-Object System.Collections.Generic.List[object]
    $script:JobCount = 0

    # ---- 1. Hosts of the cluster ----
    $cluster = Get-SCVMHostCluster -Name $ClusterName -ErrorAction Stop
    $clusterNodes = @($cluster.Nodes | Where-Object {
        $_.Name -notin $ExcludeHost -and $_.Name.Split('.')[0] -notin $ExcludeHost
    })

    # Leave out any host that is in maintenance mode - only the remaining hosts are used
    $hosts = @()
    foreach ($node in $clusterNodes) {
        if (Test-HostInMaintenance -VMHost $node) {
            Write-Log $node.Name 'SKIP' 'Host is in maintenance mode - not used'
            continue
        }
        $hosts += $node
    }
    if ($hosts.Count -eq 0) { throw "No usable hosts in cluster '$ClusterName' (all excluded or in maintenance mode)." }

    $hostNames = $hosts | ForEach-Object { $_.Name }
    Write-Log '-' 'INFO' ("Cluster {0}: {1} host(s), so up to {1} migrations at the same time (one per host): {2}" -f $ClusterName, $hosts.Count, ($hostNames -join ', '))

    # ---- 2. VM list ----
    $requests = Get-RequestList -ParameterSet $PSCmdlet.ParameterSetName -VMName $VMName -Path $Path -Map $Map -CsvPath $CsvPath

    # ---- 3. Check every VM first; keep only the ones that can be moved ----
    $remaining   = New-Object System.Collections.Generic.List[object]
    $alreadySeen = @{}

    foreach ($request in $requests) {
        if ([string]::IsNullOrWhiteSpace($request.VMName) -or [string]::IsNullOrWhiteSpace($request.Path)) {
            Write-Log $request.VMName 'SKIP' 'VMName or Path is empty'; continue
        }
        if ($alreadySeen.ContainsKey($request.VMName)) {
            Write-Log $request.VMName 'SKIP' 'Listed more than once'; continue
        }
        $alreadySeen[$request.VMName] = $true

        $foundVMs = @(Get-SCVirtualMachine -Name $request.VMName)
        if ($foundVMs.Count -ne 1) {
            Write-Log $request.VMName 'SKIP' "Found $($foundVMs.Count) VMs with this name"
            Add-Result $request.VMName $null $request.Path 'Skipped' -Error 'Not found or name not unique'
            continue
        }

        $reason = Get-SkipReason -VM $foundVMs[0] -Path $request.Path -ClusterHostNames $hostNames -RequireRunning:$RequireRunning
        if ($reason) {
            Write-Log $foundVMs[0].Name 'SKIP' $reason
            Add-Result $foundVMs[0].Name $foundVMs[0].VMHost.Name $request.Path 'Skipped' -Error $reason
            continue
        }
        $remaining.Add($request)
    }
    Write-Log '-' 'INFO' ("{0} VM(s) will be migrated, one at a time per host" -f $remaining.Count)

    # ---- 4. Main loop: keep every host busy with exactly one migration ----
    $activeJobs   = @{}      # job id -> item (VM, host, path)
    $stopStarting = $false
    $maintenanceLogged = @{} # so a host that enters maintenance is only reported once

    while (($remaining.Count -gt 0 -and -not $stopStarting) -or $activeJobs.Count -gt 0) {

        # 4a. Collect jobs that have finished (this frees their hosts)
        if ($activeJobs.Count -gt 0) {
            $failed = Update-FinishedJobs -ActiveJobs $activeJobs
            if ($failed -and $StopOnFailure -and -not $stopStarting) {
                $stopStarting = $true
                Write-Log '-' 'WARN' "A migration failed and -StopOnFailure is set: no new VMs will be started. $($remaining.Count) VM(s) not started."
            }
        }

        # 4b. Give every idle host its next VM
        $handledThisPass = 0
        if (-not $stopStarting) {
            foreach ($vmHost in $hosts) {
                if ($remaining.Count -eq 0) { break }

                $hostIsBusy = @($activeJobs.Values | Where-Object { $_.HostName -eq $vmHost.Name }).Count -gt 0
                if ($hostIsBusy) { continue }                       # only ONE migration per host

                # A host may have been put into maintenance mode while the script was running
                if (Test-HostInMaintenance -VMHost $vmHost) {
                    if (-not $maintenanceLogged.ContainsKey($vmHost.Name)) {
                        Write-Log $vmHost.Name 'WARN' 'Host is now in maintenance mode - no new VMs will be started on it'
                        $maintenanceLogged[$vmHost.Name] = $true
                    }
                    continue
                }

                $next = Get-NextVMForHost -Remaining $remaining -VMHost $vmHost
                if (-not $next) { continue }                        # no VM left on this host

                # Take it off the list so no other host picks it up
                $null = $remaining.Remove($next.Request)
                $handledThisPass++

                if (-not $PSCmdlet.ShouldProcess($next.VM.Name, "Migrate storage to '$($next.Path)' (host $($next.HostName))")) {
                    Write-Log $next.VM.Name 'WHATIF' "Would move to $($next.Path) on host $($next.HostName)"
                    continue
                }

                $job = Start-StorageMove -Item $next -UseLAN:$UseLAN
                if ($job) {
                    $activeJobs[$job.ID] = $next
                    Write-Log $next.VM.Name 'STARTED' ("host {0} -> {1}  (VMs left in queue: {2})" -f $next.HostName, $next.Path, $remaining.Count)
                }
                elseif ($StopOnFailure) {
                    $stopStarting = $true
                    Write-Log '-' 'WARN' "A migration could not start and -StopOnFailure is set: no new VMs will be started."
                    break
                }
            }
        }

        # 4c. Nothing running, nothing started, VMs still left: they are not on any cluster host - give up on them
        if ($activeJobs.Count -eq 0 -and $handledThisPass -eq 0 -and $remaining.Count -gt 0) {
            $why = 'Not on a usable host (not found, busy/failed, or its host is in maintenance mode) when its turn came'
            if ($stopStarting) { $why = 'Not started: an earlier migration failed and -StopOnFailure is set' }
            foreach ($request in $remaining) {
                Write-Log $request.VMName 'SKIP' $why
                Add-Result $request.VMName $null $request.Path 'Skipped' -Error $why
            }
            break
        }

        # 4d. Wait a little, then check again
        if ($activeJobs.Count -gt 0) {
            $running = ($activeJobs.Values | ForEach-Object { "{0} ({1})" -f $_.VM.Name, $_.HostName.Split('.')[0] }) -join ', '
            Write-Progress -Activity 'Storage migration' -Status "Running: $running | In queue: $($remaining.Count)"
            Start-Sleep -Seconds $PollSeconds
        }
    }
    Write-Progress -Activity 'Storage migration' -Completed

    # ---- 5. Results and final storage paths ----
    $count = { param($status) @($script:Results | Where-Object Status -eq $status).Count }
    Write-Log '-' 'INFO' ("Finished. Completed={0} Failed={1} Skipped={2} CheckPaths={3}. For failures use Repair-SCVirtualMachine (-Retry / -Undo / -Dismiss), then Read-SCVirtualMachine." -f `
        (& $count 'Completed'), (& $count 'Failed'), (& $count 'Skipped'), (& $count 'CheckPaths'))

    Write-Host "`n=== Migration results ===" -ForegroundColor Cyan
    $script:Results | Format-Table VM, Host, Status, Minutes, Error -AutoSize | Out-Host

    if (-not $WhatIfPreference) {
        Write-Host '=== Current storage paths ===' -ForegroundColor Cyan
        $allNames = $requests | ForEach-Object { $_.VMName } | Where-Object { $_ } | Select-Object -Unique
        $paths = Get-VMStoragePath -VMName $allNames
        $paths | Format-Table VMName, Host, State, ConfigPath, DiskPaths -AutoSize -Wrap | Out-Host
        $paths | Export-Csv -Path $ReportFile -NoTypeInformation
        Write-Log '-' 'INFO' "Storage path report saved to $ReportFile"
    }

    $script:Results
}

Export-ModuleMember -Function Move-ClusterVMStorage, Get-VMStoragePath
