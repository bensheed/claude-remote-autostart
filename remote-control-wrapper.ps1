param(
    # The CLI prefix passed as --remote-control-session-name-prefix. The CLI
    # appends its own unique suffix per launch so the full session name is
    # collision-free, even when an interactive `/remote-control` session
    # from the same machine is already registered under "<hostname>".
    [string]$SessionNamePrefix       = "$env:COMPUTERNAME-auto",
    [string]$PermissionMode          = 'auto',
    [int]$GraceSeconds               = 60,
    [int]$StallSeconds               = 120,
    [int]$BaseCooldownSeconds        = 30,
    [int]$MaxCooldownSeconds         = 900,
    # The CLI bridge register call frequently returns healthy-looking status
    # (TCP:443 established) within seconds but dies before doing any useful
    # work. A multi-minute floor on "healthy" prevents the wrapper from
    # resetting its quickExitCount too early and drifting into a crash-loop.
    [int]$HealthyLifetimeSeconds     = 300,
    # Optional belt-and-suspenders recycle for a ghost that the primary
    # detector (below) somehow misses: recycle a session once it has lived
    # this long AND has been idle (see IdleRecycleSeconds) — never while a
    # conversation is in flight, so an active mobile/web session is not
    # killed out from under you. Disabled by default (0) because the offset-
    # based reuse detector is the real defense; enable it only if you want a
    # hard ceiling on session age.
    [int]$MaxSessionLifetimeSeconds  = 0,
    # A session is considered idle (and therefore safe to recycle) when no
    # bridge transcript has been written for this many seconds.
    [int]$IdleRecycleSeconds         = 600,
    # When detecting a mid-session environment *reuse* (the signature of a
    # ghost re-registration), ignore reuse markers within this many seconds
    # of launch — they belong to the initial registration, not a reconnect.
    [int]$GhostReuseGraceSeconds     = 60,
    [int]$MaxConsecutiveFailures     = 8,
    # Hard per-hour ceiling on launches, enforced across wrapper restarts
    # via a persisted history file. Independent of the exponential backoff
    # so that a bug or a Task-Scheduler-driven restart can't bypass it.
    [int]$MaxLaunchesPerHour         = 20,
    # After MaxConsecutiveFailures, stay idle for this long before each new
    # launch attempt, even if the wrapper process itself was restarted (by
    # Task Scheduler or manually). The wrapper keeps retrying at this pace
    # until a session becomes healthy again.
    [int]$GiveupCooldownSeconds      = 1800,
    # Full path to claude.exe. Leave empty to auto-detect.
    [string]$ClaudeExe               = ''
)

$ErrorActionPreference = 'Continue'

$configDir       = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
$credentialsFile = Join-Path $configDir '.credentials.json'

$logDir     = Join-Path $env:USERPROFILE '.claude\remote-control-logs'
$null       = New-Item -ItemType Directory -Force -Path $logDir
$wrapperLog = Join-Path $logDir 'wrapper.log'
$outputLog  = Join-Path $logDir 'output.log'
$errorLog   = Join-Path $logDir 'output.err'
$debugLog   = Join-Path $logDir 'debug.log'

# Track the PID of the child we launched so the next wrapper iteration
# (or a Task-Scheduler-triggered restart after the wrapper itself died)
# can reap it without touching unrelated `/remote-control` sessions the
# user may have started interactively from the same machine.
$pidFile = Join-Path $logDir 'child.pid'

