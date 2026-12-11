#!/usr/bin/env pwsh
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$CertificatePath,
    [string[]]$Source = @(),
    [switch]$AllowUntrustedRoot,
    [switch]$RunTests,
    [switch]$InstallInGlobalCache,
    [ValidateSet('debug-signed', 'debug-unsigned')]
    [string]$GlobalCacheVariant = 'debug-unsigned'
)

$ErrorActionPreference = "Stop"

$dir = $PSScriptRoot
$packagesDirectory = Join-Path $dir "packages-local"
$certificate = (Resolve-Path -LiteralPath $CertificatePath).Path
$previousSignAssembly = $env:CODEGENCS_SIGN_ASSEMBLIES
. (Join-Path $dir "build-include.ps1") -Source $Source

$projectPaths = @(
    "Core/CodegenCS/CodegenCS.Core.csproj",
    "Core/CodegenCS.Models/CodegenCS.Models.csproj",
    "Core/CodegenCS.Runtime/CodegenCS.Runtime.csproj",
    "Core/CodegenCS.DotNet/CodegenCS.DotNet.csproj",
    "Models/CodegenCS.Models.DbSchema/CodegenCS.Models.DbSchema.csproj",
    "Models/CodegenCS.Models.NSwagAdapter/CodegenCS.Models.NSwagAdapter.csproj",
    "Tools/dotnet-codegencs/dotnet-codegencs.csproj",
    "SourceGenerator/CodegenCS.SourceGenerator/CodegenCS.SourceGenerator.csproj",
    "MSBuild/CodegenCS.MSBuild/CodegenCS.MSBuild.csproj"
)

if (-not (Test-Path -LiteralPath (Join-Path $dir "debug.snk") -PathType Leaf)) {
    throw "The Debug strong-name key 'debug.snk' is required to build the signed debug packages."
}

$projects = foreach ($projectPath in $projectPaths) {
    $path = Join-Path $dir $projectPath
    [xml]$project = Get-Content -LiteralPath $path -Raw
    $packageIdNode = $project.SelectSingleNode("//*[local-name()='PackageId']")
    $versionNode = $project.SelectSingleNode("//*[local-name()='Version']")
    $packageId = if ($packageIdNode) { $packageIdNode.InnerText } else { [IO.Path]::GetFileNameWithoutExtension($path) }
    if (-not $versionNode) {
        throw "Could not read the package version from '$projectPath'."
    }
    [pscustomobject]@{
        Id = $packageId
        Version = $versionNode.InnerText
    }
}

$buildArguments = @("-Configuration", "Debug")
if ($Source.Count -gt 0) {
    $buildArguments += @("-Source") + $Source
}
if ($RunTests) {
    $buildArguments += "-RunTests"
}

