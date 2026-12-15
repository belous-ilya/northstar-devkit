#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Every sidecar diagnostic says whether it is routine or a fault, and the
    Error Center reads it the way its level says.
.DESCRIPTION
    core/Invoke-DevKitRpc.ps1 writes its diagnostics to stderr, and the Rust
    host logs all of stderr at WARN. Write-DevKitRpcDiag -Level Info marks a
    routine line, which core/DevKit-Errors.ps1 then leaves out of the Error
    Center. Before the marker, the Error Center kept its own list of
    harmless lines, and v4.10.0 added a lifecycle line ("starting lane ...")
    to the sidecar without adding it to that list, so every session showed
    it as a DevKit warning. These tests stop that from happening again
    unnoticed:

      - every Write-DevKitRpcDiag call passes -Level;
      - each call's line, built the way the function writes it, is hidden
        or shown by the Error Center exactly as its level says;
      - every line a lane writes straight to stderr is either marked info
        or is the lane-init failure, which is a real fault.

    The sidecar is parsed, not run: the calls on rare paths (a dead writer,
    a lane that cannot start) are the ones that matter and the hardest to
    reach from a live process. SidecarLanes.Tests.ps1 runs the real thing.
#>

BeforeAll {
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    # See Get-DevKitPackageManager.Tests.ps1 for why load-once flags get
    # reset when several test files share one Pester process.
    $global:DevKitErrorsLoaded = $false
    . (Join-Path $script:RepoRoot 'core\DevKit-Errors.ps1')

    $sidecarPath = Join-Path $script:RepoRoot 'core\Invoke-DevKitRpc.ps1'
    $tokens = $null
    $parseErrors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($sidecarPath, [ref]$tokens, [ref]$parseErrors)
    $script:ParseErrors = @($parseErrors)

    function Get-TestStringText {
        # The text of a string literal with its variables left unexpanded,
        # or $null for anything that is not a string literal.
        param($Node)
        if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return $Node.Value }
        if ($Node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { return $Node.Value }
        return $null
    }

    function Test-TestInsideFunction {
        param($Node, [string]$Name)
        for ($p = $Node.Parent; $null -ne $p; $p = $p.Parent) {
            if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $p.Name -eq $Name) { return $true }
        }
        return $false
    }

    # One record per Write-DevKitRpcDiag call: its -Level (or $null), its
    # message text, and the line the function would write for it.
    $script:Calls = @(
        $script:Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-DevKitRpcDiag'
            }, $true) | ForEach-Object {
            $level = $null
            $message = $null
            $elements = $_.CommandElements
            for ($i = 1; $i -lt $elements.Count; $i++) {
                $element = $elements[$i]
                if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    $argument = $element.Argument
                    if ($null -eq $argument -and $i + 1 -lt $elements.Count) { $i++; $argument = $elements[$i] }
                    $argumentText = Get-TestStringText $argument
                    if ($element.ParameterName -eq 'Level') { $level = $argumentText }
                    elseif ($element.ParameterName -eq 'Message') { $message = $argumentText }
                } elseif ($null -eq $message) {
                    $message = Get-TestStringText $element
                }
            }
            $marker = ''
            if ($level -eq 'Info') { $marker = 'info: ' }
            [pscustomobject]@{
                Line    = $_.Extent.StartLineNumber
                Level   = $level
                Message = $message
                Written = "[devkit-rpc] $marker$message"
            }
        }
    )

    # Every literal "[devkit-rpc]..." line written straight to stderr
    # outside Write-DevKitRpcDiag itself - the lanes, which run in their own
    # runspaces, write theirs this way.
    $script:DirectLines = @(
        $script:Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Expression.Extent.Text -eq '[Console]::Error' -and
                $node.Member.Extent.Text -eq 'WriteLine'
            }, $true) | Where-Object { -not (Test-TestInsideFunction -Node $_ -Name 'Write-DevKitRpcDiag') } | ForEach-Object {
            $text = $null
            if ($_.Arguments.Count -gt 0) { $text = Get-TestStringText $_.Arguments[0] }
            if ($null -ne $text -and $text.StartsWith('[devkit-rpc]')) {
                # A lane writes its own name into the prefix at run time;
                # stand a real one in for the variable.
                [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Text = ($text -replace '^\[devkit-rpc\]\[\$LaneName\]', '[devkit-rpc][work]') }
            }
        }
    )
}

Describe "the sidecar's diagnostic levels" {

    It "parses, and the scan finds the calls (so the checks below are not vacuous)" {
        $script:ParseErrors.Count | Should -Be 0
        $script:Calls.Count | Should -BeGreaterThan 10
        $script:DirectLines.Count | Should -BeGreaterThan 1
    }

    It "has every Write-DevKitRpcDiag call pass -Level Info or -Level Warn" {
        $unclassified = @($script:Calls | Where-Object { $_.Level -notin 'Info', 'Warn' })
        $unclassified | ForEach-Object { "line $($_.Line): $($_.Message)" } | Should -BeNullOrEmpty -Because 'a line without a level is a WARN in the log, and the Error Center would show it - pick Info for routine chatter, Warn for a fault'
    }

    It "has every call's message as a string literal the checks can read" {
        @($script:Calls | Where-Object { $null -eq $_.Message }) | ForEach-Object { "line $($_.Line)" } | Should -BeNullOrEmpty
    }

    It "has the Error Center hide every Info line" {
        foreach ($call in @($script:Calls | Where-Object Level -eq 'Info')) {
            Test-DevKitBenignSidecarLine -Message $call.Written | Should -BeTrue -Because "line $($call.Line) is -Level Info: $($call.Written)"
        }
    }

    It "has the Error Center show every Warn line" {
        foreach ($call in @($script:Calls | Where-Object Level -eq 'Warn')) {
            Test-DevKitBenignSidecarLine -Message $call.Written | Should -BeFalse -Because "line $($call.Line) is -Level Warn: $($call.Written)"
        }
    }

    It "has every lane line written straight to stderr marked info, except the lane-init failure" {
        foreach ($direct in $script:DirectLines) {
            if ($direct.Text -match 'FAILED to initialize') {
                Test-DevKitBenignSidecarLine -Message $direct.Text | Should -BeFalse -Because "line $($direct.Line) is a real fault"
                Get-DevKitLogSeverity -Level 'WARN' -Message $direct.Text | Should -Be 'critical'
            } else {
                Test-DevKitBenignSidecarLine -Message $direct.Text | Should -BeTrue -Because "line $($direct.Line) writes '$($direct.Text)' - mark it 'info: ' after the [devkit-rpc][lane] prefix, or make it a fault on purpose"
            }
        }
    }
}
