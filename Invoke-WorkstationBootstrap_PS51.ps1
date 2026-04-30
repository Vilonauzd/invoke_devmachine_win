
<# 
.SYNOPSIS
  Windows Engineering Workstation Bootstrapper with menu, manifest-driven installation, and fuzzy package search.

.DESCRIPTION
  Installs approved engineering workstation tooling from a JSON manifest using:
    - winget
    - Chocolatey
    - PowerShell Gallery
    - pip
    - npm
    - VS Code CLI

  Uses exact package IDs where known. For unresolved tools, it performs fuzzy searches against winget and Chocolatey,
  ranks candidates, and either prompts or auto-installs based on selected mode.

.NOTES
  Run in elevated PowerShell 7 when possible.
  Some tools require corporate approval, licensing, reboot, vendor portals, or admin elevation.
#>

[CmdletBinding()]
param(
    [string]$ManifestPath = "$PSScriptRoot\windows_engineering_tool_manifest.json",
    [switch]$NonInteractive,
    [switch]$DryRun,
    [switch]$PreferChocolatey,
    [switch]$InstallChocolateyIfMissing,
    [int]$FuzzyThreshold = 72
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

$Script:LogPath = Join-Path $PSScriptRoot ("workstation_bootstrap_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
$Script:ResultPath = Join-Path $PSScriptRoot ("workstation_bootstrap_results_{0}.csv" -f (Get-Date -Format "yyyyMMdd_HHmmss"))

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR","OK","DRYRUN")] [string]$Level = "INFO"
    )
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    Add-Content -Path $Script:LogPath -Value $line
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-CommandExists {
    param([string]$Command)
    return [bool](Get-Command $Command -ErrorAction SilentlyContinue)
}

function ConvertTo-ProcessArgumentString {
    param([string[]]$Arguments)

    $escaped = @()
    foreach ($arg in $Arguments) {
        if ($null -eq $arg) { continue }
        $a = [string]$arg

        # Windows PowerShell 5.1 / .NET Framework ProcessStartInfo does not reliably expose ArgumentList.
        # Build a quoted command-line string compatible with CreateProcess.
        if ($a -match '[\s"]') {
            $a = $a -replace '\\(?=")', '\\'
            $a = $a -replace '"', '\"'
            $escaped += '"' + $a + '"'
        } else {
            $escaped += $a
        }
    }

    return ($escaped -join ' ')
}

function Invoke-LoggedCommand {
    param(
        [string]$Display,
        [string[]]$Command,
        [string]$Tool = "",
        [string]$Category = "",
        [int]$Index = 0,
        [int]$Total = 0
    )

    $prefix = ""
    if ($Total -gt 0 -and $Index -gt 0) {
        $prefix = "[{0}/{1}] " -f $Index, $Total
    }

    $commandLine = $Command -join ' '

    if ($DryRun) {
        Write-Log "DRY RUN: $prefix$Display :: $commandLine" "DRYRUN"
        return @{ Success = $true; ExitCode = 0; Output = "" }
    }

    Write-Log "$prefix$Display" "INFO"
    Write-Log "Command: $commandLine" "INFO"

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $outputLines = New-Object 'System.Collections.Generic.List[string]'

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Command[0]

        $argArray = @()
        if ($Command.Count -gt 1) {
            $argArray = @($Command[1..($Command.Count - 1)])
        }
        $psi.Arguments = ConvertTo-ProcessArgumentString -Arguments $argArray

        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true

        # Encourage richer progress from package managers where supported.
        if ($psi.EnvironmentVariables.ContainsKey("PYTHONUNBUFFERED")) {
            $psi.EnvironmentVariables["PYTHONUNBUFFERED"] = "1"
        } else {
            $psi.EnvironmentVariables.Add("PYTHONUNBUFFERED", "1")
        }

        if ($psi.EnvironmentVariables.ContainsKey("PIP_PROGRESS_BAR")) {
            $psi.EnvironmentVariables["PIP_PROGRESS_BAR"] = "on"
        } else {
            $psi.EnvironmentVariables.Add("PIP_PROGRESS_BAR", "on")
        }

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi

        [void]$proc.Start()

        $lastHeartbeat = Get-Date
        while (-not $proc.HasExited) {
            while (-not $proc.StandardOutput.EndOfStream) {
                $line = $proc.StandardOutput.ReadLine()
                if ($null -ne $line -and $line.Trim().Length -gt 0) {
                    [void]$outputLines.Add($line)
                    Write-Host ("    OUT | {0}" -f $line)
                    Add-Content -Path $Script:LogPath -Value ("        OUT | {0}" -f $line)
                }
            }

            while (-not $proc.StandardError.EndOfStream) {
                $line = $proc.StandardError.ReadLine()
                if ($null -ne $line -and $line.Trim().Length -gt 0) {
                    [void]$outputLines.Add($line)
                    Write-Host ("    ERR | {0}" -f $line) -ForegroundColor DarkYellow
                    Add-Content -Path $Script:LogPath -Value ("        ERR | {0}" -f $line)
                }
            }

            if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 10) {
                Write-Log ("Still running after {0:n0}s: {1}" -f $sw.Elapsed.TotalSeconds, $Display) "INFO"
                $lastHeartbeat = Get-Date
            }

            Start-Sleep -Milliseconds 150
        }

        # Drain remaining output after exit.
        $remainingOut = $proc.StandardOutput.ReadToEnd()
        if (-not [string]::IsNullOrWhiteSpace($remainingOut)) {
            foreach ($line in ($remainingOut -split "`r?`n")) {
                if ($line.Trim().Length -gt 0) {
                    [void]$outputLines.Add($line)
                    Write-Host ("    OUT | {0}" -f $line)
                    Add-Content -Path $Script:LogPath -Value ("        OUT | {0}" -f $line)
                }
            }
        }

        $remainingErr = $proc.StandardError.ReadToEnd()
        if (-not [string]::IsNullOrWhiteSpace($remainingErr)) {
            foreach ($line in ($remainingErr -split "`r?`n")) {
                if ($line.Trim().Length -gt 0) {
                    [void]$outputLines.Add($line)
                    Write-Host ("    ERR | {0}" -f $line) -ForegroundColor DarkYellow
                    Add-Content -Path $Script:LogPath -Value ("        ERR | {0}" -f $line)
                }
            }
        }

        $proc.WaitForExit()
        $sw.Stop()

        $exitCode = $proc.ExitCode
        $outputText = ($outputLines.ToArray() -join "`n")

        # winget commonly returns non-zero when package is already current; treat as soft success.
        $alreadyCurrentPatterns = @(
            "Found an existing package already installed",
            "No available upgrade found",
            "No newer package versions are available",
            "already installed",
            "Requirement already satisfied",
            "already satisfied"
        )
        $isAlreadyCurrent = $false
        foreach ($p in $alreadyCurrentPatterns) {
            if ($outputText -match [regex]::Escape($p)) {
                $isAlreadyCurrent = $true
                break
            }
        }

        if ($exitCode -eq 0 -or $isAlreadyCurrent) {
            $status = "Succeeded"
            if ($isAlreadyCurrent -and $exitCode -ne 0) {
                $status = "Already installed/current"
            }
            Write-Log ("{0}: {1} ({2:n1}s)" -f $status, $Display, $sw.Elapsed.TotalSeconds) "OK"
            return @{ Success = $true; ExitCode = $exitCode; Output = $outputText }
        } else {
            Write-Log ("Failed with exit code {0}: {1} ({2:n1}s)" -f $exitCode, $Display, $sw.Elapsed.TotalSeconds) "ERROR"
            return @{ Success = $false; ExitCode = $exitCode; Output = $outputText }
        }
    } catch {
        $sw.Stop()
        Write-Log "Exception: $Display :: $($_.Exception.Message)" "ERROR"
        return @{ Success = $false; ExitCode = -1; Output = $_.Exception.Message }
    }
}

