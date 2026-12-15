#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Long-lived NDJSON-RPC sidecar for Northstar DevKit's Tauri app and CLI.
.DESCRIPTION
    Speaks one JSON object per line on stdin/stdout (see
    crates/devkit-host/src/protocol.rs for the Rust-side types). Spawned
    once by the Rust host and kept alive for the app's lifetime rather than
    per-call - a cold `pwsh -File` costs 300-800ms, which would make even
    a metrics poll slower than the WPF widget this replaces.

    THREADING MODEL (the part worth reading before changing this file):
    stdout in PowerShell is not thread-safe against concurrent writers, and
    a corrupted/interleaved line breaks the framing for every request after
    it. To make "only one thing ever writes a line" true by construction
    rather than by convention:

      - ONE dedicated writer runspace owns [Console]::Out. It drains a
        single BlockingCollection[string] ($script:OutQueue) and is the
        only code in the whole process that calls WriteLine/Flush.
      - SEVEN dedicated LANE runspaces (metrics / slow / work / errors /
        mcp / tool / network). 'metrics' and 'work' start at boot; the other
        five start the first time a request is routed to them (see BOOT), so a
        session that never uses one never pays for it. Once started,
        each owns a persistent PowerShell runspace with DevKit.Core
        imported once (imports serialized across lanes - see $ImportLock),
        each draining its own BlockingCollection[object] of requests,
        processing one at a time, pushing its JSON response line onto
        $script:OutQueue when done. This mirrors (and, for mcp/tool,
        restores) the old WPF widget's MetricsRunspace/McpRunspace/
        WorkRunspace split so no slow caller can stall an unrelated one:
        metrics ticks, git/github polls, Event-Log error sweeps,
        multi-second MCP health checks, and minutes-long tool runs all
        ride separate lanes.
      - The MAIN thread just reads stdin line-by-line (blocking - that's
        fine, it's the only thing on this thread) and routes each request
        to a lane queue by method prefix (see Get-DevKitRpcLaneForMethod).
        `ping`/`shutdown` are handled inline with no lane hop.

    If this proves fragile in practice, the documented fallback is to split
    the lanes into separate pwsh processes instead of runspaces in one -
    simpler, more RAM, but no shared-process invariants to get right. Keep
    that in mind if this file gets hard to reason about.
#>

param(
    [switch]$VerboseRpc
)

$ErrorActionPreference = 'Stop'
# Deliberately no Set-StrictMode: the libraries this sidecar loads (DevKit.Core
# and everything it dot-sources) predate strict mode and rely on the
# `if ($global:XLoaded)` guard pattern reading an unset variable as falsy.
# UTF-8 BEFORE anything writes: powershell.exe 5.1 consoles default to an OEM
# codepage, and one non-ASCII tool-output line would corrupt the NDJSON
# framing for every request after it. No BOM preamble ([Encoding]::UTF8 would
# emit one into the stream); guarded because 5.1 throws on some hosts.
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
# stderr too: a lane-init failure whose message carries non-ASCII text would
# otherwise mojibake into the Rust host's tracing log on a 5.1 OEM console.
try {
    $stderrWriter = [System.IO.StreamWriter]::new([Console]::OpenStandardError(), [System.Text.UTF8Encoding]::new($false))
    $stderrWriter.AutoFlush = $true
    [Console]::SetError($stderrWriter)
} catch { }

# Defense in depth against Win32 verbatim ("\\?\"-prefixed) paths: pwsh will
# RUN a script invoked via a verbatim path (so $PSScriptRoot inherits the
# prefix), but its own providers reject the prefix - Test-Path returns FALSE
# for files that exist (reproduced on pwsh 7.6.5), which killed every lane at
# init when the Tauri release build passed its canonicalized resource_dir
# here. The Rust host now strips the prefix itself (app/src-tauri/src/
# paths.rs), but normalize again here so no other/future host can reintroduce
# the same silent breakage.
$script:ScriptRoot = $PSScriptRoot
if ($script:ScriptRoot.StartsWith('\\?\UNC\')) {
    $script:ScriptRoot = '\\' + $script:ScriptRoot.Substring(8)
} elseif ($script:ScriptRoot.StartsWith('\\?\')) {
    $script:ScriptRoot = $script:ScriptRoot.Substring(4)
}

$script:RepoRoot = $script:ScriptRoot | Split-Path -Parent
$script:CoreModulePath = Join-Path $script:ScriptRoot 'DevKit.Core.psm1'
$script:MethodsScriptPath = Join-Path $script:ScriptRoot 'RpcMethods.ps1'
$script:ProtocolScriptPath = Join-Path $script:ScriptRoot 'RpcProtocol.ps1'

. $script:ProtocolScriptPath

function Write-DevKitRpcDiag {
    <#
    .SYNOPSIS
        Startup/shutdown/malformed-input diagnostics to stderr - always on
        (the -VerboseRpc switch used to gate this, but nothing ever passed
        it, so this whole trail was silently never emitted in production).
        The Rust host forwards every sidecar stderr line into its own
        tracing output, which now goes to a real log file
        (%LOCALAPPDATA%\NorthstarDevKit\logs\devkit.log) - this is the
        PowerShell-side half of that trail, cheap enough to always run.

        EVERY CALL PASSES -Level, and tests/Unit/SidecarDiagLevels.Tests.ps1
        fails the build when one does not. The host logs all of stderr at
        WARN, so the level is the only thing telling the Error Center
        (core/DevKit-Errors.ps1) routine lifecycle chatter from a fault.
        It used to keep its own list of harmless lines instead; v4.10.0 added
        "starting lane ..." here without adding it there, and every session
        showed it as a DevKit warning.
    .PARAMETER Level
        Info - routine lifecycle chatter. Written as "[devkit-rpc] info: ...",
               which the Error Center never shows.
        Warn - something went wrong and the user should see it. The default,
               so a line nobody classified errs on the side of being seen.
    #>
    param(
        [string]$Message,
        [ValidateSet('Info', 'Warn')][string]$Level = 'Warn'
    )
    $marker = ''
    if ($Level -eq 'Info') { $marker = 'info: ' }
    [Console]::Error.WriteLine("[devkit-rpc] $marker$Message")
}

# ==================== SHARED QUEUES ====================

# Intentionally UNBOUNDED BlockingCollections: the only producer is the main
# thread (one Add per request) and each consumer drains continuously, so a
# capacity bound would buy no backpressure protection - it could only turn a
# temporarily slow lane into a blocked main thread. The host drains the
# response side continuously too, so memory stays flat in practice.
$script:OutQueue = [System.Collections.Concurrent.BlockingCollection[string]]::new()

# Shared across the lane runspaces (passed by live reference, like the
# queues) to SERIALIZE their DevKit.Core imports - and any library a lane
# loads later (Import-DevKitWifiLibrary in RpcMethods.ps1 takes it too). PowerShell's script/
# attribute compilation caches are process-wide statics with known
# thread-safety holes - several runspaces importing the same module chain at
# the same instant can nondeterministically die with "An item with the same
# key has already been added. Key: AllowEmptyString" (observed on a real
# install: metrics lane lost the race while work/slow booted fine). Costing
# ~2x/3x a single ~180ms import on background threads at startup is nothing;
# a lane that never comes up is everything.
$script:ImportLock = [System.Object]::new()
$script:LaneQueues = @{
    metrics = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    slow    = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    work    = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    # - errors: measured, not theorized. errors.* first shipped on 'slow'
    #   alongside git/github; with the Error Center open, a live git.overview
    #   that runs in 183ms standalone took 20,207ms through the RPC - a 110x
    #   slowdown purely from queueing, and 60s timeouts once the widget's
    #   git + github pollers stacked behind an errors.system sweep. Each
    #   method is individually fast (errors.system 209ms, github.prs 623ms);
    #   it is the SERIALIZATION that kills them. The Error Center polls on
    #   its own cadence and must never be able to starve the Git panel.
    errors  = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    # Two lanes the initial port collapsed into the ones above, restored
    # after a wiring audit showed why the old WPF widget kept them apart:
    # - mcp: Get-DevKitMcpWidgetReport shells out to live 'claude mcp list'
    #   health checks that take SECONDS and repolls every 20s - on the
    #   shared work lane it stalled process kills, settings toggles, and
    #   note saves behind it (the old app had a dedicated McpRunspace for
    #   exactly this reason).
    # - tool: tool.run drains a child process synchronously for the tool's
    #   whole runtime (minutes for e.g. Docker tools) - on the shared slow
    #   lane it starved every git.overview/github.* poll into timeouts.
    mcp     = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    tool    = [System.Collections.Concurrent.BlockingCollection[object]]::new()
    # - network: wifi.* (the widget's WiFi tray). wifi.measure runs real
    #   pings and DNS lookups for 5-10 seconds and wifi.scan waits four
    #   seconds for the radio; on any shared lane that is 5-10 seconds of
    #   something else not answering (a git poll on 'slow', an MCP report on
    #   'mcp'). Like every lane but the first two it is not started until
    #   something asks for it, so the tray being there costs nothing.
    network = [System.Collections.Concurrent.BlockingCollection[object]]::new()
}

# Live handle on every tool run currently in flight, keyed by runId, shared
# by reference with all the lanes exactly as the queues above are.
#
# It exists for one reason: tool.stop cannot be answered on the lane that
# owns the run. The tool lane spends a whole run blocked draining the child's
# stdout, so the request that cancels it has to arrive on a DIFFERENT thread
# - which then has no other way to reach the child's Process object. The
# writer runspace has $OutQueue, the lanes have $ImportLock, and cancellation
# has this. See the RUNNING-TOOL REGISTRY section in RpcMethods.ps1 for the
# entry shape and for why the key is the runId rather than the pid.
#
# It is ALSO the single source of truth for "a tool run is active": the main
# thread consults it at REQUEST TIME to refuse a second tool.run while one is
# in flight (see Get-DevKitToolRunRefusal below). An entry lives from spawn
# until tool.run's finally drops it, so Count -gt 0 means the tool lane is
# occupied - including the window after tool.stop killed the process but
# before the drain unwound.
#
# Known limitation: this registry is in-process only and there is no job
# object anywhere - a tool's orphaned GRANDCHILDREN can survive a sidecar
# respawn (tool.stop's sweep only covers the run it is aimed at).
$script:RunRegistry = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new()

# SINGLE-FLIGHT gate for the tool lane, taken on the MAIN THREAD at request
# time: RunRegistry alone cannot close the spawn window - the lane only
# Registers AFTER Process.Start (~50-150ms), so two tool.run requests read in
# consecutive main-loop iterations (the two-windows simultaneous-launch case)
# would both see an empty registry, both enqueue, and run 2 would sit behind
# a never-ending run 1. This fixed-key TryAdd closes that: the main thread
# claims 'active' BEFORE enqueueing and stamps the claim token onto the
# request; tool.run's finally releases it, ownership-checked. Shared with the
# lanes exactly as RunRegistry is.
$script:ToolLaneGate = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new()

# Stops asked for in the spawn window. Between the main thread claiming the
# gate for a tool.run and the tool lane registering the started process
# (50-150ms normally, seconds while that lane is still importing after a
# boot or respawn) the run exists nowhere tool.stop can find it, and a Stop
# clicked then was answered "that run is no longer active" while the tool
# went on to start. The gate carries the claimed run's id under 'runId'; a
# tool.stop for exactly that id is parked here, and tool.run acts on it the
# moment it has a process to stop. runId -> UTC ticks of the request.
$script:PendingToolStops = [System.Collections.Concurrent.ConcurrentDictionary[string, long]]::new()

# Extra arguments for the ConvertFrom-Json that parses each request line:
# -DateKind String where this PowerShell has it (7.5+), nothing elsewhere
# (5.1 never converts; 7.0 - 7.4 cannot be told not to, and the store
# writers put such values back as ISO text - see ConvertTo-DevKitStoredText
# in tools/lib/DevKit-Common.ps1, which documents the failure).
$script:RequestJsonArgs = @{}
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:RequestJsonArgs = @{ DateKind = 'String' } }

# ==================== WRITER RUNSPACE ====================
# The only code in this process allowed to touch [Console]::Out.

function Start-DevKitRpcWriter {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('OutQueue', $script:OutQueue)

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        $stdout = [Console]::Out
        foreach ($line in $OutQueue.GetConsumingEnumerable()) {
            $stdout.WriteLine($line)
            $stdout.Flush()
        }
    })
    $handle = $ps.BeginInvoke()
    return [pscustomobject]@{ PS = $ps; Runspace = $rs; Handle = $handle }
}