# The bridge pointer records the last environment and session, so a relaunch
# resumes them. Without it the server refuses a relaunch ("This folder is
# already served by ...") until the old registration expires, so keep it
# except after a ghost: an environment that keeps polling 200 but is invisible
# on claude.ai must not be resumed (see $freshEnvironment). Derived
# from the working dir ($env:USERPROFILE) the same way the CLI encodes project
# dirs: replace ':' and '\' with '-'.
$bridgePointer = Join-Path $env:USERPROFILE (".claude\projects\" + ($env:USERPROFILE -replace '[:\\]','-') + "\bridge-pointer.json")

# Persistent state so launch-rate and giveup decisions survive a wrapper
# crash or a Task-Scheduler-driven restart. Without this, each new
# wrapper instance starts with a clean `quickExitCount` and can resume
# hammering the Anthropic bridge API right after the previous wrapper
# exhausted its budget — which is how we tripped server-side rate
# limiting earlier today.
$stateFile = Join-Path $logDir 'state.json'

function Read-State {
    if (-not (Test-Path $stateFile)) { return @{ lastGiveupAt = $null; launches = @() } }
    try {
        $raw = Get-Content $stateFile -Raw -ErrorAction Stop
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        return @{
            lastGiveupAt = $obj.lastGiveupAt
            launches     = @($obj.launches) | Where-Object { $_ }
        }
    } catch {
        return @{ lastGiveupAt = $null; launches = @() }
    }
}

function Write-State($state) {
    try {
        # Keep only the last 200 launch timestamps — more than enough to
        # compute a 1-hour rolling window, bounded file size.
        $launches = @($state.launches) | Select-Object -Last 200
        $payload = @{
            lastGiveupAt = $state.lastGiveupAt
            launches     = $launches
        } | ConvertTo-Json -Compress
        Set-Content -Path $stateFile -Value $payload -ErrorAction Stop
    } catch {
        Write-WrapLog "Warning: failed to write state file: $_"
    }
}

function Get-RecentLaunchCount($state, [int]$windowSeconds) {
    $cutoff = (Get-Date).ToUniversalTime().AddSeconds(-$windowSeconds)
    $count = 0
    foreach ($t in $state.launches) {
        try {
            $dt = [DateTime]::Parse($t).ToUniversalTime()
            if ($dt -gt $cutoff) { $count++ }
        } catch {}
    }
    return $count
}

function Write-WrapLog([string]$msg) {
    # Add-Content on Windows fails with IOException if any other process has
    # the target file open without FILE_SHARE_WRITE — Git Bash's tail.exe,
    # some antivirus mid-scan, and Windows Backup all do this. With the PS
    # host running -WindowStyle Hidden we have no stderr, so a failed
    # Add-Content would otherwise be silent and look like "wrapper running
    # but not logging" on diagnosis. Retry briefly, then fall back to a
    # sibling file so messages are not lost.
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$ts  $msg"
    for ($i = 0; $i -lt 5; $i++) {
        try {
            Add-Content -Path $wrapperLog -Value $line -ErrorAction Stop
            return
        } catch [System.IO.IOException] {
            Start-Sleep -Milliseconds 200
        } catch {
            break
        }
    }
    try {
        Add-Content -Path "$wrapperLog.fallback" -Value "$line  (written to fallback; primary log was locked)" -ErrorAction SilentlyContinue
    } catch { }
}

function QuoteArg([string]$s) { '"' + ($s -replace '"','\"') + '"' }

foreach ($path in @($wrapperLog, $outputLog, $errorLog, $debugLog)) {
    if ((Test-Path $path) -and ((Get-Item $path).Length -gt 10MB)) {
        Move-Item -Force $path "$path.old"
    }
}

Write-WrapLog '=========================================='
Write-WrapLog "wrapper starting (SessionNamePrefix='$SessionNamePrefix' PermissionMode='$PermissionMode' PID=$PID PS=$($PSVersionTable.PSVersion))"

$script:placeholderWarned = $false

function Test-ClaudeExe([string]$Path) {
    # The npm package ships bin\claude.exe as a small text placeholder that its
    # install script replaces. If npm skipped that script, the file exists but
    # can't run, so check for the executable header and not just the path.
    if (-not (Test-Path $Path -PathType Leaf)) { return $false }
    $b0 = 0; $b1 = 0
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
        try { $b0 = $fs.ReadByte(); $b1 = $fs.ReadByte() } finally { $fs.Dispose() }
    } catch { return $false }
    if ($b0 -eq 0x4D -and $b1 -eq 0x5A) { return $true }
    if (-not $script:placeholderWarned) {
        Write-WrapLog "Warning: $Path is not a real executable; the Claude Code npm install looks incomplete (its install script did not run). Skipping it."
        $script:placeholderWarned = $true
    }
    return $false
}