function Install-LocalDebugPackagesIntoGlobalCache {
    $variantDirectory = Join-Path $packagesDirectory $GlobalCacheVariant
    $globalPackagesDirectory = Get-NuGetGlobalPackagesFolder
    $temporaryDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("codegencs-cache-restore-" + [guid]::NewGuid())
    $temporaryFeed = Join-Path $temporaryDirectory "feed"
    $sourceList = @($temporaryFeed)
    if ($global:nugetSourcePath.Count -gt 0) {
        $sourceList += $global:nugetSourcePath
    } else {
        $sourceList += "https://api.nuget.org/v3/index.json"
    }
    $sourceList = @($sourceList | Select-Object -Unique)
    $sourceArguments = @(
        foreach ($source in $sourceList) {
            "--source"
            $source
        }
    )
    $packageReferences = @(
        foreach ($projectInfo in $projects | Where-Object { $_.Id -ne "dotnet-codegencs" }) {
            $escapedId = [System.Security.SecurityElement]::Escape($projectInfo.Id)
            $escapedVersion = [System.Security.SecurityElement]::Escape($projectInfo.Version)
            "    <PackageReference Include=`"$escapedId`" Version=`"$escapedVersion`" />"
        }
    )
    $toolPackage = $projects | Where-Object { $_.Id -eq "dotnet-codegencs" } | Select-Object -First 1
    $escapedToolId = [System.Security.SecurityElement]::Escape($toolPackage.Id)
    $toolPackageDownload = "    <PackageDownload Include=`"$escapedToolId`" Version=`"[$($toolPackage.Version)]`" />"
    $cacheProjectContents = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
$($packageReferences -join [Environment]::NewLine)
    $toolPackageDownload
  </ItemGroup>
</Project>
"@

    try {
        New-Item -ItemType Directory -Force -Path $temporaryFeed | Out-Null
        Get-ChildItem -LiteralPath $packagesDirectory -File -Filter "*.nupkg" |
            Copy-Item -Destination $temporaryFeed -Force
        foreach ($projectInfo in $projects) {
            $packagePattern = "^$([regex]::Escape($projectInfo.Id))\.\d+(?:\.\d+){1,3}(?:[-+][0-9A-Za-z.-]+)?\.nupkg$"
            Get-ChildItem -LiteralPath $temporaryFeed -File -ErrorAction Ignore |
                Where-Object { $_.Name -match $packagePattern } |
                Remove-Item -Force
        }
        Get-ChildItem -LiteralPath $variantDirectory -File -Filter "*.nupkg" |
            Copy-Item -Destination $temporaryFeed -Force

        foreach ($projectInfo in $projects) {
            $packageName = "$($projectInfo.Id).$($projectInfo.Version)"
            $packagePath = Join-Path $temporaryFeed "$packageName.nupkg"
            if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
                throw "Expected package '$packagePath' was not staged for the global cache."
            }
        }

        $cacheProjectPath = Join-Path $temporaryDirectory "CachePackages.csproj"
        [System.IO.File]::WriteAllText($cacheProjectPath, $cacheProjectContents, [System.Text.UTF8Encoding]::new($false))

        foreach ($projectInfo in $projects) {
            $packageCachePath = Join-Path (Join-Path $globalPackagesDirectory $projectInfo.Id.ToLowerInvariant()) $projectInfo.Version.ToLowerInvariant()
            if (Test-Path -LiteralPath $packageCachePath) {
                Remove-Item -LiteralPath $packageCachePath -Recurse -Force
            }
        }

        Write-Host "Restoring $GlobalCacheVariant packages into '$globalPackagesDirectory'..." -ForegroundColor Cyan
        & dotnet restore $cacheProjectPath --packages $globalPackagesDirectory @sourceArguments
        if ($LASTEXITCODE -ne 0) {
            throw "NuGet cache restore failed (exit code $LASTEXITCODE)."
        }

        foreach ($projectInfo in $projects) {
            $packageName = "$($projectInfo.Id).$($projectInfo.Version)"
            $sourcePackagePath = Join-Path $variantDirectory "$packageName.nupkg"
            $cachedPackageDirectory = Join-Path (Join-Path $globalPackagesDirectory $projectInfo.Id.ToLowerInvariant()) $projectInfo.Version.ToLowerInvariant()
            $cachedPackage = Get-ChildItem -LiteralPath $cachedPackageDirectory -File -Filter "*.nupkg" |
                Select-Object -First 1
            if (-not $cachedPackage) {
                throw "NuGet did not cache $packageName in '$cachedPackageDirectory'."
            }
            $sourceHash = (Get-FileHash -LiteralPath $sourcePackagePath -Algorithm SHA256).Hash
            $cacheHash = (Get-FileHash -LiteralPath $cachedPackage.FullName -Algorithm SHA256).Hash
            if ($sourceHash -ne $cacheHash) {
                throw "The global cache contains a different $packageName package than '$GlobalCacheVariant'."
            }
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryDirectory) {
            Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force
        }
    }
}

