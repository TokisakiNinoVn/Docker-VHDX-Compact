[CmdletBinding()]
param(
    # Only prune Docker objects when explicitly requested.
    [switch]$Prune,

    # With -Prune: also remove ALL unused images and ALL build cache
    # (docker system prune -a, docker builder prune -a). Volumes are kept.
    [switch]$PruneAll,

    # Emit machine-readable progress lines (used by DockerCompact-UI.ps1):
    #   ##STEP|<id>|<running|done|skipped|warn|failed>|<message>
    #   ##PCT|<id>|<0-100>
    [switch]$ProgressMarkers,

    # Do not start Docker Desktop afterwards if it was not running before.
    [switch]$KeepDockerStopped,

    # Docker data disk. Default: %LOCALAPPDATA%\Docker\wsl\disk\docker_data.vhdx
    [string]$VhdxPath
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "DockerCompact-Common.ps1")

if ($VhdxPath) { $script:DcVhdxPath = $VhdxPath }

$vhd = $script:DcVhdxPath
$dockerExe = $null

$restartDocker = $false
$dockerWasRunning = $false
$compactSucceeded = $false
$script:currentStep = $null
$script:stepIndex = @{}
for ($i = 0; $i -lt $script:DcSteps.Count; $i++) {
    $script:stepIndex[$script:DcSteps[$i].Id] = $i + 1
}


function Write-Step {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)]
        [ValidateSet("running", "done", "skipped", "warn", "failed")]
        [string]$State,
        [string]$Message = ""
    )

    if ($State -eq "running") { $script:currentStep = $Id }
    elseif ($script:currentStep -eq $Id) { $script:currentStep = $null }

    $title = ($script:DcSteps | Where-Object Id -eq $Id).Title
    $n = $script:stepIndex[$Id]
    $total = $script:DcSteps.Count
    $text = if ($Message) { $Message } else { $title }

    $color = switch ($State) {
        "running" { "Cyan" }
        "done"    { "Green" }
        "skipped" { "DarkGray" }
        "warn"    { "Yellow" }
        "failed"  { "Red" }
    }

    Write-Host ("[{0}/{1}] {2,-8} {3}" -f $n, $total, $State.ToUpper(), $text) -ForegroundColor $color

    if ($ProgressMarkers) {
        $clean = ($Message -replace "[\r\n|]+", " ").Trim()
        Write-Host "##STEP|$Id|$State|$clean"
    }
}


function Write-Percent {
    param([string]$Id, [int]$Percent)

    if ($ProgressMarkers) {
        Write-Host "##PCT|$Id|$Percent"
    }
}


function Invoke-DiskPart {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Commands,

        # Step id that receives "NN percent completed" updates.
        [string]$PercentStep,

        [switch]$AllowFailure
    )

    $scriptFile = New-TemporaryFile

    try {
        $Commands | Set-Content -LiteralPath $scriptFile -Encoding ASCII

        $output = New-Object System.Collections.Generic.List[string]

        # Stream output line by line so progress is visible live.
        & diskpart.exe /s $scriptFile 2>&1 | ForEach-Object {
            $line = "$_"
            if ([string]::IsNullOrWhiteSpace($line)) { return }

            $output.Add($line)

            if ($PercentStep -and $line -match "(\d{1,3})\s+percent") {
                Write-Percent -Id $PercentStep -Percent ([int]$Matches[1])
            }
            else {
                Write-Host "    $line" -ForegroundColor DarkGray
            }
        }

        $exitCode = $LASTEXITCODE

        if ($exitCode -ne 0 -and -not $AllowFailure) {
            throw "DiskPart exited with code $exitCode. Output: $(($output | Select-Object -Last 3) -join ' / ')"
        }

        return ,$output.ToArray()
    }
    finally {
        Remove-Item -LiteralPath $scriptFile -Force -ErrorAction SilentlyContinue
    }
}