# ==================== LANE WORKER RUNSPACES ====================

function Start-DevKitRpcLane {
    param([Parameter(Mandatory)][string]$LaneName)

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('InQueue', $script:LaneQueues[$LaneName])
    $rs.SessionStateProxy.SetVariable('OutQueue', $script:OutQueue)
    $rs.SessionStateProxy.SetVariable('LaneName', $LaneName)
    $rs.SessionStateProxy.SetVariable('CoreModulePath', $script:CoreModulePath)
    $rs.SessionStateProxy.SetVariable('MethodsScriptPath', $script:MethodsScriptPath)
    $rs.SessionStateProxy.SetVariable('ProtocolScriptPath', $script:ProtocolScriptPath)
    $rs.SessionStateProxy.SetVariable('RepoRoot', $script:RepoRoot)
    $rs.SessionStateProxy.SetVariable('ImportLock', $script:ImportLock)
    $rs.SessionStateProxy.SetVariable('RunRegistry', $script:RunRegistry)
    $rs.SessionStateProxy.SetVariable('ToolLaneGate', $script:ToolLaneGate)
    $rs.SessionStateProxy.SetVariable('PendingToolStops', $script:PendingToolStops)

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        $ErrorActionPreference = 'Stop'
        . $ProtocolScriptPath

        # If Import-Module/dot-sourcing itself throws (a PS-version
        # incompatibility, a missing dependency, anything environment-
        # specific that doesn't reproduce on every machine), this lane's
        # runspace thread would otherwise just die here silently - nothing
        # else in this script is watching $ps.BeginInvoke()'s handle, so
        # every request later routed to this lane would sit in
        # $InQueue.GetConsumingEnumerable() forever with NOTHING consuming
        # it, hanging until each caller's own timeout with zero diagnostic
        # trail. Catch it, log it loudly (always - not gated behind
        # -VerboseRpc, this is exactly the failure mode that needs to be
        # visible by default), and keep draining the queue anyway so every
        # request gets an honest, immediate error instead of a silent hang.
        $importError = $null
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        # Hold $ImportLock (one live object shared by all the lanes) across
        # the whole import: pwsh's compilation caches are process-wide
        # statics that concurrent same-module imports can corrupt - see the
        # lock's declaration comment. Monitor over lock{} since this is a
        # plain scriptblock, and Exit in finally so an import that THROWS
        # can't leave the other lanes deadlocked behind it.
        [System.Threading.Monitor]::Enter($ImportLock)
        try {
            Import-Module $CoreModulePath -Force -Global
            . $MethodsScriptPath
        } catch {
            $importError = $_
        } finally {
            [System.Threading.Monitor]::Exit($ImportLock)
        }
        $sw.Stop()

        if ($importError) {
            [Console]::Error.WriteLine("[devkit-rpc][$LaneName] FAILED to initialize after $($sw.Elapsed.TotalMilliseconds)ms: $($importError.Exception.Message)")
            [Console]::Error.WriteLine($importError.ScriptStackTrace)
            foreach ($request in $InQueue.GetConsumingEnumerable()) {
                # The main thread claimed the single-flight tool gate for
                # this request before enqueueing it, and the only code that
                # gives it back is tool.run's own finally - which never runs
                # here, because RpcMethods.ps1 is exactly what failed to
                # load. Without this the first tool.run was answered
                # LaneInitFailed and every later one "a tool is already
                # running", for the life of the sidecar. Inline (not
                # Release-DevKitToolLaneSlot): that function lives in the
                # file that did not load. Ownership-checked the same way.
                try {
                    $claim = [string]$request.params.__toolLaneToken
                    $held = $null
                    if ($claim -and $ToolLaneGate.TryGetValue('active', [ref]$held) -and [object]::Equals($held, $claim)) {
                        $dropped = $null
                        [void]$ToolLaneGate.TryRemove('runId', [ref]$dropped)
                        [void]$ToolLaneGate.TryRemove('active', [ref]$dropped)
                    }
                } catch { }
                $line = ConvertTo-DevKitRpcLine (New-DevKitRpcFailure -Id $request.id -Kind 'LaneInitFailed' -Message "The '$LaneName' lane failed to initialize: $($importError.Exception.Message)")
                # Same shutdown-race guard as the healthy path's Add.
                try { $OutQueue.Add($line) } catch { }
            }
            return
        }
        # "info: " - the level marker Write-DevKitRpcDiag writes, which lives
        # on the main thread, not in this runspace.
        [Console]::Error.WriteLine("[devkit-rpc][$LaneName] info: ready after $($sw.Elapsed.TotalMilliseconds)ms")

        # Per-lane event emitter: lets a long-running method (e.g. a tool
        # run streaming stdout) push unsolicited "event" lines onto the same
        # single-writer queue without waiting for its own response.
        $emitEvent = {
            param($EventName, $RunId, [hashtable]$Extra = @{})
            $evt = [ordered]@{ event = $EventName }
            if ($RunId) { $evt.runId = $RunId }
            foreach ($key in $Extra.Keys) { $evt[$key] = $Extra[$key] }
            # Guarded for the same shutdown race as the response Add below:
            # a tool.run still streaming output past the drain deadline
            # must not kill the lane by Add-ing to a closed queue.
            try { $OutQueue.Add((ConvertTo-DevKitRpcLine $evt)) } catch { }
        }.GetNewClosure()

        foreach ($request in $InQueue.GetConsumingEnumerable()) {
            $reqSw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $result = Invoke-DevKitRpcMethod -Method $request.method -Params $request.params -EmitEvent $emitEvent
                # PowerShell unrolls arrays at the function boundary above:
                # a 1-element array arrives here as the bare element, an
                # empty one as $null - which would serialize as {...}/null
                # instead of [...] and crash every typed consumer on the
                # fresh-install/first-item states. Re-wrap for the methods
                # whose contract is "always an array" (the registry lives
                # in RpcMethods.ps1 next to the methods themselves).
                # DIRECT assignments only: `$result = if (...) { @() }`
                # would collect the if-block's OUTPUT stream, which unrolls
                # the array all over again (verified: it turned @() back
                # into $null and @($one) back into the bare element,
                # silently defeating this exact fix).
                if (Test-DevKitRpcArrayMethod -Method $request.method) {
                    if ($null -eq $result) { $result = @() } else { $result = @($result) }
                }
                $reqSw.Stop()
                $line = ConvertTo-DevKitRpcLine (New-DevKitRpcSuccess -Id $request.id -Result $result -Ms $reqSw.Elapsed.TotalMilliseconds)
            } catch {
                $reqSw.Stop()
                $line = ConvertTo-DevKitRpcLine (New-DevKitRpcFailure -Id $request.id -Message $_.Exception.Message -Detail $_.ScriptStackTrace)
            }
            # Safety net for the single-flight tool gate. tool.run releases
            # its own claim in a finally; this covers a tool.run that threw
            # before reaching it (a bad parameter, a method-table error).
            # The run is over either way by the time control is back here,
            # and the release is ownership-checked, so a second release of
            # the same claim is a no-op and can never clear a newer one.
            if ($request.method -eq 'tool.run') {
                try { Release-DevKitToolLaneSlot -Gate $ToolLaneGate -Token ([string]$request.params.__toolLaneToken) } catch { }
            }
            # Guarded: during shutdown the main thread closes $OutQueue after
            # a drain deadline; a method still in flight past that deadline
            # (observed: a multi-second mcp.report racing an immediate
            # shutdown) would otherwise throw on the completed collection
            # and kill this lane thread silently mid-drain.
            try { $OutQueue.Add($line) } catch {
                [Console]::Error.WriteLine("[devkit-rpc][$LaneName] info: response for request $($request.id) dropped - output queue already closed (shutdown race)")
            }
        }
    })
    $handle = $ps.BeginInvoke()
    return [pscustomobject]@{ PS = $ps; Runspace = $rs; Handle = $handle; Name = $LaneName }
}

