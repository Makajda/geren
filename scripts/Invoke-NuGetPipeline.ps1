param(
    [string]$Configuration = "Release",
    [string]$OutputDir = "artifacts/nuget",
    [string]$Version = "",
    [switch]$EnablePackageAnalysis,
    [switch]$NoBuild,
    [string]$RestoreConfigFile = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$env:DOTNET_CLI_UI_LANGUAGE = "en-US"

function Get-EvaluatedMsBuildProperty {
    param(
        [Parameter(Mandatory)]
        [string]$ProjectPath,

        [Parameter(Mandatory)]
        [string]$PropertyName
    )

    $value = (& dotnet msbuild $ProjectPath "-getProperty:$PropertyName" -nologo 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to evaluate MSBuild property '$PropertyName' for '$ProjectPath'."
    }

    return $value
}

function Get-ProjectPackageMetadata {
    param(
        [Parameter(Mandatory)]
        [string]$ProjectPath
    )

    $packageId = Get-EvaluatedMsBuildProperty -ProjectPath $ProjectPath -PropertyName "PackageId"
    if ([string]::IsNullOrWhiteSpace($packageId)) {
        throw "Project '$ProjectPath' does not define PackageId."
    }

    $targetFramework = Get-EvaluatedMsBuildProperty -ProjectPath $ProjectPath -PropertyName "TargetFramework"
    if ([string]::IsNullOrWhiteSpace($targetFramework)) {
        $targetFrameworks = Get-EvaluatedMsBuildProperty -ProjectPath $ProjectPath -PropertyName "TargetFrameworks"
        if (-not [string]::IsNullOrWhiteSpace($targetFrameworks)) {
            $first = $targetFrameworks.Split(";", [System.StringSplitOptions]::RemoveEmptyEntries) | Select-Object -First 1
            if (-not [string]::IsNullOrWhiteSpace($first)) {
                $targetFramework = $first.Trim()
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($targetFramework)) {
        throw "Project '$ProjectPath' does not evaluate TargetFramework or TargetFrameworks."
    }

    [pscustomobject]@{
        ProjectPath     = $ProjectPath
        PackageId       = $packageId
        TargetFramework = $targetFramework
    }
}

function Get-LatestPackageForId {
    param(
        [Parameter(Mandatory)]
        [string]$PackageId,

        [Parameter(Mandatory)]
        [string]$PackageDirectory
    )

    $package = Get-ChildItem -Path $PackageDirectory -Filter *.nupkg |
        Where-Object {
            $_.Name -notlike "*.symbols.nupkg" -and
            $_.BaseName.StartsWith("$PackageId.", [System.StringComparison]::OrdinalIgnoreCase)
        } |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1

    if ($null -eq $package) {
        throw "Package '$PackageId' was not produced in '$PackageDirectory'."
    }

    return $package
}

function Test-PackageEntries {
    param(
        [Parameter(Mandatory)]
        [string]$PackagePath,

        [Parameter(Mandatory)]
        [string]$PackageId,

        [Parameter(Mandatory)]
        [string[]]$RequiredEntries
    )

    Write-Host "Validating package '$PackageId': $PackagePath"

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })

        $missingEntries = @()
        foreach ($entry in $RequiredEntries) {
            if (-not ($entries -contains $entry)) {
                $missingEntries += $entry
            }
        }

        if ($missingEntries.Count -gt 0) {
            throw "Package '$PackageId' is missing required entries: $($missingEntries -join ', ')"
        }

        Write-Host "Validated entries:"
        $RequiredEntries | Sort-Object | ForEach-Object { Write-Host "  - $_" }
    }
    finally {
        $archive.Dispose()
    }
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

$resolvedRestoreConfigFile = ""
if (-not [string]::IsNullOrWhiteSpace($RestoreConfigFile)) {
    if ([System.IO.Path]::IsPathRooted($RestoreConfigFile)) {
        $resolvedRestoreConfigFile = $RestoreConfigFile
    }
    else {
        $resolvedRestoreConfigFile = Join-Path $repoRoot $RestoreConfigFile
    }

    if (-not (Test-Path -LiteralPath $resolvedRestoreConfigFile)) {
        throw "RestoreConfigFile '$resolvedRestoreConfigFile' does not exist."
    }
}

if ([System.IO.Path]::IsPathRooted($OutputDir)) {
    $resolvedOutputDir = $OutputDir
}
else {
    $resolvedOutputDir = Join-Path $repoRoot $OutputDir
}

New-Item -ItemType Directory -Path $resolvedOutputDir -Force | Out-Null

$clientMeta   = Get-ProjectPackageMetadata -ProjectPath (Join-Path $repoRoot "src/Geren.Client/Geren.Client.csproj")
$serverMeta   = Get-ProjectPackageMetadata -ProjectPath (Join-Path $repoRoot "src/Geren.OpenApi.Server/Geren.OpenApi.Server.csproj")
$exporterMeta = Get-ProjectPackageMetadata -ProjectPath (Join-Path $repoRoot "src/Geren.Server.Exporter/Geren.Server.Exporter.csproj")

$packages = @(
    [pscustomobject]@{
        Metadata = $clientMeta
        RequiredEntries = @(
            "lib/$($clientMeta.TargetFramework)/Geren.Client.dll",
            "analyzers/dotnet/cs/Geren.Client.Generator.dll",
            "analyzers/dotnet/cs/Microsoft.OpenApi.dll",
            "build/Geren.OpenApiClientGenerator.props",
            "buildTransitive/Geren.OpenApiClientGenerator.props",
            "README.md",
            "LICENSE.txt"
        )
    },
    [pscustomobject]@{
        Metadata = $serverMeta
        RequiredEntries = @(
            "lib/$($serverMeta.TargetFramework)/Geren.OpenApi.Server.dll",
            "README.md",
            "LICENSE.txt"
        )
    },
    [pscustomobject]@{
        Metadata = $exporterMeta
        RequiredEntries = @(
            "tools/$($exporterMeta.TargetFramework)/any/DotnetToolSettings.xml",
            "tools/$($exporterMeta.TargetFramework)/any/Geren.Server.Exporter.dll",
            "tools/$($exporterMeta.TargetFramework)/any/Geren.Server.Exporter.deps.json",
            "tools/$($exporterMeta.TargetFramework)/any/Geren.Server.Exporter.runtimeconfig.json",
            "README.md",
            "LICENSE.txt"
        )
    }
)

foreach ($package in $packages) {
    $metadata = $package.Metadata
    if (-not $NoBuild) {
        $buildArgs = @(
            "build", $metadata.ProjectPath,
            "-c", $Configuration,
            "-nologo",
            "-p:ContinuousIntegrationBuild=true",
            "-p:IsPackable=true"
        )

        if (-not [string]::IsNullOrWhiteSpace($resolvedRestoreConfigFile)) {
            $buildArgs += "-p:RestoreConfigFile=$resolvedRestoreConfigFile"
        }

        if (-not [string]::IsNullOrWhiteSpace($Version)) {
            $buildArgs += "-p:Version=$Version"
        }

        Write-Host "Building '$($metadata.PackageId)' ($($metadata.TargetFramework)) from '$($metadata.ProjectPath)'..."
        & dotnet @buildArgs
        if ($LASTEXITCODE -ne 0) {
            throw "dotnet build failed for '$($metadata.PackageId)' with exit code $LASTEXITCODE."
        }
    }

    $packArgs = @(
        "pack", $metadata.ProjectPath,
        "-c", $Configuration,
        "-o", $resolvedOutputDir,
        "-nologo",
        "-p:ContinuousIntegrationBuild=true",
        "-p:IsPackable=true"
    )

    if (-not [string]::IsNullOrWhiteSpace($resolvedRestoreConfigFile)) {
        $packArgs += "-p:RestoreConfigFile=$resolvedRestoreConfigFile"
    }

    if ($NoBuild) {
        $packArgs += "--no-build"
    }

    if (-not [string]::IsNullOrWhiteSpace($Version)) {
        $packArgs += "-p:Version=$Version"
    }

    if ($EnablePackageAnalysis) {
        $packArgs += "-p:NoPackageAnalysis=false"
        $packArgs += "-p:TreatWarningsAsErrors=true"
        $packArgs += "-p:WarningsNotAsErrors=NU5128"
    }

    Write-Host "Packing '$($metadata.PackageId)' from '$($metadata.ProjectPath)'..."
    & dotnet @packArgs
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet pack failed for '$($metadata.PackageId)' with exit code $LASTEXITCODE."
    }
}

foreach ($package in $packages) {
    $metadata = $package.Metadata
    $packageFile = Get-LatestPackageForId -PackageId $metadata.PackageId -PackageDirectory $resolvedOutputDir

    Test-PackageEntries `
        -PackagePath $packageFile.FullName `
        -PackageId $metadata.PackageId `
        -RequiredEntries $package.RequiredEntries
}

Write-Host "NuGet pipeline completed successfully."