function Invoke-DetachVhdx {
    # Returns "detached", "not-attached", or throws.
    $output = Invoke-DiskPart -AllowFailure -Commands @(
        "select vdisk file=`"$vhd`"",
        "detach vdisk",
        "exit"
    )

    $text = $output -join "`n"

    if ($text -match "(?i)successfully detached the virtual disk file") {
        return "detached"
    }

    if ($text -match "(?i)already detached|is not attached|not attached") {
        return "not-attached"
    }

    throw "Could not confirm that the VHDX was detached. Stopping for safety."
}

function Wait-FileUnlocked {
    param([string]$Path, [int]$TimeoutSeconds = 60)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        if (Test-FileUnlocked -Path $Path) { return $true }
        Start-Sleep -Seconds 2
    }

    return (Test-FileUnlocked -Path $Path)
}


# Docker Desktop mounts docker_data.vhdx here inside the docker-desktop
# WSL distro. The mount has no "discard" option, so space freed inside
# (deleted images, build cache...) is not released to the VHDX until
# fstrim runs. Without it, "compact vdisk" has nothing to reclaim.
$script:DataMount = $script:DcDataMount

# Time limits for Docker / WSL calls. A full drive (the VHDX cannot grow)
# or a stuck WSL service makes them hang instead of failing.
$script:QuickTimeout = 30        # docker info / system df, wsl df
$script:LongTimeout  = 15 * 60   # prune, fstrim
$script:DockerStuck  = $false    # set when Docker/WSL stopped answering

function Write-CmdOutput {
    # Prints captured command output the way the engine always has.
    param($Lines)
    $Lines | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
}

function Invoke-DockerFsTrim {
    # Returns trimmed bytes (or 0 when the output could not be parsed); throws on failure.
    $r = Invoke-Native -File "wsl.exe" -Arguments "-d docker-desktop -u root -e /sbin/fstrim -v $script:DataMount" `
        -TimeoutSeconds $script:LongTimeout -ProgressStep trim -Label "fstrim"
    if ($r.TimedOut) {
        $script:DockerStuck = $true
        throw "fstrim did not finish in $([int]($script:LongTimeout / 60)) minutes"
    }
    $out = $r.Output
    $code = $r.ExitCode
    Write-CmdOutput $out

    if ($code -ne 0) {
        throw "fstrim failed (exit code $code): $(($out | Select-Object -Last 1))"
    }

    $text = $out -join " "
    if ($text -match '\((\d+) bytes\) trimmed') { return [int64]$Matches[1] }
    return [int64]0
}


function Get-DockerDesktopProcesses {
    # Docker Desktop plus all its helpers (com.docker.backend, .build,
    # .dev-envs, .extensions, vpnkit...), any of which can keep WSL busy.
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "Docker Desktop*" -or $_.Name -like "com.docker.*" -or $_.Name -like "vpnkit*"
    }
}

function Invoke-Wsl {
    param([string]$Arguments, [int]$TimeoutSeconds, [string]$StepId = "wsl-shutdown")
    Invoke-Native -File "wsl.exe" -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds `
        -ProgressStep $StepId -Label "wsl $Arguments"
}

