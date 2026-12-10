<#
.SYNOPSIS
    View or set the WSL networking mode in ~/.wslconfig.

.DESCRIPTION
    Reads and writes the `networkingMode` key under the `[wsl2]` section of
    the user's .wslconfig file.  Supports querying the current value and
    setting one of the three WSL2 networking modes: Mirrored, Nat, or None.

.PARAMETER Mode
    The networking mode to apply, or a meta-command:

      Mirrored   –  Mirrored networking mode (recommended)
      Nat        –  NAT networking mode
      None       –  No networking
      current    –  Print the currently configured mode
      help       –  Show a brief usage summary

.EXAMPLE
    wsl-net-mode Mirrored
    wsl-net-mode current
    wsl-net-mode help

.NOTES
    Requires Windows 10/11 with WSL2 and PowerShell 5.1 or later.
    Changes take effect after a WSL shutdown; the script offers to do this
    interactively.  Pass -Force to skip the prompt.
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param (
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Mirrored', 'Nat', 'None', 'current', 'help')]
    [string] $Mode,

    # Skip the WSL-shutdown confirmation prompt.
    [switch] $Force
)

# -------------------------------------------------------------------
# Helper functions
# -------------------------------------------------------------------

$script:ConfigPath = Join-Path -Path $env:USERPROFILE -ChildPath '.wslconfig'

function Get-WslNetworkingMode {
    <# Returns the current networkingMode value, or $null if not set. #>
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return $null }
    $content = Get-Content -LiteralPath $script:ConfigPath -Raw
    if ($content -match '(?m)^\s*networkingMode\s*=\s*(.+)$') {
        return $Matches[1].Trim()
    }
    return $null
}

function Test-Wsl2SectionPresent {
    <# Returns $true if [wsl2] section exists in the config. #>
    $content = Get-Content -LiteralPath $script:ConfigPath -Raw
    return $content -match '(?m)^\s*\[wsl2\]'
}

# -------------------------------------------------------------------
# Main
# -------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

switch ($Mode) {
    'help' {
        Write-Host "Usage: wsl-net-mode [Mirrored|Nat|None|current|help]"
        Write-Host ''
        Write-Host '  Mirrored   Enables mirrored networking (recommended)'
        Write-Host '  Nat        Enables NAT networking'
        Write-Host '  None       Disables networking entirely'
        Write-Host '  current    Show the currently configured mode'
        Write-Host '  help       Show this help'
        Write-Host ''
        Write-Host 'Changes require a WSL shutdown. The script will prompt to shut down.'
        Write-Host 'Use -Force to skip the prompt.'
        return
    }

    'current' {
        $current = Get-WslNetworkingMode
        if ($current) {
            Write-Host "Current networking mode: $current"
        } elseif (Test-Path -LiteralPath $script:ConfigPath) {
            Write-Host 'No networking mode configured in .wslconfig'
        } else {
            Write-Host 'No .wslconfig file found.'
        }
        return
    }

    default {
        # Mirrored | Nat | None -------------------------------------------------
        $current = Get-WslNetworkingMode
        if ($current -eq $Mode) {
            Write-Host "networkingMode is already set to '$Mode'. Nothing to do."
            return
        }

        $changeApplied = $false
        $configExists = Test-Path -LiteralPath $script:ConfigPath
        if (-not $configExists) {
            # Create a fresh file
            $newContent = @"
[wsl2]
networkingMode = $Mode
"@
            if ($PSCmdlet.ShouldProcess($script:ConfigPath,
                    "Create .wslconfig with networkingMode = $Mode")) {
                Set-Content -LiteralPath $script:ConfigPath -Value $newContent
                Write-Host "$script:ConfigPath created with networkingMode = $Mode"
                $changeApplied = $true
            }
        } else {
            # Existing file – add [wsl2] section if missing, then update/insert the key
            if ($PSCmdlet.ShouldProcess($script:ConfigPath,
                    "Set networkingMode to '$Mode'")) {
                $content = Get-Content -LiteralPath $script:ConfigPath -Raw

                # Ensure [wsl2] section exists
                $sectionAdded = $false
                if (-not (Test-Wsl2SectionPresent)) {
                    $content += "$([Environment]::NewLine)[wsl2]"
                    $sectionAdded = $true
                }

                # Remove any existing networkingMode line, then insert after [wsl2]
                $content = $content -replace '(?m)^\s*networkingMode\s*=.*(\r?\n)?', ''
                $content = $content -replace '(?m)(^\s*\[wsl2\]\s*$)',
                    "`$1$([Environment]::NewLine)networkingMode = $Mode"
                $content = $content.TrimEnd()
                Set-Content -LiteralPath $script:ConfigPath -Value $content

                if ($sectionAdded) {
                    Write-Host "Added [wsl2] section and set networkingMode = $Mode"
                } else {
                    Write-Host "Updated networkingMode to '$Mode' in $script:ConfigPath"
                }
                $changeApplied = $true
            }
        }

        # -----------------------------------------------------------------------
        # WSL shutdown prompt (only when a file write actually occurred)
        # -----------------------------------------------------------------------
        if ($changeApplied) {
            $prompt = 'Shut down WSL now to apply the new networking mode? [y/N]'
            $shutdown = $Force -or ($PSCmdlet.ShouldContinue($prompt, 'WSL Shutdown'))
            if ($shutdown) {
                Write-Host 'Shutting down WSL...'
                wsl --shutdown
                Write-Host 'WSL has been shut down.'
            } else {
                Write-Host 'Not shutting down WSL. The new mode will apply after the next restart.'
            }
        }
    }
}