function Resolve-ClaudeLaunch {
    # Returns @{ File; Prefix } for launching the CLI, or $null if not found.
    # Always targets the real executable rather than the claude.cmd shim, so
    # the PID we track is the CLI itself and not a cmd.exe parent.
    if ($ClaudeExe) {
        if (Test-ClaudeExe $ClaudeExe) { return @{ File = $ClaudeExe; Prefix = @() } }
        return $null
    }
    $npmPkg = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code'
    foreach ($exe in @(
        (Join-Path $npmPkg 'bin\claude.exe'),
        (Join-Path $env:USERPROFILE '.local\bin\claude.exe')
    )) {
        if (Test-ClaudeExe $exe) { return @{ File = $exe; Prefix = @() } }
    }
    # Older npm releases shipped cli.js and need Node to run it.
    $nodeExe = 'C:\Program Files\nodejs\node.exe'
    $cliJs   = Join-Path $npmPkg 'cli.js'
    if ((Test-Path $cliJs) -and (Test-Path $nodeExe)) {
        return @{ File = $nodeExe; Prefix = @((QuoteArg $cliJs)) }
    }
    return $null
}

function Get-ErrorLines([int]$Last = 200) {
    # Non-blank lines the last child wrote to stderr. Start-Process truncates
    # this file on every launch, so these always belong to the last child.
    try {
        return @(Get-Content $errorLog -Tail $Last -Encoding UTF8 -ErrorAction Stop | Where-Object { $_.Trim() })
    } catch { return @() }
}

function Test-SignedOutText([string[]]$Lines) {
    # No stored login, or a stored login the server rejected. Only the fatal
    # "Error:" lines count, because warnings (e.g. about a login that expires
    # soon) mention the same commands. The lookbehind keeps URLs that end in
    # /login from matching.
    $fatal = @($Lines) -match '^\s*(\[[^\]]*\]\s*)?Error:'
    return [bool]($fatal -match 'must be logged in|claude auth login|Authentication failed \(401\)|(?<![\w./])/login\b')
}

function Get-ShortHash([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))) } finally { $sha.Dispose() }
}

function Get-FileLoginId {
    # Identifies the login in the credentials file, or '' if it holds none.
    # Hashes the login itself because the CLI also rewrites this file for
    # unrelated credentials (e.g. MCP). Never logged.
    try {
        $c = Get-Content $credentialsFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($c.claudeAiOauth.accessToken) { return 'file:' + (Get-ShortHash $c.claudeAiOauth.accessToken) }
    } catch {}
    return ''
}

function Get-CliLoginId {
    # Same, but asks the CLI. Covers logins kept outside the credentials file,
    # such as in Windows Credential Manager. Not used when the file has a
    # login, because the CLI still reports a revoked one as logged in.
    $p = $null
    try {
        $cli = Resolve-ClaudeLaunch
        if (-not $cli) { return '' }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $cli.File
        $psi.Arguments              = (@($cli.Prefix) + 'auth', 'status', '--json') -join ' '
        $psi.WorkingDirectory       = $env:USERPROFILE
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.RedirectStandardInput  = $true
        $psi.RedirectStandardOutput = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $read = $p.StandardOutput.ReadToEndAsync()
        if (-not $read.Wait(20000)) { return '' }
        $s = $read.Result | ConvertFrom-Json -ErrorAction Stop
        if ($s.loggedIn) { return 'cli:' + (Get-ShortHash "$($s.authMethod)|$($s.email)|$($s.loginExpiresAt)") }
    } catch {
    } finally {
        if ($p) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            $p.Dispose()
        }
    }
    return ''
}

function Get-LoginId {
    $id = Get-FileLoginId
    if (-not $id) { $id = Get-CliLoginId }
    return $id
}