function Initialize-Environment {
    Write-Log "Starting workstation bootstrapper."
    Write-Log ("Runtime: PowerShell {0} | Edition: {1}" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition)
    Write-Log "Windows PowerShell 5.1 compatibility mode enabled: ProcessStartInfo.Arguments is used instead of ArgumentList."
    Write-Log "Verbose streaming enabled: live stdout/stderr, item counters, elapsed timers, and progress bar."
    Write-Log "Admin: $(Test-IsAdmin)"
    Write-Log "PowerShell: $($PSVersionTable.PSVersion)"
    Write-Log "Manifest: $ManifestPath"

    if (-not (Test-CommandExists "winget")) {
        Write-Log "winget is not available. Install App Installer / winget before full automation." "WARN"
    }

    if (-not (Test-CommandExists "choco")) {
        if ($InstallChocolateyIfMissing) {
            Write-Log "Chocolatey not found. Installing Chocolatey." "WARN"
            if (-not $DryRun) {
                Set-ExecutionPolicy Bypass -Scope Process -Force
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
                Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
                $env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User")
            }
        } else {
            Write-Log "Chocolatey not found. Fuzzy fallback will use winget only unless Chocolatey is installed." "WARN"
        }
    }

    try {
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue
    } catch {}
}

function Normalize-Text {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    return ($Text.ToLowerInvariant() -replace '[^a-z0-9]+',' ').Trim()
}