function Invoke-Docker {
    # docker.exe with a time limit; prints its output. Marks Docker as
    # stuck when it does not answer in time.
    param([string]$Arguments, [int]$TimeoutSeconds, [string]$StepId)
    $r = Invoke-Native -File "docker.exe" -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds `
        -ProgressStep $StepId -Label "docker $Arguments"
    if ($r.TimedOut) { $script:DockerStuck = $true }
    else { Write-CmdOutput $r.Output }
    return $r
}

function Stop-WslForcibly {
    # Last resort when "wsl --shutdown" hangs: end WSL's own processes and
    # the service that runs the WSL 2 virtual machine. Windows starts the
    # service again the next time WSL is used.
    Get-Process -Name "wsl", "wslhost", "wslrelay" -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue

    $svc = Get-CimInstance Win32_Service -Filter "Name='WslService'" -ErrorAction SilentlyContinue
    if ($svc -and $svc.ProcessId -gt 0) {
        # WslService (Store WSL) has its own process, wslservice.exe.
        Stop-Process -Id $svc.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "    Stopped WslService (pid $($svc.ProcessId))" -ForegroundColor DarkGray
    }
    $lxss = Get-Service -Name "LxssManager" -ErrorAction SilentlyContinue
    if ($lxss -and $lxss.Status -ne "Stopped") {
        # Inbox WSL: ask the service to stop without blocking on it.
        & sc.exe stop LxssManager *> $null
        Write-Host "    Asked LxssManager to stop" -ForegroundColor DarkGray
    }
    Start-Sleep -Seconds 5
}


try {
    # 1. Preflight.
    Write-Step preflight running
    try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

    if (-not (Test-IsAdministrator)) {
        throw "Please run PowerShell as Administrator."
    }

    if (-not (Test-Path -LiteralPath $vhd -PathType Leaf)) {
        throw "Docker VHDX not found: $vhd"
    }

    $dockerExe = Find-DockerDesktopExe
    if (-not $dockerExe) {
        throw "Docker Desktop executable not found (checked %LOCALAPPDATA%\Programs\DockerDesktop and %ProgramFiles%\Docker\Docker)."
    }

    $dockerWasRunning = [bool](Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue)
    $snap = Get-DiskSnapshot
    $script:BeforeSnap = $snap
    $usedText = ""
    $drive = $vhd.Substring(0, 2)

    # A full drive is the usual reason Docker and WSL freeze: the VHDX
    # cannot grow, so the Linux side blocks on every write.
    if ($null -ne $snap.CFreeGiB -and $snap.CFreeGiB -lt 2) {
        Write-Host ("HINT: {0} has only {1:N2} GB free. When the drive that holds the VHDX is full, Docker and WSL can freeze, so prune and fstrim may be skipped. Compaction itself needs no free space." -f $drive, $snap.CFreeGiB) -ForegroundColor Yellow
    }

    if ($dockerWasRunning) {
        Write-Step preflight running "Measuring the data inside the VHDX..."
        $usedBytes = Get-DockerDiskUsedBytes -TimeoutSeconds $script:QuickTimeout
        if ($usedBytes -is [string]) {
            $script:DockerStuck = $true
            Write-Host "HINT: WSL did not answer in $($script:QuickTimeout) s; Docker/WSL look frozen. Prune and fstrim will be skipped." -ForegroundColor Yellow
        }
        elseif ($null -ne $usedBytes) {
            $usedGiB = [math]::Round($usedBytes / 1GB, 2)
            $maxGain = [math]::Max(0, [math]::Round($snap.VhdxOnDiskGiB - $usedGiB, 2))
            $usedText = ", data used inside {0} GiB (at most ~{1} GiB reclaimable)" -f $usedGiB, $maxGain
        }

        if (-not $script:DockerStuck) {
            $r = Invoke-Docker -Arguments "system df" -TimeoutSeconds $script:QuickTimeout -StepId preflight
            if ($r.TimedOut) {
                Write-Host "HINT: docker system df did not answer in $($script:QuickTimeout) s; Docker looks frozen. Prune and fstrim will be skipped." -ForegroundColor Yellow
            }
        }
    }

    Write-Step preflight done ("VHDX {0} GiB (on disk {1} GiB), {4} free {2} GiB{3}" -f `
        $snap.VhdxFileSizeGiB, $snap.VhdxOnDiskGiB, $snap.CFreeGiB, $usedText, $drive)

    # 2. Optional cleanup. Never prune unless -Prune was explicitly supplied.
    if ($Prune -and $script:DockerStuck) {
        Write-Step prune warn "Docker is not responding, so prune was skipped"
    }
    elseif ($Prune) {
        Write-Step prune running "Checking Docker Engine..."

        $r = Invoke-Native -File "docker.exe" -Arguments "info" -TimeoutSeconds $script:QuickTimeout -ProgressStep prune -Label "docker info"
        if ($r.TimedOut) { $script:DockerStuck = $true }

        $pruneFlags = if ($PruneAll) { "-a -f" } else { "-f" }
        $pruneNote = $null
        if ($r.TimedOut -or $r.ExitCode -ne 0) {
            $pruneNote = "Docker Engine is not responding, so prune was skipped"
        }
        else {
            foreach ($what in "system", "builder") {
                Write-Step prune running "docker $what prune $pruneFlags"
                $r = Invoke-Docker -Arguments "$what prune $pruneFlags" -TimeoutSeconds $script:LongTimeout -StepId prune
                if ($r.TimedOut) { $pruneNote = "docker $what prune did not finish in $([int]($script:LongTimeout / 60)) minutes"; break }
                if ($r.ExitCode -ne 0) { $pruneNote = "docker $what prune failed (exit code $($r.ExitCode))"; break }
            }
        }

        # Prune only frees more space; compaction is still worth running.
        if ($pruneNote) { Write-Step prune warn "$pruneNote - continuing with compaction" }
        else { Write-Step prune done }
    }
    else {
        Write-Step prune skipped "Prune not requested"
    }

    # 3. Release free blocks inside the ext4 filesystem to the VHDX.
    if ($dockerWasRunning -and $script:DockerStuck) {
        Write-Step trim warn "Docker/WSL is not responding, so fstrim was skipped - compaction may reclaim little space"
    }
    elseif ($dockerWasRunning) {
        Write-Step trim running "fstrim $script:DataMount (can take a few minutes)..."
        try {
            $trimmed = Invoke-DockerFsTrim
            Write-Step trim done ("{0} GiB of free space released to the VHDX" -f [math]::Round($trimmed / 1GB, 2))
        }
        catch {
            Write-Step trim warn "$($_.Exception.Message) - compaction may reclaim little space"
        }
    }
    else {
        Write-Step trim warn "Docker Desktop is not running, so fstrim cannot run - compaction may reclaim little space"
    }

    # 4. Close Docker Desktop gracefully first.
    Write-Step stop-docker running
    $restartDocker = $dockerWasRunning -or -not $KeepDockerStopped

    if (Get-DockerDesktopProcesses) {
        Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue |
            ForEach-Object { [void]$_.CloseMainWindow() }

        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue) -and
               (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
        }

        # Force-close anything that did not exit, including the backend
        # processes that can keep the VHDX open.
        Get-DockerDesktopProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Write-Step stop-docker done
    }
    else {
        Write-Step stop-docker done "Docker Desktop was not running"
    }

    # 4. Shut down WSL. "wsl --shutdown" can hang when the WSL service is
    # stuck, so it gets a time limit and a forced fallback.
    Write-Step wsl-shutdown running
    $forced = $false
    $r = Invoke-Wsl -Arguments "--shutdown" -TimeoutSeconds 90
    if ($r.TimedOut) {
        Write-Step wsl-shutdown running "wsl --shutdown did not finish in 90 s; stopping WSL forcibly..."
        Write-Host "    wsl --shutdown hung for 90 s; force-stopping WSL" -ForegroundColor Yellow
        Get-DockerDesktopProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
        Stop-WslForcibly
        $forced = $true
        $r = Invoke-Wsl -Arguments "--shutdown" -TimeoutSeconds 60
        if ($r.TimedOut) {
            throw "WSL did not shut down, even after force-stopping its service. Restart Windows, then run the compaction again."
        }
    }
    if ($r.ExitCode -ne 0) {
        throw "wsl --shutdown failed (exit code $($r.ExitCode)): $($r.Output -join ' '). Compaction cancelled."
    }
    Start-Sleep -Seconds 5
    if ($forced) { Write-Step wsl-shutdown done "WSL was force-stopped after wsl --shutdown hung" }
    else { Write-Step wsl-shutdown done }

    # 5. Make sure nothing holds the VHDX (previous failures were sharing
    # violations). Detach a stale DiskPart attachment if needed.
    Write-Step release running "Waiting for the VHDX to be released..."

    if (-not (Wait-FileUnlocked -Path $vhd -TimeoutSeconds 30)) {
        Write-Step release running "VHDX still locked; detaching stale attachment..."
        [void](Invoke-DetachVhdx)

        if (-not (Wait-FileUnlocked -Path $vhd -TimeoutSeconds 30)) {
            throw "The VHDX is still in use by another process. Close anything using WSL/Docker and retry."
        }
    }
    Write-Step release done "VHDX is not in use"

    # 6. Attach the VHDX read-only.
    Write-Step attach running
    $attachOutput = Invoke-DiskPart -Commands @(
        "select vdisk file=`"$vhd`"",
        "attach vdisk readonly",
        "exit"
    )
    if (($attachOutput -join "`n") -notmatch "(?i)successfully attached the virtual disk file") {
        throw "DiskPart did not confirm attachment. Compact was not attempted."
    }
    Write-Step attach done

    # 7. Compact the VHDX.
    Write-Step compact running "Compacting (this can take several minutes)..."
    Write-Percent -Id compact -Percent 0
    $compactOutput = Invoke-DiskPart -PercentStep compact -Commands @(
        "select vdisk file=`"$vhd`"",
        "compact vdisk",
        "exit"
    )
    if (($compactOutput -join "`n") -notmatch "(?i)successfully compacted the virtual disk file") {
        throw "DiskPart did not confirm successful compaction."
    }
    Write-Percent -Id compact -Percent 100
    Write-Step compact done

    # 8. Detach the VHDX before Docker starts again.
    Write-Step detach running
    $detachOutput = Invoke-DiskPart -Commands @(
        "select vdisk file=`"$vhd`"",
        "detach vdisk",
        "exit"
    )
    if (($detachOutput -join "`n") -notmatch "(?i)successfully detached the virtual disk file") {
        throw "Compaction may have succeeded, but VHDX detach was not confirmed."
    }
    Write-Step detach done

    $compactSucceeded = $true
}
catch {
    $message = $_.Exception.Message
    if ($script:currentStep) {
        Write-Step $script:currentStep failed $message
    }
    Write-Host "ERROR: $message" -ForegroundColor Red
}
finally {
    # On failure, try to detach the VHDX before restarting Docker.
    # Never delete, reset, unregister, or reformat the VHDX.
    if ($restartDocker -and -not $compactSucceeded) {
        try {
            Write-Host "Attempting VHDX cleanup after failure..."
            $r = Invoke-DetachVhdx
            Write-Host "VHDX cleanup: $r"
        }
        catch {
            Write-Warning ("Could not confirm VHDX detach. Check DiskPart output " +
                "before retrying. $($_.Exception.Message)")
        }
    }

    # Restart Docker if we stopped it (or always, unless -KeepDockerStopped).
    if ($restartDocker -and $dockerExe) {
        try {
            Write-Step start-docker running
            Start-Process -FilePath $dockerExe
            Write-Step start-docker done "Docker Desktop launched"
        }
        catch {
            Write-Step start-docker warn "Could not start Docker Desktop: $($_.Exception.Message)"
        }
    }
    else {
        Write-Step start-docker skipped "Docker Desktop left stopped"
    }
}

if (-not $compactSucceeded) {
    Write-Host "Docker VHDX compaction did not complete successfully." -ForegroundColor Red
    exit 1
}

$snap = Get-DiskSnapshot
$gain = Get-Delta $snap.VhdxOnDiskGiB $script:BeforeSnap.VhdxOnDiskGiB
Write-Host ""
Write-Host ("Docker VHDX compacted and detached successfully. VHDX now {0} GiB (on disk {1} GiB), reclaimed {2} GiB, {4} free {3} GiB." -f `
    $snap.VhdxFileSizeGiB, $snap.VhdxOnDiskGiB, $gain, $snap.CFreeGiB, $vhd.Substring(0, 2)) -ForegroundColor Green

if ($null -ne $gain -and $gain -lt 0.5) {
    Write-Host ("HINT: Little space was reclaimed. The VHDX can only shrink down to the data Docker still keeps. " +
        "Free more first, e.g. 'docker builder prune -a', 'docker image prune -a', 'docker volume prune', " +
        "then run the compaction again with Docker Desktop running so fstrim can release the space.") -ForegroundColor Yellow
}
exit 0