function Wait-ForSignIn([string]$LoginAtLaunch, [int]$TimeoutSeconds) {
    # Returns $true once the stored login differs from the one the failed
    # launch used, or $false on timeout. The file is cheap to poll; asking the
    # CLI starts a process, so do that less often.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $nextCli  = Get-Date
    while ((Get-Date) -lt $deadline) {
        $id = Get-FileLoginId
        if (-not $id -and (Get-Date) -ge $nextCli) {
            $id = Get-CliLoginId
            $nextCli = (Get-Date).AddSeconds(30)
        }
        if ($id -and $id -ne $LoginAtLaunch) { return $true }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Show-SignInNotification {
    # Clicking the toast opens Claude Code, which prompts for sign-in, via
    # the claude-cli:// handler that the CLI registers.
    try {
        $canOpen = Test-Path 'HKCU:\Software\Classes\claude-cli'
        $launch  = if ($canOpen) { ' activationType="protocol" launch="claude-cli://open"' } else { '' }
        $body    = if ($canOpen) { 'Click to open Claude Code and sign in. Remote control will reconnect by itself.' }
                   else { 'Open Claude Code and sign in. Remote control will reconnect by itself.' }
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast$launch><visual><binding template=`"ToastGeneric`"><text>Claude remote control is signed out</text><text>$body</text></binding></visual></toast>")
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        # Unpackaged scripts must borrow a registered app id to show a toast.
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        Write-WrapLog 'Showed sign-in notification'
    } catch {
        Write-WrapLog "Warning: could not show sign-in notification: $_"
    }
}

if (-not (Resolve-ClaudeLaunch)) {
    Write-WrapLog "FATAL: Claude Code not found (ClaudeExe='$ClaudeExe'; also checked the npm package and ~\.local\bin)"
    exit 1
}

# Log the resolved bridge-pointer path once so a wrong path assumption (e.g.
# a future CLI changing where it writes the pointer) is diagnosable rather
# than a silent no-op. We re-verify after the first healthy session below.
Write-WrapLog "Bridge pointer path: $bridgePointer (exists=$(Test-Path $bridgePointer))"

# Sends Ctrl+C to another process's console. Runs in a separate PowerShell
# because a process can only be attached to one console, and detaching the
# wrapper from its own (or getting hit by the Ctrl+C) would be unsafe.
$ctrlCScript = @'
$sig = '[DllImport("kernel32.dll")] public static extern bool FreeConsole();' +
       '[DllImport("kernel32.dll")] public static extern bool AttachConsole(uint pid);' +
       '[DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);' +
       '[DllImport("kernel32.dll")] public static extern bool GenerateConsoleCtrlEvent(uint evt, uint group);'
Add-Type -Namespace Wrapper -Name Console -MemberDefinition $sig
$null = [Wrapper.Console]::FreeConsole()
if (-not [Wrapper.Console]::AttachConsole(__PID__)) { exit 1 }
$null = [Wrapper.Console]::SetConsoleCtrlHandler([IntPtr]::Zero, $true)
if (-not [Wrapper.Console]::GenerateConsoleCtrlEvent(0, 0)) { exit 1 }
exit 0
'@

function Stop-RemoteControl([int]$Id, [int]$TimeoutSeconds = 20) {
    # Ask the CLI to shut down so it tells the server it is going offline and
    # stops its sessions. Force-kill only if it doesn't exit in time.
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if (-not $p) { return }
    try {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ctrlCScript.Replace('__PID__', "$Id")))
        $helper  = Start-Process powershell.exe -ArgumentList "-NoProfile -NonInteractive -EncodedCommand $encoded" -WindowStyle Hidden -PassThru -ErrorAction Stop
        if ($p.WaitForExit($TimeoutSeconds * 1000)) {
            Write-WrapLog "PID $Id shut down cleanly"
            return
        }
        if (-not $helper.HasExited) { Stop-Process -Id $helper.Id -Force -ErrorAction SilentlyContinue }
    } catch {
        Write-WrapLog "Warning: could not send Ctrl+C to PID ${Id}: $_"
    }
    Write-WrapLog "PID $Id did not shut down cleanly; force-killing."
    Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
}