try {
    foreach ($variant in @(
        @{ Name = "debug-unsigned"; SignAssembly = "false" },
        @{ Name = "debug-signed"; SignAssembly = "true" }
    )) {
        $env:CODEGENCS_SIGN_ASSEMBLIES = $variant.SignAssembly
        $variantDirectory = Join-Path $packagesDirectory $variant.Name
        New-Item -ItemType Directory -Force -Path $variantDirectory | Out-Null

        foreach ($projectInfo in $projects) {
            $packagePattern = "^$([regex]::Escape($projectInfo.Id))\.\d+(?:\.\d+){1,3}(?:[-+][0-9A-Za-z.-]+)?\.(?:nupkg|snupkg)$"
            Get-ChildItem -LiteralPath $variantDirectory -File -ErrorAction Ignore |
                Where-Object { $_.Name -match $packagePattern } |
                Remove-Item -Force
        }

        Write-Host "Building $($variant.Name) packages..." -ForegroundColor Cyan
        & (Join-Path $dir "build.ps1") @buildArguments
        if ($LASTEXITCODE -ne 0) {
            throw "Debug build failed (exit code $LASTEXITCODE)."
        }

        & (Join-Path $dir "build-sourcegenerator.ps1") -Configuration Debug -Source $Source -SkipSampleBuild
        if ($LASTEXITCODE -ne 0) {
            throw "Source generator package build failed (exit code $LASTEXITCODE)."
        }

        & (Join-Path $dir "build-msbuild.ps1") -Configuration Debug -Source $Source
        if ($LASTEXITCODE -ne 0) {
            throw "MSBuild package build failed (exit code $LASTEXITCODE)."
        }

        $stagingDirectory = $null
        $packageDestination = $variantDirectory
        if ($variant.SignAssembly -eq "true") {
            $stagingDirectory = Join-Path $packagesDirectory (".debug-signed-staging-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path $stagingDirectory | Out-Null
            $packageDestination = $stagingDirectory
        }

        try {
            $packagesToSign = @()
            foreach ($projectInfo in $projects) {
                $packageName = "$($projectInfo.Id).$($projectInfo.Version)"
                $packagePath = Join-Path $packagesDirectory "$packageName.nupkg"
                if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
                    throw "Expected package '$packagePath' was not produced."
                }
                Copy-Item -LiteralPath $packagePath -Destination $packageDestination -Force
                $packagesToSign += Join-Path $packageDestination "$packageName.nupkg"

                $symbolPackagePath = Join-Path $packagesDirectory "$packageName.snupkg"
                if (Test-Path -LiteralPath $symbolPackagePath -PathType Leaf) {
                    Copy-Item -LiteralPath $symbolPackagePath -Destination $packageDestination -Force
                    $packagesToSign += Join-Path $packageDestination "$packageName.snupkg"
                }
            }

            if ($variant.SignAssembly -eq "true") {
                $signArguments = @("nuget", "sign") + $packagesToSign + @("--certificate-path", $certificate)
                if ($env:NUGET_SIGNING_CERTIFICATE_PASSWORD) {
                    $signArguments += @("--certificate-password", $env:NUGET_SIGNING_CERTIFICATE_PASSWORD)
                }
                if ($AllowUntrustedRoot) {
                    $signArguments += "--allow-untrusted-root"
                }
                & dotnet @signArguments
                if ($LASTEXITCODE -ne 0) {
                    throw "NuGet package signing failed (exit code $LASTEXITCODE)."
                }
                Copy-Item -LiteralPath $packagesToSign -Destination $variantDirectory -Force
            }
        } finally {
            if ($stagingDirectory -and (Test-Path -LiteralPath $stagingDirectory)) {
                Remove-Item -LiteralPath $stagingDirectory -Recurse -Force
            }
        }
    }

    if ($InstallInGlobalCache) {
        Install-LocalDebugPackagesIntoGlobalCache
    }
} finally {
    if ($null -eq $previousSignAssembly) {
        Remove-Item Env:CODEGENCS_SIGN_ASSEMBLIES -ErrorAction Ignore
    } else {
        $env:CODEGENCS_SIGN_ASSEMBLIES = $previousSignAssembly
    }
}