function Get-FuzzyScore {
    param(
        [string]$Query,
        [string]$Candidate
    )
    $q = Normalize-Text $Query
    $c = Normalize-Text $Candidate
    if (-not $q -or -not $c) { return 0 }

    if ($c -eq $q) { return 100 }
    if ($c.StartsWith($q)) { return 96 }
    if ($c.Contains($q)) { return 92 }

    $qTokens = @($q -split '\s+' | Where-Object { $_ })
    $cTokens = @($c -split '\s+' | Where-Object { $_ })
    if ($qTokens.Count -eq 0) { return 0 }

    $matched = 0
    foreach ($qt in $qTokens) {
        foreach ($ct in $cTokens) {
            if ($ct -eq $qt -or $ct.StartsWith($qt) -or $ct.Contains($qt) -or $qt.Contains($ct)) {
                $matched++
                break
            }
        }
    }

    $tokenScore = [math]::Round(($matched / [math]::Max($qTokens.Count, 1)) * 80)

    # Simple subsequence bonus
    $qi = 0
    foreach ($ch in $c.ToCharArray()) {
        if ($qi -lt $q.Length -and $ch -eq $q[$qi]) { $qi++ }
    }
    $subseqScore = [math]::Round(($qi / [math]::Max($q.Length, 1)) * 20)

    return [math]::Min(100, $tokenScore + $subseqScore)
}


function Convert-WingetSearchOutput {
    param([string[]]$Lines)

    # Fallback parser for non-JSON winget table output.
    # winget output is not stable across console widths, so this is intentionally permissive.
    $items = @()
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^Name\s+Id\s+Version' -or $line -match '^-{3,}' -or $line -match 'No package found') { continue }
        if ($line -match '^\s*The `msstore` source') { continue }

        # Prefer an ID-looking token somewhere after name text.
        if ($line -match '^(?<Name>.+?)\s{2,}(?<Id>[A-Za-z0-9][A-Za-z0-9\.\-_]+)\s{2,}(?<Version>[^\s]+)') {
            $items += [pscustomobject]@{
                Source = "winget"
                Name = $Matches.Name.Trim()
                Id = $Matches.Id.Trim()
                Version = $Matches.Version.Trim()
                Raw = $line
            }
            continue
        }

        # Last-resort parse: find probable package id token.
        $tokens = $line -split '\s{2,}'
        if ($tokens.Count -ge 2) {
            $maybeId = ($tokens | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9\.\-_]+\.[A-Za-z0-9\.\-_]+' } | Select-Object -First 1)
            if ($maybeId) {
                $name = $tokens[0]
                $version = if ($tokens.Count -ge 3) { $tokens[2] } else { "" }
                $items += [pscustomobject]@{
                    Source = "winget"
                    Name = $name.Trim()
                    Id = $maybeId.Trim()
                    Version = $version.Trim()
                    Raw = $line
                }
            }
        }
    }
    return $items
}

