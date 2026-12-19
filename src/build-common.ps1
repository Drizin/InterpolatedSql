# Shared helpers for build.ps1.
#
# This file defines FUNCTIONS ONLY - dot-sourcing it must have no side effects:
#
#     . $PSScriptRoot\build-common.ps1
#     $buildEnv = Get-BuildEnvironment
#
# and then pass $buildEnv explicitly to whatever needs it.


# .NET releases that are still in support. Release builds must cover ALL of them and fail
# if any is missing locally - we don't want to silently publish a package that covers less.
# Keep up to date as releases ship and reach end-of-life. Out of support: net5.0 (May 2022),
# net7.0 (May 2024), net6.0 (Nov 2024), net9.0 (May 2026), net8.0 (Nov 2026).
$script:ActiveDotnetReleases = @(10, 11)

# .NET releases that are no longer in support but still get a package leg, so that consumers
# on them keep the InterpolatedStringHandler code path instead of silently falling back to
# the netstandard2.0 (regex-parsing) leg. net8.0 is here because it is the last LTS before
# .NET 10 and is still widely deployed - Dapper, Serilog, Polly, Autofac and NUnit all still
# ship a net8.0 leg. These are COMPATIBILITY legs: they are built and packed, but unlike
# ActiveDotnetReleases no runtime is required for them (the targeting pack comes from NuGet)
# and nothing is tested on them.
$script:CompatibilityDotnetReleases = @(8)
# Oldest .NET Framework release we accept. 4.7.2 is the oldest still in support - 4.6.2
# goes out of support on 12 Jan 2027. Its release key is 461808 on the Windows 10 April
# 2018 Update and 461814 everywhere else, so take the lower one. net472 is the
# compatibility leg of the packages - it is what consumers still on .NET Framework get.
$script:MinimumNetFrameworkRelease = 461808
$script:NetFrameworkTargetFramework = 'net472'

# netstandard2.0 is the floor of the published packages: it is what a consumer runtime
# without a dedicated leg falls back to. It also compiles the non-InterpolatedStringHandler
# code path (everything under #if !NET6_0_OR_GREATER), so dropping it would stop half of
# the parser from being compiled at all.
$script:NetStandardTargetFramework = 'netstandard2.0'


function Get-BuildEnvironment {
<#
.SYNOPSIS
    Probes the machine once and returns everything build.ps1 needs to know about it.
.DESCRIPTION
    Returns an object describing the installed .NET SDKs/runtimes, .NET Framework support,
    and whether a Visual Studio MSBuild is available as a fallback. Pure - changes nothing.
#>
    [CmdletBinding()]
    param()

    $sdkMajors = @()
    $runtimeMajors = @()
    $dotnetCommand = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($dotnetCommand) {
        # "11.0.101 [C:\Program Files\dotnet\sdk]" -> 11
        $sdkMajors = @(
            & dotnet --list-sdks |
            ForEach-Object { [int](($_ -split '\.')[0]) } |
            Sort-Object -Unique -Descending
        )
        # "Microsoft.NETCore.App 11.0.1 [C:\Program Files\dotnet\shared\...]" -> 11
        # Runtimes, not SDKs: targeting packs for other releases are restored from NuGet,
        # but a runtime has to be present for that leg's tests to actually run.
        $runtimeMajors = @(
            & dotnet --list-runtimes |
            Where-Object { $_ -like 'Microsoft.NETCore.App *' } |
            ForEach-Object { [int]((($_ -split '\s+')[1] -split '\.')[0]) } |
            Sort-Object -Unique -Descending
        )
    }

    $hasNetFramework = [bool](
        Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP' -Recurse -ErrorAction SilentlyContinue |
        Get-ItemProperty -Name Version, Release -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -eq 'Full' -and $_.Release -ge $script:MinimumNetFrameworkRelease }
    )

    # Running net472 needs the framework; *building* it also needs reference assemblies.
    # Those ship with Visual Studio and with the standalone targeting pack, and without
    # them neither 'dotnet msbuild' nor msbuild.exe can compile the net472 leg.
    $netFrameworkRefPath = "${Env:ProgramFiles(x86)}\Reference Assemblies\Microsoft\Framework\.NETFramework\v4.7.2"
    $canBuildNetFramework = $hasNetFramework -and (Test-Path $netFrameworkRefPath)

    [pscustomobject]@{
        HasDotnet              = [bool]$dotnetCommand
        DotnetSdkMajors        = $sdkMajors
        DotnetRuntimeMajors    = $runtimeMajors
        NewestDotnetRuntime    = $(if ($runtimeMajors.Count -gt 0) { $runtimeMajors[0] } else { $null })
        HasNetFramework        = $hasNetFramework
        CanBuildNetFramework   = $canBuildNetFramework
        VsMSBuildPath          = Find-VisualStudioMSBuild
        ActiveDotnetReleases   = $script:ActiveDotnetReleases
    } | Add-Member -MemberType ScriptProperty -Name HasVsMSBuild -Value { [bool]$this.VsMSBuildPath } -PassThru
}