# ==================== LANE ROUTING ====================

function Get-DevKitRpcLaneForMethod {
    param([Parameter(Mandatory)][string]$Method)
    if ($Method -like 'metrics.*') { return 'metrics' }
    # process.topCpu/topMemory ride the metrics lane, not 'work': a first
    # top-CPU call samples a ~1s window and the gauges flyout polls both every
    # 3s - on 'work' they would stack up in front of tool.stop, settings.set,
    # notes.save and process.kill, the interactions a click on a gauge makes.
    # files.children joins them for the same reason: the Files panel polls it
    # as a read-only directory enumeration, which can be a large listing on a
    # busy project folder - 'work' latency (a settings save, a note write)
    # must never ride behind UI browsing.
    if ($Method -eq 'process.topCpu' -or $Method -eq 'process.topMemory' -or $Method -eq 'files.children') { return 'metrics' }
    if ($Method -like 'mcp.*') { return 'mcp' }
    if ($Method -like 'wifi.*') { return 'network' }
    # tool.stop is the ONE tool.* method that must not ride the tool lane.
    # By the time anyone asks to cancel a run, that lane is - by definition -
    # blocked inside the very run being cancelled, draining its child's
    # stdout; a stop queued behind it would only be delivered once the thing
    # it was meant to kill had already finished. It goes to 'work' because
    # that is where the other interactive process action already lives
    # (process.kill), and because 'work' has no long-blocking residents: its
    # slowest members (catalog.get, process.freeMemory) are user-initiated,
    # rare, and bounded in seconds, so a stop can queue behind at most one of
    # them rather than behind a dev server that never exits.
    # Stop-DevKitToolRun is itself bounded (~3.5s worst case - 2s exit wait
    # plus 1.5s release wait, plus two CIM sweeps) so it can never become a
    # blocking resident of the lane it borrows.
    if ($Method -eq 'tool.stop') { return 'work' }
    if ($Method -like 'tool.*') { return 'tool' }
    # errors.* joins git/github on 'slow' for the same reason they are there:
    # a Get-WinEvent sweep of System + Application takes SECONDS on a busy
    # machine, and errors.app tail-reads several rotated log files. On the
    # 'work' lane that would sit in front of settings saves, process kills,
    # and note writes - the interactions a user makes while staring at the
    # very error list that is blocking them.
    if ($Method -like 'errors.*') { return 'errors' }
    if ($Method -like 'git.*' -or $Method -like 'github.*') { return 'slow' }
    return 'work'
}