function Convert-WingetJsonOutput {
    param([string]$JsonText)

    $items = @()
    if ([string]::IsNullOrWhiteSpace($JsonText)) { return $items }

    try {
        $json = $JsonText | ConvertFrom-Json -ErrorAction Stop

        # Winget JSON shape varies by version:
        # Newer versions commonly return Data.Sources.Packages, older previews differ.
        $packages = @()

        if ($json.Data -and $json.Data.Sources) {
            foreach ($src in @($json.Data.Sources)) {
                if ($src.Packages) { $packages += @($src.Packages) }
            }
        }
        if ($json.Sources) {
            foreach ($src in @($json.Sources)) {
                if ($src.Packages) { $packages += @($src.Packages) }
            }
        }
        if ($json.Packages) { $packages += @($json.Packages) }

        foreach ($p in $packages) {
            $name = @($p.Name, $p.PackageName, $p.Moniker) | Where-Object { $_ } | Select-Object -First 1
            $id = @($p.Id, $p.PackageIdentifier, $p.PackageIdentifierId) | Where-Object { $_ } | Select-Object -First 1
            $version = @($p.Version, $p.LatestVersion) | Where-Object { $_ } | Select-Object -First 1
            if ($id) {
                $items += [pscustomobject]@{
                    Source = "winget"
                    Name = [string]$name
                    Id = [string]$id
                    Version = [string]$version
                    Raw = ($p | ConvertTo-Json -Compress -Depth 8)
                }
            }
        }
    } catch {
        # Caller will fall back to table parser.
    }

    return $items
}

function Convert-ChocoSearchOutput {
    param([string[]]$Lines)

    $items = @()
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match 'Chocolatey' -or $line -match 'packages found' -or $line -match '^Invalid') { continue }

        # --limit-output format: package|version
        if ($line -match '^(?<Id>[^|]+)\|(?<Version>.+)$') {
            $id = $Matches.Id.Trim()
            $items += [pscustomobject]@{
                Source = "choco"
                Name = $id
                Id = $id
                Version = $Matches.Version.Trim()
                Raw = $line
            }
            continue
        }

        # Normal output format: package version [Approved]
        if ($line -match '^(?<Id>[A-Za-z0-9][A-Za-z0-9\.\-_]+)\s+(?<Version>\S+)') {
            $id = $Matches.Id.Trim()
            $items += [pscustomobject]@{
                Source = "choco"
                Name = $id
                Id = $id
                Version = $Matches.Version.Trim()
                Raw = $line
            }
        }
    }
    return $items
}

function Get-SearchTerms {
    param([string]$ToolName)

    $base = $ToolName.Trim()
    $clean = ($base -replace '[/\(\),:&]+',' ' -replace '\s+',' ').Trim()
    $noVendorNoise = ($clean -replace '\b(cli|sdk|tools|tool|module|runtime|client|server|extension|components|provider|providers|desktop|classic|everywhere|management|shell)\b',' ' -replace '\s+',' ').Trim()
    $firstTwo = (($clean -split '\s+') | Select-Object -First 2) -join ' '
    $firstWord = (($clean -split '\s+') | Select-Object -First 1)

    $terms = @($base, $clean, $noVendorNoise, $firstTwo, $firstWord) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_.Length -ge 2 } |
        Select-Object -Unique

    return @($terms)
}

function Search-WingetCandidates {
    param([string]$ToolName)

    $items = @()
    if (-not (Test-CommandExists "winget")) { return $items }

    foreach ($term in (Get-SearchTerms -ToolName $ToolName)) {
        try {
            # Prefer JSON output when supported. Avoid exact matching here; this is discovery.
            $jsonOut = & winget search --query $term --source winget --accept-source-agreements --output json 2>$null
            $jsonText = ($jsonOut | Out-String).Trim()
            $parsedJson = Convert-WingetJsonOutput -JsonText $jsonText
            if ($parsedJson.Count -gt 0) {
                $items += $parsedJson
                continue
            }

            # Fallback table mode.
            $tableOut = & winget search --query $term --source winget --accept-source-agreements 2>$null
            $items += Convert-WingetSearchOutput -Lines $tableOut
        } catch {
            Write-Log "winget search failed for '$term': $($_.Exception.Message)" "WARN"
        }
    }

    return @($items)
}