function Find-VisualStudioMSBuild {
<#
.SYNOPSIS
    Locates Visual Studio's msbuild.exe, or returns $null when only the .NET SDK is present.
.DESCRIPTION
    Every project in this repo is SDK-style, so this is only a FALLBACK for machines that
    have Visual Studio but no 'dotnet' on PATH. Probes the usual install locations, then
    asks vswhere about non-default ones.
#>
    [CmdletBinding()]
    param()

    $candidates = @(
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Enterprise\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Professional\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Community\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\BuildTools\MSBuild\Current\Bin\msbuild.exe"
    )
    $found = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($found) { return $found }

    # -requires Microsoft.Component.MSBuild keeps us from picking up shells that register
    # as a VS instance without shipping MSBuild (SQL Server Management Studio, for example).
    $vswhere = "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $found = & $vswhere -latest -products * -requires Microsoft.Component.MSBuild `
                            -find "MSBuild\**\Bin\MSBuild.exe" |
                 Where-Object { $_ -notmatch '\\amd64\\' } |
                 Select-Object -First 1
        if ($found) { return $found }
    }
    return $null
}


function Write-BuildEnvironment {
<#
.SYNOPSIS
    Prints what Get-BuildEnvironment found, so a failed build is diagnosable from its log.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$BuildEnvironment)

    Write-Host "Build environment:" -ForegroundColor Cyan
    Write-Host ("  .NET SDKs           : " + $(if ($BuildEnvironment.DotnetSdkMajors) { $BuildEnvironment.DotnetSdkMajors -join ', ' } else { '(none)' }))
    Write-Host ("  .NET runtimes       : " + $(if ($BuildEnvironment.DotnetRuntimeMajors) { $BuildEnvironment.DotnetRuntimeMajors -join ', ' } else { '(none)' }))
    Write-Host ("  .NET Framework 4.7.2: " + $(if ($BuildEnvironment.CanBuildNetFramework) { 'yes (can build net472)' } elseif ($BuildEnvironment.HasNetFramework) { 'runtime only - no reference assemblies' } else { 'no' }))
    if ($BuildEnvironment.HasDotnet) {
        Write-Host "  Build engine        : dotnet msbuild"
    } elseif ($BuildEnvironment.HasVsMSBuild) {
        Write-Host ("  Build engine        : " + $BuildEnvironment.VsMSBuildPath + " (no 'dotnet' found)") -ForegroundColor Yellow
    } else {
        Write-Host "  Build engine        : NONE - install the .NET SDK" -ForegroundColor Red
    }
}