function New-DevKitToolLaneBusyFailure {
    <#
    .SYNOPSIS
        The one place the toolLaneBusy refusal frame is built, so the exact
        kind/message pair the Rust/TS contract keys on is written once.
    #>
    param([Parameter(Mandatory)]$Id)
    return (New-DevKitRpcFailure -Id $Id -Kind 'toolLaneBusy' -Message 'Another DevKit tool is already running. Wait for it to finish or stop it first.')
}

function Get-DevKitToolRunRefusal {
    <#
    .SYNOPSIS
        The toolLaneBusy refusal frame for a tool.run request that arrives
        while another run is active, or $null when the tool lane is free.
    .DESCRIPTION
        Consulted by the MAIN THREAD at REQUEST TIME, before the request would
        be enqueued - by dequeue time a never-ending run (a dev server) would
        already hold the lane, and a queued second request could sit behind it
        forever. The shared occupancy state is $script:RunRegistry itself: an
        entry lives from spawn until tool.run's finally drops it, so a non-
        empty registry IS "a run is active". This doubles as the cross-window
        in-flight guard - the embedded tray and the standalone Control Center
        are two UI instances talking to one sidecar, and neither may start a
        tool while the other's is running. tool.stop is NOT gated here: it is
        routed to 'work' precisely so it can reach a run the tool lane owns.
        Note this is the coarse check only - the single-flight claim in
        Request-DevKitToolLaneSlot closes the spawn window this cannot.
    #>
    param($Registry, [Parameter(Mandatory)]$Id)

    if ($null -eq $Registry) { return $null }
    $busy = $false
    try { $busy = ($Registry.Count -gt 0) } catch { $busy = $false }
    if (-not $busy) { return $null }
    return (New-DevKitToolLaneBusyFailure -Id $Id)
}