function Search-ChocoCandidates {
    param([string]$ToolName)

    $items = @()
    if (-not (Test-CommandExists "choco")) { return $items }

    foreach ($term in (Get-SearchTerms -ToolName $ToolName)) {
        try {
            # --limit-output makes parsing deterministic.
            $out = & choco search $term --limit-output 2>$null
            $items += Convert-ChocoSearchOutput -Lines $out
        } catch {
            Write-Log "choco search failed for '$term': $($_.Exception.Message)" "WARN"
        }
    }

    return @($items)
}

function Search-PackageCandidates {
    param(
        [string]$ToolName,
        [int]$Limit = 12
    )

    $all = @()

    # Source preference is only ordering; both sources are searched.
    if ($PreferChocolatey) {
        $all += Search-ChocoCandidates -ToolName $ToolName
        $all += Search-WingetCandidates -ToolName $ToolName
    } else {
        $all += Search-WingetCandidates -ToolName $ToolName
        $all += Search-ChocoCandidates -ToolName $ToolName
    }

    $ranked = $all |
        Where-Object { $_ -and $_.Id } |
        Sort-Object Source, Id -Unique |
        ForEach-Object {
            $scoreName = Get-FuzzyScore -Query $ToolName -Candidate $_.Name
            $scoreId = Get-FuzzyScore -Query $ToolName -Candidate $_.Id
            $scoreRaw = Get-FuzzyScore -Query $ToolName -Candidate $_.Raw
            $score = [math]::Max($scoreName, [math]::Max($scoreId, $scoreRaw))
            $_ | Add-Member -NotePropertyName Score -NotePropertyValue $score -Force
            $_
        } |
        Sort-Object -Property @{Expression='Score';Descending=$true}, @{Expression='Source';Descending=$false}, @{Expression='Id';Descending=$false} |
        Select-Object -First $Limit

    return @($ranked)
}

function Confirm-InstallCandidate {
    param(
        [pscustomobject]$Item,
        [pscustomobject[]]$Candidates
    )

    if (-not $Candidates -or $Candidates.Count -eq 0) {
        Write-Log "No fuzzy package candidates found for $($Item.Tool)" "WARN"
        return $null
    }

    $best = $Candidates[0]
    if ($NonInteractive -and $best.Score -ge $FuzzyThreshold) {
        Write-Log "NonInteractive selected fuzzy candidate for $($Item.Tool): $($best.Source) / $($best.Id) / score $($best.Score)" "INFO"
        return $best
    }

    Write-Host ""
    Write-Host "Fuzzy package matches for: $($Item.Tool)" -ForegroundColor Cyan
    for ($i=0; $i -lt $Candidates.Count; $i++) {
        $c = $Candidates[$i]
        Write-Host ("[{0}] {1} | {2} | {3} | Version={4} | Score={5}" -f ($i+1), $c.Source, $c.Name, $c.Id, $c.Version, $c.Score)
    }
    Write-Host "[S] Skip"
    $choice = Read-Host "Select package to install"
    if ($choice -match '^[sS]$') { return $null }
    if ($choice -match '^\d+$') {
        $idx = [int]$choice - 1
        if ($idx -ge 0 -and $idx -lt $Candidates.Count) {
            return $Candidates[$idx]
        }
    }

    Write-Log "Invalid fuzzy selection for $($Item.Tool); skipped." "WARN"
    return $null
}