function Kill-PidFromFile {
    if (-not (Test-Path $pidFile)) { return }
    try {
        $stalePid = [int](Get-Content $pidFile -Raw -ErrorAction Stop).Trim()
    } catch { Remove-Item $pidFile -Force -ErrorAction SilentlyContinue; return }
    $stale = Get-CimInstance Win32_Process -Filter "ProcessId=$stalePid" -ErrorAction SilentlyContinue
    if ($stale -and $stale.Name -in @('claude.exe', 'node.exe') -and $stale.CommandLine -like '*remote-control*') {
        Write-WrapLog "Stopping stale remote-control PID $stalePid (from $pidFile)"
        Stop-RemoteControl $stalePid
    }
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

function Clear-BridgePointer {
    # Remove the environment pointer so the next launch registers a fresh
    # environment instead of resuming the last one.
    if (Test-Path $bridgePointer) {
        try {
            Move-Item -Force $bridgePointer "$bridgePointer.prev" -ErrorAction Stop
            Write-WrapLog "Cleared bridge pointer (forcing fresh environment registration)"
        } catch {
            Write-WrapLog "Warning: could not clear bridge pointer: $_"
        }
    }
}

function Read-AppendedText {
    # Read everything appended to a file since byte offset $Offset and return
    # the new text plus the new offset. Tracking an offset (rather than a
    # fixed `-Tail N`) means a one-time marker can never scroll out of a
    # window before we see it, no matter how much other output is written
    # between checks. Opened share-read/write so we don't block the writer.
    # If the file shrank since last read (rotation/truncation), restart at 0.
    param([string]$Path, [long]$Offset)
    $out = @{ Text = ''; Offset = $Offset }
    if (-not (Test-Path $Path)) { return $out }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -lt $Offset) { $Offset = 0 }
            $null = $fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
            $sr = New-Object System.IO.StreamReader($fs)
            $out.Text   = $sr.ReadToEnd()
            $out.Offset = $fs.Position
        } finally { $fs.Dispose() }
    } catch {}
    return $out
}

function Test-ReuseMarker([string]$text) {
    # The ghost signature. We scan only text appended *after* this launch (via
    # the offset cursor) and after the grace window, so any occurrence here is
    # by definition a mid-session reconnect — no per-line timestamp parsing
    # required, which avoids coupling to the exact --debug-file line format.
    return ($text -match 'Found prior environment|requesting reuse on registration')
}

function Get-NewestTranscriptAge {
    # Seconds since the most recently written bridge transcript, used as the
    # idle signal for the lifetime cap. The CLI writes bridge-transcript-*.jsonl
    # next to its --debug-file (i.e. into $logDir), confirmed via the
    # "Transcript log: ..." line it emits on session spawn.
    #
    # Returns -1 ("activity unknown") when no transcript is found or the lookup
    # fails. This FAILS CLOSED: the caller must not recycle on -1, so a wrong
    # path or a transient error can never be misread as "maximally idle, safe
    # to kill" -- which would reintroduce the active-session-kill this gate
    # exists to prevent.
    try {
        $t = Get-ChildItem (Join-Path $logDir 'bridge-transcript-*.jsonl') -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $t) { return -1 }
        return [int]((Get-Date) - $t.LastWriteTime).TotalSeconds
    } catch { return -1 }
}

Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action {
    try {
        $pf = $using:pidFile
        if (Test-Path $pf) {
            $p = [int](Get-Content $pf -Raw -ErrorAction SilentlyContinue).Trim()
            if ($p -gt 0) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
            Remove-Item $pf -Force -ErrorAction SilentlyContinue
        }
    } catch {}
} | Out-Null

$state = Read-State

# Persistent giveup cooldown: honour the last wrapper's decision to stop
# hammering even though this is a fresh PS process with no in-memory
# quickExitCount.
if ($state.lastGiveupAt) {
    try {
        $since = [int]((Get-Date).ToUniversalTime() - [DateTime]::Parse($state.lastGiveupAt).ToUniversalTime()).TotalSeconds
        if ($since -ge 0 -and $since -lt $GiveupCooldownSeconds) {
            $remaining = $GiveupCooldownSeconds - $since
            Write-WrapLog "Previous wrapper instance gave up ${since}s ago; enforcing giveup cooldown, sleeping ${remaining}s."
            Start-Sleep -Seconds $remaining
        }
        # Clear the giveup marker once we've observed the cooldown so the
        # next failure path can set a fresh one.
        $state.lastGiveupAt = $null
        Write-State $state
    } catch {
        Write-WrapLog "Warning: could not parse lastGiveupAt='$($state.lastGiveupAt)': $_"
    }
}

$quickExitCount = 0
$signInNotified = $false
$signInCount = 0
$freshEnvironment = $false