function Request-DevKitToolLaneSlot {
    <#
    .SYNOPSIS
        Single-flight claim on the tool lane, taken on the MAIN THREAD before
        a tool.run is enqueued. Returns the claim token, or $null when the
        lane is already claimed (caller refuses with toolLaneBusy).
    .DESCRIPTION
        RunRegistry alone cannot close the spawn window: the lane only
        Registers AFTER Process.Start (~50-150ms), so two tool.run requests
        read in consecutive main-loop iterations (the two-windows
        simultaneous-launch case) would both see an empty registry, both
        enqueue, and run 2 would sit behind a never-ending run 1. The fixed-
        key TryAdd makes "one in flight per sidecar" atomic at request time.
        The token is stamped onto the request (Add-Member) and tool.run's
        finally releases the slot with Release-DevKitToolLaneSlot,
        ownership-checked, on ANY exit path - spawn throw, kill, natural end.
        A $null gate (dot-sourced outside a lane/test) means un-gated.
    #>
    param($Gate)

    if ($null -eq $Gate) { return [guid]::NewGuid().ToString('N') }
    $token = [guid]::NewGuid().ToString('N')
    if ($Gate.TryAdd('active', $token)) { return $token }
    return $null
}

# ==================== BOOT ====================

Write-DevKitRpcDiag -Level Info "booting - repo root: $script:RepoRoot"