function Get-TargetFrameworks {
<#
.SYNOPSIS
    Works out which target frameworks to build, from the machine and the configuration.
.DESCRIPTION
    Release FORCES every in-support release (ActiveDotnetReleases) and throws if any is
    missing, so a release build can never quietly cover less than it should.
    Debug is best-effort: it uses the newest runtime present and never throws for a
    missing release.
    -IncludeNetFramework adds the net472 leg; in Release that is required, in Debug it is
    included only when the machine can build it.
    -IncludeNetStandard adds the netstandard2.0 leg, which the published packages need as
    their fallback floor (see $script:NetStandardTargetFramework above).
    -IncludeCompatibilityReleases adds the out-of-support-but-still-packed legs (see
    $script:CompatibilityDotnetReleases above). Release only - in Debug the newest runtime
    already compiles the same code path.
    -RequireRuntimeForCompatibility drops any compatibility leg whose runtime is not
    installed. Packages only need a targeting pack to be BUILT, but a test project has to
    RUN what it builds, so the test list is filtered and a machine without the net8.0
    runtime simply tests one leg fewer instead of failing.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Debug','Release')][string]$Configuration,
        [Parameter(Mandatory)]$BuildEnvironment,
        [switch]$IncludeNetFramework,
        [switch]$IncludeNetStandard,
        [switch]$IncludeCompatibilityReleases,
        [switch]$RequireRuntimeForCompatibility
    )

    $frameworks = @()
    # Oldest first, matching how the monikers are normally written.
    if ($IncludeNetStandard) { $frameworks += $script:NetStandardTargetFramework }

    if ($Configuration -eq 'Release') {
        $missing = @($BuildEnvironment.ActiveDotnetReleases | Where-Object { $BuildEnvironment.DotnetRuntimeMajors -notcontains $_ })
        if ($missing) {
            throw ("Release builds must cover .NET " + ($BuildEnvironment.ActiveDotnetReleases -join ', ') +
                   " but this machine has no .NET " + ($missing -join ', ') + " runtime. " +
                   "Install it from https://dotnet.microsoft.com/download, or edit the ActiveDotnetReleases list in build-common.ps1.")
        }
        if ($IncludeNetFramework -and -not $BuildEnvironment.CanBuildNetFramework) {
            throw ("Release builds must cover " + $script:NetFrameworkTargetFramework + " but this machine cannot build it. " +
                   "Install the .NET Framework 4.7.2 targeting pack (or Visual Studio) and retry.")
        }
        if ($IncludeNetFramework) { $frameworks += $script:NetFrameworkTargetFramework }
        if ($IncludeCompatibilityReleases) {
            $compatibility = $script:CompatibilityDotnetReleases
            if ($RequireRuntimeForCompatibility) {
                $compatibility = @($compatibility | Where-Object { $BuildEnvironment.DotnetRuntimeMajors -contains $_ })
            }
            $frameworks += @($compatibility | Sort-Object | ForEach-Object { "net$_.0" })
        }
        $frameworks += @($BuildEnvironment.ActiveDotnetReleases | Sort-Object | ForEach-Object { "net$_.0" })
    }
    else {
        if ($IncludeNetFramework -and $BuildEnvironment.CanBuildNetFramework) { $frameworks += $script:NetFrameworkTargetFramework }
        if ($BuildEnvironment.NewestDotnetRuntime) {
            $frameworks += "net$($BuildEnvironment.NewestDotnetRuntime).0"
        }
        if (-not ($frameworks | Where-Object { $_ -ne $script:NetStandardTargetFramework })) {
            throw "Can't find .NET or .NET Framework on this machine."
        }
    }

    # The ".0" above is not optional: NuGet reads a bare two-digit "net10" as
    # .NETFramework 1.0 (the legacy net11/net20/net45 spelling), so .NET 10+ monikers
    # must be written "net10.0" or restore fails with NU1202.
    return ($frameworks -join ';')
}


function Invoke-DotnetRestore {
<#
.SYNOPSIS
    Restores one project (or solution) for a specific configuration, and throws if it fails.
.DESCRIPTION
    Restore, build and test must all agree on the framework list, otherwise the build fails
    with NETSDK1005 "Assets file doesn't have a target for ...". That is why
    -TargetFrameworks is threaded through all three of these helpers.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Configuration,
        [string]$TargetFrameworks,
        $BuildEnvironment
    )

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        if (-not $BuildEnvironment -or $BuildEnvironment.HasDotnet) {
            & dotnet restore $Project "/p:Configuration=$Configuration"
        } else {
            & $BuildEnvironment.VsMSBuildPath $Project /t:Restore "/p:Configuration=$Configuration" /verbosity:minimal
        }
        if ($LASTEXITCODE -ne 0) {
            throw "Restore of '$Project' failed with exit code $LASTEXITCODE."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}


