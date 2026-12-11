#!/usr/bin/env pwsh
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string]$PackageDirectory = (Join-Path $PSScriptRoot "packages-local"),
    [string]$Source = "https://api.nuget.org/v3/index.json",
    [switch]$SkipDuplicate
)

$ErrorActionPreference = "Stop"

$packageIds = @(
    "CodegenCS.Core",
    "CodegenCS.Models",
    "CodegenCS.Runtime",
    "CodegenCS.DotNet",
    "CodegenCS.Models.DbSchema",
    "CodegenCS.Models.NSwagAdapter",
    "dotnet-codegencs",
    "CodegenCS.SourceGenerator",
    "CodegenCS.MSBuild"
)

if (-not (Test-Path -LiteralPath $PackageDirectory -PathType Container)) {
    throw "Package directory '$PackageDirectory' does not exist. Build the Release packages first."
}
if (-not $env:NUGET_API_KEY -and -not $WhatIfPreference) {
    throw "Set the NUGET_API_KEY environment variable before publishing."
}

# Require one package per project so stale packages and local feed dependencies are never pushed.
$packages = foreach ($packageId in $packageIds) {
    $packagePattern = "^$([regex]::Escape($packageId))\.\d+(?:\.\d+){1,3}(?:[-+][0-9A-Za-z.-]+)?\.nupkg$"
    $packageFiles = @(
        Get-ChildItem -LiteralPath $PackageDirectory -File -Filter "*.nupkg" |
            Where-Object { $_.Name -match $packagePattern }
    )
    if ($packageFiles.Count -ne 1) {
        throw "Expected exactly one $packageId package in '$PackageDirectory'; found $($packageFiles.Count)."
    }
    $packageFiles[0]
}

foreach ($package in $packages) {
    $arguments = @(
        "nuget", "push", $package.FullName,
        "--source", $Source
    )
    if ($env:NUGET_API_KEY) {
        $arguments += @("--api-key", $env:NUGET_API_KEY)
    }
    if ($SkipDuplicate) {
        $arguments += "--skip-duplicate"
    }

    if ($PSCmdlet.ShouldProcess($package.Name, "Push to $Source")) {
        & dotnet @arguments
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to push $($package.Name) (dotnet exit code $LASTEXITCODE)."
        }
    }
}