$writer = Start-DevKitRpcWriter

# Only the two lanes every start uses are started here: 'metrics' (the
# gauges poll it from the first second) and 'work' (settings and the project
# list are the first things any window asks for). The others start the
# first time a request is routed to them - see the main loop. Each lane is a
# runspace with all of DevKit.Core imported, and a session that never opens
# the MCP box, runs a tool, opens the Git tray, the Error Center or the WiFi
# tray was paying for all of those from boot for nothing. A lane started late
# costs its first request the import (a few hundred ms, once); its queue
# exists from the start, so nothing is lost while it comes up.
#
# $lanes is read and written by THIS thread only, so starting one on demand
# needs no lock. The queues, which the lanes share, are all created above.
$script:BootLanes = @('metrics', 'work')
$lanes = @{}
foreach ($laneName in $script:BootLanes) { $lanes[$laneName] = Start-DevKitRpcLane -LaneName $laneName }

Write-DevKitRpcDiag -Level Info "lanes started ($($script:BootLanes -join ', ')), entering read loop"

# ==================== MAIN READ LOOP ====================

# Stop child processes from inheriting OUR stdin - the single worst
# performance bug this sidecar has had.
#
# Symptom: any external process a lane spawns (git, gh, docker, npm) took
# 5-17 SECONDS instead of ~20ms, so git.overview - which runs in ~200ms
# standalone - took 15-60s through the RPC and routinely hit the 60s
# timeout, leaving the Git and GitHub panels permanently stuck. Lanes that
# spawn nothing (work, errors) stayed at single-digit ms throughout, which
# is what made it look like a lane problem rather than a spawn problem.
#
# Cause: this process's stdin is an anonymous PIPE from the Rust host, and
# the main thread below sits blocked in ReadLine() on it essentially
# forever. A spawned child INHERITS that same pipe handle as its own stdin.
# A console-subsystem child attaching to an inherited pipe that another
# thread is already blocked reading on stalls during startup - it is not
# waiting on input it will ever get, it is contending for the handle.
# Bisected empirically: with the main thread reading stdin, spawns blocked
# for 25s+; with the child given ANY other stdin (redirected .NET Process,
# `$null |`, or NUL), the same spawns completed in 20-30ms.
#
# Fix: capture the real stdin reader FIRST (so this loop keeps the live
# pipe), then repoint the process-wide STD_INPUT_HANDLE at NUL. Handle
# inheritance is resolved at CreateProcess time from that slot, so every
# later child gets NUL while our already-open reader is unaffected.
#
# Note this also means a child can never read from the app's stdin - which
# is correct anyway: tool.run already closes the child's stdin, and
# Confirm-DevKitDestructiveAction detects the non-interactive session and
# declines rather than hanging on Read-Host (see tools/lib/DevKit-Common.ps1).
Add-Type -Namespace DevKitStd -Name Native -MemberDefinition @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool SetStdHandle(int nStdHandle, IntPtr hHandle);
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
    IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);
"@

# Must come BEFORE the SetStdHandle swap: this grabs the real pipe.
$stdin = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.Encoding]::UTF8)

# GENERIC_READ (0x80000000), FILE_SHARE_READ|WRITE (3), OPEN_EXISTING (3).
# Best-effort: if NUL can't be opened we simply keep the old (slow but
# correct) behaviour rather than taking the sidecar down over a perf fix.
try {
    $nulHandle = [DevKitStd.Native]::CreateFileW('NUL', [uint32]2147483648, [uint32]3, [IntPtr]::Zero, [uint32]3, [uint32]0, [IntPtr]::Zero)
    if ($nulHandle -ne [IntPtr]::Zero -and $nulHandle -ne [IntPtr](-1)) {
        # The handle MUST be inheritable. CreateFileW returns a
        # non-inheritable handle by default, and a std handle that children
        # cannot inherit is worse than the problem being fixed: `gh` (a Go
        # binary) passes its own stdin down to the `git` it shells out to,
        # and got "fork/exec git.exe: The handle is invalid", which broke the
        # whole GitHub panel. HANDLE_FLAG_INHERIT = 0x1.
        $null = [DevKitStd.Native]::SetHandleInformation($nulHandle, [uint32]1, [uint32]1)
        $null = [DevKitStd.Native]::SetStdHandle(-10, $nulHandle)   # -10 = STD_INPUT_HANDLE
        Write-DevKitRpcDiag -Level Info "child stdin detached (STD_INPUT_HANDLE -> inheritable NUL)"
    } else {
        # Info, not Warn: the sidecar keeps the old slow-but-correct spawn
        # path, and these were always kept out of the Error Center.
        Write-DevKitRpcDiag -Level Info "could not open NUL; child spawns may be slow"
    }
} catch {
    Write-DevKitRpcDiag -Level Info "stdin detach failed ($($_.Exception.Message)); child spawns may be slow"
}