function Invoke-MSBuildProject {
<#
.SYNOPSIS
    Builds one project, preferring 'dotnet msbuild', and throws if it fails.
.DESCRIPTION
    Engine 'Auto' (the default) uses 'dotnet msbuild' whenever a .NET SDK is installed and
    falls back to Visual Studio's msbuild.exe only when 'dotnet' is missing. Every project
    in this repo is SDK-style, so nothing here *requires* msbuild.exe - pass
    -Engine VisualStudio explicitly if a future non-SDK project ever does.

    Always throws on a non-zero exit code. Callers must NOT rely on the automatic variable
    for the last command's success - it does not propagate out of a script block or reliably
    out of a wrapper function, so the old 'if (! $?) { throw "msbuild failed" }' idiom could
    silently pass over a failed project.

    -TargetFrameworks is applied as an ENVIRONMENT property rather than /p:. MSBuild's
    command line treats ';' inside /p: as a property separator (/p:A=1;B=2), so a list
    value has to be quoted for MSBuild's own parser, and that quoting is not portable:
      - /p:TargetFrameworks="net10.0;net11.0" works with Visual Studio's msbuild.exe, but
        the 'dotnet' muxer normalises the quotes away before MSBuild sees them and the
        second framework is read as a switch ("MSB1006: Property is not valid"). Windows
        PowerShell 5.1 and PowerShell 7 also quote differently, so it fails for only some.
      - /p:TargetFrameworks=net10.0%3Bnet11.0 escapes past the parser but makes the
        semicolon literal, so TargetFrameworks stops being a list and the inner build
        fails with NETSDK1046.
    An environment property skips the command-line parser entirely and behaves the same
    for msbuild.exe and 'dotnet msbuild', in both shells. The csprojs declare their
    TargetFrameworks with Condition="'$(TargetFrameworks)' == ''" so this value wins.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [string[]]$Arguments = @(),
        [ValidateSet('Auto','Dotnet','VisualStudio')][string]$Engine = 'Auto',
        [string]$TargetFrameworks,
        $BuildEnvironment
    )

    if (-not $BuildEnvironment) { $BuildEnvironment = Get-BuildEnvironment }

    $useDotnet = switch ($Engine) {
        'Dotnet'       { $true }
        'VisualStudio' { $false }
        default        { [bool]$BuildEnvironment.HasDotnet }   # Auto: dotnet first
    }

    if ($useDotnet) {
        if (-not $BuildEnvironment.HasDotnet) {
            throw "Project '$Project' was asked to build with 'dotnet msbuild', which is not installed."
        }
        $invoke = { & dotnet msbuild $Project @Arguments }
    } else {
        if (-not $BuildEnvironment.HasVsMSBuild) {
            throw "Project '$Project' needs MSBuild, but neither 'dotnet' nor a Visual Studio msbuild.exe was found. Install the .NET SDK from https://dotnet.microsoft.com/download."
        }
        $exe = $BuildEnvironment.VsMSBuildPath
        $invoke = { & $exe $Project @Arguments }
    }

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        & $invoke
        if ($LASTEXITCODE -ne 0) {
            throw "Build of '$Project' failed with exit code $LASTEXITCODE."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}


function Invoke-DotnetTestProject {
<#
.SYNOPSIS
    Runs 'dotnet test' for one project and throws when tests fail.
.DESCRIPTION
    'dotnet test' reports failures through its exit code only. $ErrorActionPreference does
    not apply to native exit codes, so without this check build.ps1 reported success while
    tests were failing.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Configuration,
        [string]$TargetFrameworks
    )

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        & dotnet test --configuration $Configuration $Project
        if ($LASTEXITCODE -ne 0) {
            throw "Tests failed in '$Project' (exit code $LASTEXITCODE)."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}