function Install-WingetPackage {
    param([string]$PackageId, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    Invoke-LoggedCommand -Display "Installing $Tool via winget package ID $PackageId" -Command @(
        "winget","install","--id",$PackageId,"--exact","--source","winget",
        "--accept-source-agreements","--accept-package-agreements","--disable-interactivity"
    ) -Tool $Tool -Category $Category -Index $Index -Total $Total
}

function Install-ChocoPackage {
    param([string]$PackageId, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    Invoke-LoggedCommand -Display "Installing $Tool via Chocolatey package $PackageId" -Command @(
        "choco","install",$PackageId,"-y"
    ) -Tool $Tool -Category $Category -Index $Index -Total $Total
}

function Install-PowerShellModule {
    param([string]$ModuleName, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    if ($DryRun) {
        Write-Log "DRY RUN: Install-Module $ModuleName for $Tool" "DRYRUN"
        return @{ Success = $true; ExitCode = 0; Output = "" }
    }
    try {
        Write-Log "Installing PowerShell module $ModuleName for $Tool"
        Install-Module -Name $ModuleName -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
        Write-Log "Succeeded: PowerShell module $ModuleName" "OK"
        return @{ Success = $true; ExitCode = 0; Output = "" }
    } catch {
        Write-Log "Failed PowerShell module $ModuleName :: $($_.Exception.Message)" "ERROR"
        return @{ Success = $false; ExitCode = -1; Output = $_.Exception.Message }
    }
}

function Install-PipPackage {
    param([string]$PackageName, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    if (-not (Test-CommandExists "python")) {
        Write-Log "Python not found. Cannot install pip package $PackageName for $Tool." "ERROR"
        return @{ Success = $false; ExitCode = -1; Output = "python not found" }
    }
    Invoke-LoggedCommand -Display "Installing $Tool via pip package $PackageName" -Command @(
        "python","-m","pip","install","--upgrade","--progress-bar","on",$PackageName
    ) -Tool $Tool -Category $Category -Index $Index -Total $Total
}

function Install-NpmPackage {
    param([string]$PackageName, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    if (-not (Test-CommandExists "npm")) {
        Write-Log "npm not found. Cannot install npm package $PackageName for $Tool." "ERROR"
        return @{ Success = $false; ExitCode = -1; Output = "npm not found" }
    }
    Invoke-LoggedCommand -Display "Installing $Tool via npm global package $PackageName" -Command @(
        "npm","install","-g",$PackageName
    ) -Tool $Tool -Category $Category -Index $Index -Total $Total
}

function Install-VSCodeExtension {
    param([string]$ExtensionId, [string]$Tool, [string]$Category = "", [int]$Index = 0, [int]$Total = 0)
    if (-not (Test-CommandExists "code")) {
        Write-Log "VS Code CLI 'code' not found. Cannot install extension $ExtensionId for $Tool." "ERROR"
        return @{ Success = $false; ExitCode = -1; Output = "code not found" }
    }
    Invoke-LoggedCommand -Display "Installing VS Code extension $ExtensionId for $Tool" -Command @(
        "code","--install-extension",$ExtensionId,"--force"
    ) -Tool $Tool -Category $Category -Index $Index -Total $Total
}

function Install-ManifestItem {
    param([pscustomobject]$Item, [int]$Index = 0, [int]$Total = 0)

    $tool = [string]$Item.Tool
    $method = [string]$Item.InstallMethod
    $pkg = [string]$Item.PackageName

    switch ($method) {
        "winget" {
            return Install-WingetPackage -PackageId $pkg -Tool $tool -Category $Item.Category -Index $Index -Total $Total
        }
        "PowerShellGallery" {
            return Install-PowerShellModule -ModuleName $pkg -Tool $tool -Category $Item.Category -Index $Index -Total $Total
        }
        "pip" {
            return Install-PipPackage -PackageName $pkg -Tool $tool -Category $Item.Category -Index $Index -Total $Total
        }
        "npm" {
            return Install-NpmPackage -PackageName $pkg -Tool $tool -Category $Item.Category -Index $Index -Total $Total
        }
        "VSCodeExtension" {
            return Install-VSCodeExtension -ExtensionId $pkg -Tool $tool -Category $Item.Category -Index $Index -Total $Total
        }
        "manual_or_builtin" {
            Write-Log "Manual/built-in item retained but not installed automatically: $tool" "WARN"
            return @{ Success = $true; ExitCode = 2; Output = "manual_or_builtin" }
        }
        default {
            Write-Log "No exact install mapping for $tool. Running fuzzy package search." "WARN"
            $candidates = Search-PackageCandidates -ToolName $tool
            $selected = Confirm-InstallCandidate -Item $Item -Candidates $candidates
            if ($null -eq $selected) {
                Write-Log "Skipped fuzzy package install for $tool." "WARN"
                return @{ Success = $false; ExitCode = 3; Output = "skipped fuzzy/manual" }
            }
            if ($selected.Source -eq "winget") {
                return Install-WingetPackage -PackageId $selected.Id -Tool $tool -Category $Item.Category -Index $Index -Total $Total
            } elseif ($selected.Source -eq "choco") {
                return Install-ChocoPackage -PackageId $selected.Id -Tool $tool -Category $Item.Category -Index $Index -Total $Total
            }
        }
    }
}

function Get-Manifest {
    if (-not (Test-Path $ManifestPath)) {
        throw "Manifest not found: $ManifestPath"
    }
    return Get-Content -Path $ManifestPath -Raw | ConvertFrom-Json
}

function Invoke-InstallSet {
    param(
        [pscustomobject[]]$Items,
        [string]$Label
    )

    Write-Log "Starting install set: $Label ($($Items.Count) items)"
    $results = @()

    $setTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $i = 0
    $successCount = 0
    $failCount = 0
    $manualCount = 0

    foreach ($item in $Items) {
        $i++
        $pct = [math]::Round(($i / [math]::Max($Items.Count, 1)) * 100, 1)
        Write-Host ""
        Write-Host ("==== [{0}/{1} | {2}%] {3} :: {4} ====" -f $i, $Items.Count, $pct, $item.Category, $item.Tool) -ForegroundColor Yellow
        Write-Progress -Activity "Engineering workstation bootstrap" -Status ("{0} :: {1}" -f $item.Category, $item.Tool) -PercentComplete $pct

        $itemTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $result = Install-ManifestItem -Item $item -Index $i -Total $Items.Count
        $itemTimer.Stop()

        if ($result.ExitCode -eq 2) {
            $manualCount++
        } elseif ($result.Success) {
            $successCount++
        } else {
            $failCount++
        }

        $results += [pscustomobject]@{
            Index = $i
            Total = $Items.Count
            Category = $item.Category
            Tool = $item.Tool
            InstallMethod = $item.InstallMethod
            PackageName = $item.PackageName
            Success = $result.Success
            ExitCode = $result.ExitCode
            DurationSeconds = [math]::Round($itemTimer.Elapsed.TotalSeconds, 2)
            Output = (($result.Output -replace "`r?`n"," ") -replace '"',"'")
        }

        Write-Log ("Progress summary: {0}/{1} complete | OK={2} | Manual/Built-in={3} | Failed/Skipped={4} | Elapsed={5:n1}s" -f $i, $Items.Count, $successCount, $manualCount, $failCount, $setTimer.Elapsed.TotalSeconds) "INFO"
    }

    Write-Progress -Activity "Engineering workstation bootstrap" -Completed
    $setTimer.Stop()
    $results | Export-Csv -Path $Script:ResultPath -NoTypeInformation
    Write-Log ("Install set complete: {0} items | OK={1} | Manual/Built-in={2} | Failed/Skipped={3} | Total elapsed={4:n1}s" -f $Items.Count, $successCount, $manualCount, $failCount, $setTimer.Elapsed.TotalSeconds) "OK"
    Write-Log "Results written to $Script:ResultPath" "OK"
}

function Show-CategoryMenu {
    param([pscustomobject[]]$Manifest)

    $categories = $Manifest | Group-Object Category | Sort-Object Name
    Write-Host ""
    Write-Host "Windows Engineering Workstation Bootstrapper" -ForegroundColor Cyan
    Write-Host "Manifest items: $($Manifest.Count)"
    Write-Host "Log: $Script:LogPath"
    Write-Host ""
    Write-Host "[1] Install everything mapped + fuzzy/manual handling"
    Write-Host "[2] Install exact mapped packages only"
    Write-Host "[3] Install by category"
    Write-Host "[4] Run fuzzy search audit only"
    Write-Host "[5] Export manual/unmapped queue"
    Write-Host "[6] Dry-run full manifest"
    Write-Host "[Q] Quit"
    return Read-Host "Select option"
}

function Export-ManualQueue {
    param([pscustomobject[]]$Manifest)
    $path = Join-Path $PSScriptRoot ("manual_review_queue_{0}.csv" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
    $Manifest |
        Where-Object { $_.InstallMethod -in @("manual_or_builtin","fuzzy_package_search") } |
        Select-Object Category, Tool, Purpose, "Primary Use Case", InstallMethod, PackageName |
        Export-Csv -Path $path -NoTypeInformation
    Write-Log "Manual/unmapped queue exported: $path" "OK"
}

function Invoke-FuzzyAudit {
    param([pscustomobject[]]$Manifest)
    $path = Join-Path $PSScriptRoot ("fuzzy_package_audit_{0}.csv" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
    $audit = @()
    foreach ($item in $Manifest) {
        Write-Log "Fuzzy audit search: $($item.Tool)"
        $candidates = Search-PackageCandidates -ToolName $item.Tool -Limit 5
        if ($candidates.Count -eq 0) {
            $audit += [pscustomobject]@{ Category=$item.Category; Tool=$item.Tool; Source=""; Name=""; Id=""; Version=""; Score=0 }
        } else {
            foreach ($c in $candidates) {
                $audit += [pscustomobject]@{ Category=$item.Category; Tool=$item.Tool; Source=$c.Source; Name=$c.Name; Id=$c.Id; Version=$c.Version; Score=$c.Score }
            }
        }
    }
    $audit | Export-Csv -Path $path -NoTypeInformation
    Write-Log "Fuzzy package audit exported: $path" "OK"
}

function Start-Menu {
    Initialize-Environment
    $manifest = @(Get-Manifest)

    if ($NonInteractive) {
        Invoke-InstallSet -Items $manifest -Label "noninteractive-full"
        return
    }

    while ($true) {
        $choice = Show-CategoryMenu -Manifest $manifest
        switch -Regex ($choice) {
            '^1$' {
                Invoke-InstallSet -Items $manifest -Label "full"
            }
            '^2$' {
                $items = $manifest | Where-Object { @("manual_or_builtin","fuzzy_package_search") -notcontains $_.InstallMethod }
                Invoke-InstallSet -Items $items -Label "exact-mapped-only"
            }
            '^3$' {
                $categories = @($manifest | Group-Object Category | Sort-Object Name)
                for ($i=0; $i -lt $categories.Count; $i++) {
                    Write-Host ("[{0}] {1} ({2})" -f ($i+1), $categories[$i].Name, $categories[$i].Count)
                }
                $catChoice = Read-Host "Select category"
                if ($catChoice -match '^\d+$') {
                    $idx = [int]$catChoice - 1
                    if ($idx -ge 0 -and $idx -lt $categories.Count) {
                        Invoke-InstallSet -Items @($categories[$idx].Group) -Label $categories[$idx].Name
                    }
                }
            }
            '^4$' {
                Invoke-FuzzyAudit -Manifest $manifest
            }
            '^5$' {
                Export-ManualQueue -Manifest $manifest
            }
            '^6$' {
                $oldDry = $DryRun
                $DryRun = $true
                Invoke-InstallSet -Items $manifest -Label "dry-run-full"
                $DryRun = $oldDry
            }
            '^[qQ]$' {
                Write-Log "Exiting."
                break
            }
            default {
                Write-Host "Invalid selection."
            }
        }
        if ($choice -match '^[qQ]$') { break }
    }
}

Start-Menu