$shuttingDown = $false

# Lane-wedge probe cadence. A lane's BeginInvoke handle is only ever supposed
# to complete at shutdown (its script ends when GetConsumingEnumerable drains
# after CompleteAdding) - the boot-time import catch and the per-request
# try/catch both keep the lane alive through individual failures. A native
# fault on the lane's thread bypasses BOTH, and without a probe the lane then
# sits dead forever: every request routed to it queues unconsumed until each
# caller's own timeout, with zero diagnostic. Probe while idle via the
# ReadLineAsync wait below; never during shutdown (handles completing is the
# NORMAL shutdown path there).
$laneProbeInterval = [timespan]::FromSeconds(30)
$lastLaneProbeAt = [DateTime]::UtcNow

while (-not $shuttingDown) {
    # ReadLineAsync rather than a blocking ReadLine: the main thread would
    # otherwise never wake up to run the lane-wedge probe while idle.
    $readTask = $stdin.ReadLineAsync()
    while (-not $readTask.IsCompleted) {
        # AsyncWaitHandle (available since .NET 1.1, so fine on the 5.1
        # fallback) signals the instant the task completes: WaitOne returns
        # immediately on a freshly arrived line instead of adding a fixed
        # 200ms poll latency to every request, and only times out into the
        # lane-probe cadence below.
        $signaled = $false
        try { $signaled = $readTask.AsyncWaitHandle.WaitOne(200) } catch { Start-Sleep -Milliseconds 200 }
        if ($signaled) { continue }
        if (-not $shuttingDown -and ([DateTime]::UtcNow - $lastLaneProbeAt) -ge $laneProbeInterval) {
            $lastLaneProbeAt = [DateTime]::UtcNow
            # The writer first: it is the one runspace allowed to touch
            # stdout. If its loop ended (a failed write to a broken pipe),
            # every lane keeps answering into a queue nobody drains - each
            # call then times out after 60s with nothing in the log, and
            # the lane checks below all still pass.
            if ($writer.Handle.IsCompleted) {
                Write-DevKitRpcDiag -Level Warn "writer runspace died unexpectedly; exiting non-zero so the host respawns a healthy sidecar"
                exit 1
            }
            foreach ($lane in $lanes.Values) {
                if ($lane.Handle.IsCompleted) {
                    # A completed handle mid-life means the runspace thread is
                    # gone. Exit non-zero so the Rust host respawns a healthy
                    # sidecar - every alternative (silently dropping requests
                    # routed here, answering them with a synthetic error from
                    # this thread) reimplements lane machinery on the wrong
                    # side of the process boundary.
                    Write-DevKitRpcDiag -Level Warn "lane '$($lane.Name)' died unexpectedly; exiting non-zero so the host respawns a healthy sidecar"
                    exit 1
                }
            }
        }
    }
    if ($readTask.IsFaulted -or $readTask.IsCanceled) {
        Write-DevKitRpcDiag -Level Warn "stdin read failed, shutting down"
        break
    }
    $rawLine = $readTask.Result
    if ($null -eq $rawLine) {
        # EOF on stdin (parent process closed the pipe / died) - exit clean.
        Write-DevKitRpcDiag -Level Info "stdin EOF, shutting down"
        break
    }
    if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }

    try {
        # @RequestJsonArgs: keep date-looking strings as strings. Without it
        # PowerShell 7 hands every handler a [datetime] for a note, an On-Deck
        # item or a tool argument that happens to read like an ISO timestamp
        # (and for every updatedAt the UI sends), and their [string] casts
        # then store "11/21/2026 10:00:00" in place of what was typed.
        $request = $rawLine | ConvertFrom-Json @script:RequestJsonArgs -ErrorAction Stop
    } catch {
        Write-DevKitRpcDiag -Level Info "malformed request line, ignored: $rawLine"
        continue
    }

    if (-not $request.id -or -not $request.method) {
        Write-DevKitRpcDiag -Level Warn "request missing id/method, ignored: $rawLine"
        continue
    }

    switch ($request.method) {
        'ping' {
            $script:OutQueue.Add((ConvertTo-DevKitRpcLine (New-DevKitRpcSuccess -Id $request.id -Result 'pong')))
        }
        'shutdown' {
            $script:OutQueue.Add((ConvertTo-DevKitRpcLine (New-DevKitRpcSuccess -Id $request.id -Result $true)))
            $shuttingDown = $true
        }
        default {
            # tool.run occupancy gate, checked at REQUEST TIME on the main
            # thread: while a run is active the refusal goes back immediately
            # instead of queueing behind a run that may never exit. Two
            # layers, both before enqueue: the RunRegistry count (coarse -
            # an in-flight run already registered), then the single-flight
            # TryAdd (closes the ~50-150ms spawn window before the lane
            # Registers - this is what stops two simultaneous launches from
            # both enqueueing). The claim token travels on the request and
            # tool.run's finally releases it, ownership-checked, on ANY exit
            # path. tool.stop stays ungated - it rides the 'work' lane
            # precisely so it can reach a run the tool lane owns.
            $refusal = $null
            if ($request.method -eq 'tool.run') {
                $refusal = Get-DevKitToolRunRefusal -Registry $script:RunRegistry -Id $request.id
                if ($null -eq $refusal) {
                    $slot = Request-DevKitToolLaneSlot -Gate $script:ToolLaneGate
                    if ($null -eq $slot) {
                        $refusal = New-DevKitToolLaneBusyFailure -Id $request.id
                    } else {
                        # The lane reads params, not the request envelope -
                        # stamp the claim where tool.run's finally will find
                        # it (creating an empty params for token-less
                        # requests so the slot can always be released).
                        if ($null -eq $request.params) {
                            Add-Member -InputObject $request -Force -NotePropertyName 'params' -NotePropertyValue ([PSCustomObject]@{})
                        }
                        Add-Member -InputObject $request.params -Force -NotePropertyName '__toolLaneToken' -NotePropertyValue $slot
                        # Which run holds the claim - see $script:PendingToolStops.
                        # A request without a runId gets one minted inside the
                        # lane, which nobody could have asked to stop yet.
                        $claimedRunId = ''
                        try { $claimedRunId = [string]$request.params.runId } catch { }
                        if ($claimedRunId) { $script:ToolLaneGate['runId'] = $claimedRunId }
                    }
                }
            }
            if ($null -ne $refusal) {
                $script:OutQueue.Add((ConvertTo-DevKitRpcLine $refusal))
            } else {
                $lane = Get-DevKitRpcLaneForMethod -Method $request.method
                # Queue first, then start the lane if this is its first
                # request: the lane finds the request waiting once its import
                # is done. Start-DevKitRpcLane returns as soon as the
                # runspace is running, so this thread is back reading stdin
                # at once.
                $script:LaneQueues[$lane].Add($request)
                if (-not $lanes.ContainsKey($lane)) {
                    Write-DevKitRpcDiag -Level Info "starting lane '$lane' for its first request ($($request.method))"
                    try {
                        $lanes[$lane] = Start-DevKitRpcLane -LaneName $lane
                    } catch {
                        # The request is queued with nothing to read it. Same
                        # answer as a lane that died: leave, so the host
                        # starts a sidecar that works and fails the call now
                        # instead of at its timeout.
                        Write-DevKitRpcDiag -Level Warn "lane '$lane' could not be started ($($_.Exception.Message)); exiting non-zero so the host respawns a healthy sidecar"
                        exit 1
                    }
                }
            }
        }
    }
}

