[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)]
    [ValidateSet('Release','Debug')]
    [string]$configuration,
    # The self-contained tests run on every Debug build. This switch runs them in Release
    # too, and additionally runs the suites that need live databases.
    [switch]$RunTests = $false
)

# How to run:
# .\build.ps1
# or
# .\build.ps1 -configuration Debug

$ErrorActionPreference = "Stop"

$scriptpath = $MyInvocation.MyCommand.Path
$dir = Split-Path $scriptpath
Push-Location $dir

try {

if (-not $PSBoundParameters.ContainsKey('configuration'))
{
	# release.snk is gitignored, so only a maintainer who holds the signing key has it -
	# for them Release is the sensible default, and a fresh clone gets Debug.
	if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
}
Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

# Functions only - nothing happens on dot-source. See build-common.ps1.
. $PSScriptRoot\build-common.ps1

$buildEnv = Get-BuildEnvironment
Write-BuildEnvironment $buildEnv

# Which frameworks to build. Release forces every in-support release and throws if the
# machine can't cover them; Debug just uses whatever is installed.
# The packages carry a netstandard2.0 leg as their compatibility floor; the test projects
# don't need one, since they only ever run on this machine.
$packagesTargetFrameworks = Get-TargetFrameworks -Configuration $configuration -BuildEnvironment $buildEnv -IncludeNetFramework -IncludeNetStandard -IncludeCompatibilityReleases
$testsTargetFrameworks    = Get-TargetFrameworks -Configuration $configuration -BuildEnvironment $buildEnv -IncludeNetFramework -IncludeCompatibilityReleases -RequireRuntimeForCompatibility
Write-Host "Target frameworks - packages: $packagesTargetFrameworks" -ForegroundColor Yellow
Write-Host "Target frameworks - tests   : $testsTargetFrameworks" -ForegroundColor Yellow

# The four packable projects. The two StrongName ones have no sources of their own - they
# glob-include ..\InterpolatedSql\**\*.cs and sign the result - so they must be packed with
# the same framework list as their unsigned twins.
$packableProjects = @(
    "InterpolatedSql\InterpolatedSql.csproj"
    "InterpolatedSql.StrongName\InterpolatedSql.StrongName.csproj"
    "InterpolatedSql.Dapper\InterpolatedSql.Dapper.csproj"
    "InterpolatedSql.Dapper.StrongName\InterpolatedSql.Dapper.StrongName.csproj"
)

# InterpolatedSql.Tests is self-contained (it only asserts the generated SQL), so it runs
# on every build. InterpolatedSql.Dapper.Tests executes real queries against live MSSQL,
# PostgreSQL and MySQL instances, so it is opt-in: without those databases it fails for
# reasons that have nothing to do with the code being built.
# See InterpolatedSql.Dapper.Tests\README.md for how to set them up.
$testProjects = @(
    "InterpolatedSql.Tests\InterpolatedSql.Tests.csproj"
)
$databaseTestProjects = @(
    "InterpolatedSql.Dapper.Tests\InterpolatedSql.Dapper.Tests.csproj"
)


# ---------------------------------------------------------------------------- clean ----

Remove-Item -Recurse -Force -ErrorAction Ignore ".\packages-local"
# The locally built packages are consumed from packages-local, so the globally cached
# copies of the same version have to go or NuGet keeps serving the stale ones.
Remove-Item -Recurse -Force -ErrorAction Ignore "$env:HOMEDRIVE$env:HOMEPATH\.nuget\packages\interpolatedsql"
Remove-Item -Recurse -Force -ErrorAction Ignore "$env:HOMEDRIVE$env:HOMEPATH\.nuget\packages\interpolatedsql.strongname"
Remove-Item -Recurse -Force -ErrorAction Ignore "$env:HOMEDRIVE$env:HOMEPATH\.nuget\packages\interpolatedsql.dapper"
Remove-Item -Recurse -Force -ErrorAction Ignore "$env:HOMEDRIVE$env:HOMEPATH\.nuget\packages\interpolatedsql.dapper.strongname"

New-Item -ItemType Directory -Force -Path ".\packages-local" | Out-Null

# When target frameworks are added or removed 'dotnet clean' can fail (it cleans the
# frameworks the project file declares now, not the ones the previous build produced), so
# wipe the output trees directly instead of relying on it.
Get-ChildItem .\ -Recurse | Where-Object { $_.FullName -CMatch ".*\\bin$" -and $_.PSIsContainer } | Remove-Item -Recurse -Force -ErrorAction Ignore
Get-ChildItem .\ -Recurse | Where-Object { $_.FullName -CMatch ".*\\obj$" -and $_.PSIsContainer } | Remove-Item -Recurse -Force -ErrorAction Ignore


# ---------------------------------------------------------------------------- pack ----

foreach ($project in $packableProjects) {
    Write-Host "Building and packing $project ..." -ForegroundColor Cyan

    # Restore in its own invocation: MSBuild evaluates a project before Restore writes
    # project.assets.json, so combining /t:Restore with /t:Build in one invocation can
    # build against a stale evaluation.
    Invoke-DotnetRestore -Project $project `
                         -Configuration $configuration `
                         -TargetFrameworks $packagesTargetFrameworks `
                         -BuildEnvironment $buildEnv

    Invoke-MSBuildProject -Project $project `
                          -Arguments @(
                              "/t:Build"
                              "/t:Pack"
                              "/p:PackageOutputPath=..\packages-local\"
                              "/p:Configuration=$configuration"
                              "/p:IncludeSymbols=true"
                              "/p:SymbolPackageFormat=snupkg"
                              "/verbosity:minimal"
                              "/p:ContinuousIntegrationBuild=true"
                          ) `
                          -TargetFrameworks $packagesTargetFrameworks `
                          -BuildEnvironment $buildEnv
}


# ---------------------------------------------------------------------------- tests ----

if ($RunTests -or $configuration -eq "Debug")
{
    $projectsToTest = $testProjects
    if ($RunTests) { $projectsToTest = $testProjects + $databaseTestProjects }
    else { Write-Host "Skipping $($databaseTestProjects -join ', ') (needs live databases - pass -RunTests)." -ForegroundColor Yellow }

    foreach ($project in $projectsToTest) {
        Write-Host "Building and testing $project ..." -ForegroundColor Cyan

        # Restore, build and test must all agree on the framework list, otherwise the build
        # fails with NETSDK1005 "Assets file doesn't have a target for ...".
        Invoke-DotnetRestore -Project $project `
                             -Configuration $configuration `
                             -TargetFrameworks $testsTargetFrameworks `
                             -BuildEnvironment $buildEnv

        Invoke-MSBuildProject -Project $project `
                              -Arguments @("/t:Build", "/p:Configuration=$configuration", "/verbosity:minimal") `
                              -TargetFrameworks $testsTargetFrameworks `
                              -BuildEnvironment $buildEnv

        Invoke-DotnetTestProject -Project $project `
                                 -Configuration $configuration `
                                 -TargetFrameworks $testsTargetFrameworks
    }
}

Write-Host "Build finished ($configuration)." -ForegroundColor Green

} finally {
    Pop-Location
}