while ($true) {
    # Global rate ceiling — enforced across wrapper restarts. If we are
    # at or above the hourly cap, sleep until the oldest launch in the
    # window falls off. Safety net against any bug that could otherwise
    # iterate the loop faster than the exponential backoff.
    while ($true) {
        $state = Read-State
        $recentCount = Get-RecentLaunchCount $state 3600
        if ($recentCount -lt $MaxLaunchesPerHour) { break }
        # state.launches also holds launches older than the window, so index
        # back from the end to find the one that has to expire first.
        $oldest = [DateTime]::Parse(@($state.launches)[-$MaxLaunchesPerHour]).ToUniversalTime()
        $wait = 3600 - [int]((Get-Date).ToUniversalTime() - $oldest).TotalSeconds + 5
        if ($wait -lt 30) { $wait = 30 }
        Write-WrapLog "Rate ceiling hit: $recentCount launches in last hour (cap=$MaxLaunchesPerHour); sleeping ${wait}s."
        Start-Sleep -Seconds $wait
    }
    # Reap any previous child of this wrapper. Matching on a PID we wrote
    # to disk (rather than grepping command lines for a session name)
    # means we never kill interactive `/remote-control` sessions the user
    # may have started from the same machine.
    Kill-PidFromFile
    Start-Sleep -Seconds 2

    # Dropping --name lets the CLI auto-generate a unique session name
    # using --remote-control-session-name-prefix; this was added to claude
    # remote-control specifically so wrappers like this one can avoid the
    # "name already registered" 500 from /v1/environments/bridge.
    $argList = @(
        'remote-control',
        '--remote-control-session-name-prefix', (QuoteArg $SessionNamePrefix),
        '--permission-mode', (QuoteArg $PermissionMode),
        '--debug-file', (QuoteArg $debugLog)
    )

    if ($freshEnvironment) {
        Clear-BridgePointer
        $freshEnvironment = $false
    }

    # Resolved per launch because a CLI update can move the executable.
    $cli = Resolve-ClaudeLaunch
    if ($cli) { $argList = @($cli.Prefix) + $argList }
    $loginAtLaunch = Get-LoginId

    Write-WrapLog "Launching (attempt, quickExitCount=$quickExitCount, lastHour=$recentCount): $($cli.File) $($argList -join ' ')"
    $launchTime = Get-Date
    # Record the launch in persistent state BEFORE starting, so even a
    # crash between Start-Process and the state write cannot under-count.
    $state.launches = @(@($state.launches) + $launchTime.ToUniversalTime().ToString('o'))
    Write-State $state
    try {
        if (-not $cli) { throw 'Claude Code executable not found' }
        $proc = Start-Process -FilePath $cli.File -ArgumentList $argList `
            -WorkingDirectory $env:USERPROFILE `
            -RedirectStandardOutput $outputLog `
            -RedirectStandardError  $errorLog `
            -WindowStyle Hidden -PassThru -ErrorAction Stop
        # Without a cached handle, PS 5.1 returns a blank ExitCode later.
        $null = $proc.Handle
    } catch {
        Write-WrapLog "Failed to start: $_"
        $quickExitCount++
        $cooldown = [Math]::Min($BaseCooldownSeconds * [Math]::Pow(2, $quickExitCount - 1), $MaxCooldownSeconds)
        Write-WrapLog "Cooldown ${cooldown}s (launch failure)"
        Start-Sleep -Seconds $cooldown
        continue
    }

    Write-WrapLog "Started PID $($proc.Id)"
    try { Set-Content -Path $pidFile -Value $proc.Id -ErrorAction Stop } catch {
        Write-WrapLog "Warning: failed to write PID file $pidFile : $_"
    }
    $lastHealthy  = $null
    $everHealthy  = $false
    $graceUntil   = (Get-Date).AddSeconds($GraceSeconds)
    $reason       = $null
    # Start the ghost scan at the current end of debug.log so we only ever
    # inspect output this launch appends, and advance it every iteration so a
    # marker can't scroll past us between checks.
    $ghostOffset  = if (Test-Path $debugLog) { (Get-Item $debugLog).Length } else { 0 }
    $pointerWarned = $false
    $idleUnknownWarned = $false

    while (-not $proc.HasExited) {
        Start-Sleep -Seconds 15
        $established = Get-NetTCPConnection -OwningProcess $proc.Id -State Established -ErrorAction SilentlyContinue |
            Where-Object RemotePort -eq 443
        $aliveSeconds = [int]((Get-Date) - $launchTime).TotalSeconds
        if ($established) {
            $lastHealthy = Get-Date
            if (-not $everHealthy -and $aliveSeconds -ge $HealthyLifetimeSeconds) {
                Write-WrapLog "Healthy: TCP:443 established and process lived ${aliveSeconds}s for PID $($proc.Id)"
                $everHealthy = $true
                # By now a registered session should have written its pointer.
                # If it hasn't at the path we derived, our assumption about the
                # CLI's pointer location is likely wrong and Clear-BridgePointer
                # is a silent no-op -- surface that once so it's diagnosable.
                if (-not $pointerWarned -and -not (Test-Path $bridgePointer)) {
                    Write-WrapLog "Warning: no bridge pointer at $bridgePointer after session became healthy; clearing it after a ghost may have no effect (CLI pointer path may have changed)."
                    $pointerWarned = $true
                }
            }
        }

        if ($everHealthy -and $lastHealthy) {
            $since = [int]((Get-Date) - $lastHealthy).TotalSeconds
            if ($since -gt $StallSeconds) {
                Write-WrapLog "STALL: no TCP:443 Established for ${since}s -> stopping PID $($proc.Id)"
                Stop-RemoteControl $proc.Id
                $reason = "stalled-${since}s"
                break
            }
        }

        # Ghost detection (primary defense): scan everything debug.log has
        # appended since the last check for a mid-session environment reuse --
        # the signature of a session reconnecting onto a (possibly dead)
        # environment and polling 200 while invisible on claude.ai. The offset
        # cursor guarantees no marker is missed regardless of log volume. We
        # always advance the cursor, but only act once past the grace window
        # (so the initial registration's own output is never misread).
        $appended = Read-AppendedText -Path $debugLog -Offset $ghostOffset
        $ghostOffset = $appended.Offset
        if ($aliveSeconds -ge $GhostReuseGraceSeconds -and (Test-ReuseMarker $appended.Text)) {
            Write-WrapLog "GHOST: detected mid-session environment reuse -> stopping PID $($proc.Id) to re-register fresh"
            Stop-RemoteControl $proc.Id
            $reason = "ghost-reuse"
            $freshEnvironment = $true
            break
        }

        # Optional lifetime cap (off by default): a blunt fallback for a ghost
        # the detector somehow missed. Idle-gated so it never kills a session
        # with a conversation in flight.
        if ($MaxSessionLifetimeSeconds -gt 0 -and $aliveSeconds -ge $MaxSessionLifetimeSeconds) {
            $idleFor = Get-NewestTranscriptAge
            if ($idleFor -lt 0) {
                # Activity unknown -> fail closed (do not recycle). Warn once so
                # a wrong/empty transcript path is diagnosable rather than
                # silently disabling the cap.
                if (-not $idleUnknownWarned) {
                    Write-WrapLog "Lifetime cap reached (${aliveSeconds}s) but no transcript activity observable in $logDir; failing closed (not recycling)."
                    $idleUnknownWarned = $true
                }
            } elseif ($idleFor -ge $IdleRecycleSeconds) {
                Write-WrapLog "RECYCLE: session lived ${aliveSeconds}s and idle ${idleFor}s -> stopping PID $($proc.Id) for fresh registration"
                Stop-RemoteControl $proc.Id
                $reason = "lifetime-recycle"
                $freshEnvironment = $true
                break
            }
        }
    }

    try { $proc.WaitForExit(5000) | Out-Null } catch {}
    # $reason is only set above when the wrapper killed the child.
    $exitedOnItsOwn = -not $reason
    if ($exitedOnItsOwn) {
        $code = 'unknown'
        try { $code = $proc.ExitCode } catch {}
        $reason = "exited-code-$code"
    }
    $lifetime = [int]((Get-Date) - $launchTime).TotalSeconds

    # The next launch overwrites output.err, so keep the telling line here:
    # the first one from a failed start, the latest one from a long session.
    $errorLines = @(Get-ErrorLines)
    if ($errorLines.Count -gt 0) {
        $errorLine = $(if ($everHealthy) { $errorLines[-1] } else { $errorLines[0] }).Trim()
        if ($errorLine.Length -gt 300) { $errorLine = $errorLine.Substring(0, 300) + '...' }
        Write-WrapLog "stderr: $errorLine"
    }

    # Signed out: relaunching cannot help until the user signs in, so wait for
    # that instead of spending the backoff budget. The timeout retries anyway
    # in case we can't see the new login.
    # Only a failed start counts. A session that was healthy may have printed a
    # sign-in warning hours ago, so it takes the normal quick relaunch below;
    # if it really is signed out, that launch fails at once and lands here.
    $signedOut = $exitedOnItsOwn -and -not $everHealthy -and $proc.ExitCode -ne 0 -and (Test-SignedOutText $errorLines)
    if ($signedOut) {
        # A login only the CLI can see may look the same after signing in
        # again (its expiry can be blank), so recheck that case sooner.
        $recheck = $GiveupCooldownSeconds
        if ($loginAtLaunch -like 'cli:*') { $recheck = [Math]::Min(300, $recheck) }
        Write-WrapLog "SIGNED OUT: PID $($proc.Id) gone ($reason, lifetime=${lifetime}s). Waiting for sign-in (rechecking in ${recheck}s regardless)."
        if (-not $signInNotified) {
            Show-SignInNotification
            $signInNotified = $true
        }
        if (Wait-ForSignIn $loginAtLaunch $recheck) {
            # Reconnect promptly after the first sign-in, but back off if new
            # logins keep being rejected, so we don't run into the hourly cap.
            # Rechecks without a new login don't count.
            $signInCount++
            $delay = if ($signInCount -le 1) { 5 } else {
                [Math]::Min($BaseCooldownSeconds * [Math]::Pow(2, $signInCount - 2), $MaxCooldownSeconds)
            }
            Write-WrapLog "Sign-in detected; relaunching in ${delay}s"
            Start-Sleep -Seconds $delay
        } else {
            $signInCount = 0
        }
        continue
    }
    $signInCount = 0
    if ($everHealthy) { $signInNotified = $false }

    # When a recycle/exit should NOT count toward backoff+giveup:
    #  - the session had become healthy (a working session whose environment
    #    was later dropped just needs to re-register -- relaunch promptly), or
    #  - the idle lifetime cap fired (only ever past the healthy threshold).
    # A ghost-reuse that fires *before* the session was ever healthy is treated
    # as a real failure: it accrues quickExitCount, so a deterministically
    # ghosting (broken) environment escalates to the SLOW RETRY pace instead
    # of relaunching at the hourly ceiling forever.
    $noPenaltyExit = $everHealthy -or ($reason -eq 'lifetime-recycle')

    if ($noPenaltyExit) {
        if ($quickExitCount -gt 0) { Write-WrapLog "Resetting quickExitCount (was $quickExitCount)" }
        $quickExitCount = 0
    } else {
        $quickExitCount++
    }

    $cooldown = if ($noPenaltyExit) {
        $BaseCooldownSeconds
    } else {
        [Math]::Min($BaseCooldownSeconds * [Math]::Pow(2, $quickExitCount - 1), $MaxCooldownSeconds)
    }

    Write-WrapLog "PID $($proc.Id) gone ($reason, lifetime=${lifetime}s, healthy=$everHealthy). Cooldown ${cooldown}s."

    if ($quickExitCount -ge $MaxConsecutiveFailures) {
        # Stay alive and probe once per cooldown: exiting here would leave
        # the machine offline until the next logon. The marker is persisted
        # so a restarted wrapper can't bypass the cooldown window.
        $state = Read-State
        $state.lastGiveupAt = (Get-Date).ToUniversalTime().ToString('o')
        Write-State $state
        Write-WrapLog "SLOW RETRY: $quickExitCount consecutive unhealthy launches (max=$MaxConsecutiveFailures). Next attempt in ${GiveupCooldownSeconds}s."
        Start-Sleep -Seconds $GiveupCooldownSeconds
        $state = Read-State
        $state.lastGiveupAt = $null
        Write-State $state
        # One more failure returns here; a healthy session resets the count.
        $quickExitCount = $MaxConsecutiveFailures - 1
        continue
    }

    Start-Sleep -Seconds $cooldown
}