# ==================== SHUTDOWN ====================
# Signal no-more-work on each lane, let in-flight/queued requests finish
# naturally (CompleteAdding lets GetConsumingEnumerable drain before it
# returns - no Stop() race with a request that's mid-write), THEN close
# the output queue once every lane has actually finished writing.

# FIRST: stop any tool still running. A tool.run sits in its lane until the
# child's stdout closes, so a run that never ends by itself (a dev server)
# used to hold the drain below for its whole deadline - and then survive the
# sidecar, keeping its port with no app left to stop it. Killing its tree
# here is what lets the tool lane unwind and the drain finish promptly. The
# stop routine lives in RpcMethods.ps1, which this thread has had no reason
# to load until now; it is dot-sourced only when there is something to stop.
# Marked before anything else: a tool.run still in the tool lane's queue
# (waiting out that lane's start-up, now that lanes start on first use) reads
# this and refuses to start, instead of starting after the sweep below has
# already looked.
$script:ToolLaneGate['shutdown'] = '1'
if ($script:RunRegistry.Count -gt 0) {
    try {
        . $script:MethodsScriptPath
        $stoppedRuns = Stop-DevKitAllToolRuns -Registry $script:RunRegistry
        Write-DevKitRpcDiag -Level Warn "stopped $stoppedRuns tool run(s) still in flight at shutdown"
    } catch {
        Write-DevKitRpcDiag -Level Warn "could not stop in-flight tool runs at shutdown: $($_.Exception.Message)"
    }
}

Write-DevKitRpcDiag -Level Info "draining lanes"
# Every queue, including those of lanes that were never started: nothing
# reads them, but a queue left open is a queue something could still add to.
foreach ($queue in $script:LaneQueues.Values) { $queue.CompleteAdding() }

$deadline = (Get-Date).AddSeconds(5)
foreach ($lane in $lanes.Values) {
    while (-not $lane.Handle.IsCompleted -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 25
    }
}

$script:OutQueue.CompleteAdding()
$writerDeadline = (Get-Date).AddSeconds(2)
while (-not $writer.Handle.IsCompleted -and (Get-Date) -lt $writerDeadline) {
    Start-Sleep -Milliseconds 25
}

foreach ($lane in $lanes.Values) {
    # Only a lane that actually finished is disposed. Dispose() on a pipeline
    # still running first tries to stop it, and blocks for as long as that
    # takes - a lane stuck in a native call would hold this process open
    # until the host force-killed it. The exit below ends such a lane anyway.
    if (-not $lane.Handle.IsCompleted) { continue }
    try { $lane.PS.Dispose() } catch {}
    try { $lane.Runspace.Close() } catch {}
}
try { $writer.PS.Dispose() } catch {}
try { $writer.Runspace.Close() } catch {}
Write-DevKitRpcDiag -Level Info "shutdown complete"
exit 0
