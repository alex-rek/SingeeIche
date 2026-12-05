[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('DryRun','BuildOnly','Verify','Draft','Publish')]
    [string]$Mode = 'DryRun',
    [string]$ReleaseNotes = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$gradle = Join-Path $repo 'gradlew.bat'
$module = Join-Path $repo 'smarttubetv'
$signingFile = Join-Path $repo 'keystore.properties'
$sdk = 'C:\Users\alex\AppData\Local\Android\Sdk'
if (-not $env:ANDROID_HOME) { $env:ANDROID_HOME = $sdk }
if (-not $env:ANDROID_SDK_ROOT) { $env:ANDROID_SDK_ROOT = $env:ANDROID_HOME }
if (-not $env:ANDROID_USER_HOME) { $env:ANDROID_USER_HOME = Join-Path $repo '.gradle\android-user' }
$null = New-Item -ItemType Directory -Path $env:ANDROID_USER_HOME -Force
$buildTools = Get-ChildItem (Join-Path $sdk 'build-tools') -Directory | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if (-not $buildTools) { throw "Android SDK build-tools were not found at $sdk" }
$apksigner = Join-Path $buildTools.FullName 'apksigner.bat'
$aapt = Join-Path $buildTools.FullName 'aapt.exe'
$expectedCert = '63cf66f53af86de008226af367d086556b664c835564bc1f23cad47c1ae4d661'
$appId = 'app.singeiche.mobile'
$gradleText = Get-Content (Join-Path $module 'build.gradle') -Raw
$flavor = [regex]::Match($gradleText, 'applicationId\s+"app\.singeiche\.mobile"\s+minSdk\s*=\s*\d+.*?versionCode\s+(\d+)\s+versionName\s+"([^"]+)"', 'Singleline')
if (-not $flavor.Success) { throw 'Could not read SingeeIche version from smarttubetv/build.gradle.' }
$versionCode = [int]$flavor.Groups[1].Value
$version = $flavor.Groups[2].Value
$tag = "v$version"
$dist = Join-Path $module 'build/outputs/renamed_apks/stmobileRelease'
$expectedFiles = @(
    "SingeeIche_${version}_arm64-v8a.apk",
    "SingeeIche_${version}_armeabi-v7a.apk",
    "SingeeIche_${version}_x86.apk",
    "SingeeIche_${version}_universal.apk"
)

function Invoke-Checked([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Command failed ($LASTEXITCODE): $Exe" }
}

function Get-ApkMetadata([string]$Path) {
    Invoke-Checked $apksigner @('verify','--verbose',$Path) | Out-Null
    $certOutput = & $apksigner verify --print-certs $Path 2>&1
    if ($LASTEXITCODE -ne 0) { throw "APK signature verification failed: $([IO.Path]::GetFileName($Path))" }
    $certMatch = [regex]::Match(($certOutput -join "`n"), 'certificate SHA-256 digest: ([0-9a-fA-F]{64})')
    if (-not $certMatch.Success -or $certMatch.Groups[1].Value.ToLowerInvariant() -ne $expectedCert) {
        throw "Signing certificate mismatch: $([IO.Path]::GetFileName($Path))"
    }
    $badging = & $aapt dump badging $Path 2>&1
    if ($LASTEXITCODE -ne 0) { throw "aapt could not read APK: $([IO.Path]::GetFileName($Path))" }
    $line = $badging | Select-Object -First 1
    if ($line -notmatch "package: name='$([regex]::Escape($appId))' versionCode='(\d+)' versionName='$([regex]::Escape($version))'") {
        throw "Application ID or version mismatch: $([IO.Path]::GetFileName($Path))"
    }
    return [int]$Matches[1]
}

function Assert-ReleaseFiles([switch]$NoWrite) {
    foreach ($name in $expectedFiles) {
        $path = Join-Path $dist $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -le 0) {
            throw "Required APK is missing or empty: $name"
        }
        $apkCode = Get-ApkMetadata $path
        if ($apkCode -ne $versionCode) { throw "VersionCode differs in $name" }
        $zip = [IO.Compression.ZipFile]::OpenRead($path)
        try {
            $abi = [regex]::Match($name, '_(arm64-v8a|armeabi-v7a|x86|universal)\.apk$').Groups[1].Value
            if ($abi -eq 'universal') { $requiredAbis = @('arm64-v8a','armeabi-v7a') } else { $requiredAbis = @($abi) }
            foreach ($requiredAbi in $requiredAbis) {
                if (-not ($zip.Entries | Where-Object { $_.FullName -like "lib/$requiredAbi/*.so" } | Select-Object -First 1)) {
                    throw "APK $name does not contain native libraries for $requiredAbi"
                }
            }
        } finally { $zip.Dispose() }
    }
    Push-Location $dist
    try {
        $lines = foreach ($name in $expectedFiles) { "$( (Get-FileHash -Algorithm SHA256 -LiteralPath $name).Hash.ToLowerInvariant() )  $name" }
        $sumsPath = Join-Path $dist 'SHA256SUMS'
        if (-not $NoWrite) { [IO.File]::WriteAllText($sumsPath, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false)) }
        if (Test-Path $sumsPath) { $sumLines = Get-Content $sumsPath } else { $sumLines = $lines }
        foreach ($line in $sumLines) {
            if ($line -notmatch '^([0-9a-f]{64})  (.+)$' -or (Get-FileHash -Algorithm SHA256 -LiteralPath $Matches[2]).Hash.ToLowerInvariant() -ne $Matches[1]) {
                throw 'SHA256SUMS verification failed.'
            }
        }
    } finally { Pop-Location }
}

Write-Host "SingeeIche $version (VersionCode $versionCode), mode $Mode"
if (-not (Test-Path $signingFile)) { throw 'keystore.properties is missing; release signing is unavailable.' }
if ($Mode -in @('Draft','Publish')) {
    & git -C $repo diff --quiet; if ($LASTEXITCODE -ne 0) { throw 'Tracked files have uncommitted changes. Commit them before a release.' }
    & git -C $repo diff --cached --quiet; if ($LASTEXITCODE -ne 0) { throw 'Staged changes exist. Commit them before a release.' }
}
$branch = (& git -C $repo branch --show-current).Trim()
if ($Mode -in @('Draft','Publish') -and $branch -ne 'main') { throw "Release creation requires main; current branch is $branch." }
if ($Mode -eq 'Draft' -and $ReleaseNotes.Trim().Length -eq 0) { throw 'Pass -ReleaseNotes with English and Russian sections before creating a release.' }
if ($Mode -in @('Draft','Publish')) {
    & gh auth status | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'GitHub CLI is not authenticated.' }
}
if ($Mode -eq 'Draft') {
    $manifest = Get-Content (Join-Path $repo 'update.json') -Raw | ConvertFrom-Json
    $latestCode = 0
    foreach ($entry in $manifest.PSObject.Properties) {
        if ($entry.Name -ne 'package' -and $null -ne $entry.Value.versionCode) {
            $latestCode = [Math]::Max($latestCode, [int]$entry.Value.versionCode)
        }
    }
    if ($versionCode -le $latestCode) { throw "VersionCode $versionCode must be greater than update.json's current $latestCode." }
    & git -C $repo fetch --quiet origin main
    if ($LASTEXITCODE -ne 0) { throw 'Could not update origin/main; refusing to tag an unverified commit.' }
    if ((& git -C $repo rev-parse HEAD).Trim() -ne (& git -C $repo rev-parse origin/main).Trim()) {
        throw 'Local HEAD differs from origin/main. Push or sync main before creating a release.'
    }
}
if ($Mode -in @('DryRun','BuildOnly','Verify','Draft','Publish')) {
    if ($Mode -eq 'DryRun') {
        Write-Host "DRY RUN: would build :smarttubetv:assembleStmobileRelease; no Git, GitHub, tag or release changes will be made."
        if (Test-Path $dist) { Assert-ReleaseFiles -NoWrite; Write-Host 'Existing APKs pass signature, package, version, ABI and checksum checks.' }
        exit 0
    }
    if ($Mode -in @('BuildOnly','Verify','Draft')) {
        Invoke-Checked $gradle @(':smarttubetv:assembleStmobileRelease')
        Assert-ReleaseFiles
        if ($Mode -eq 'BuildOnly' -or $Mode -eq 'Verify') { Write-Host "Verified APKs and SHA256SUMS: $dist"; exit 0 }
    }
}

if ($Mode -eq 'Draft') {
    $typed = Read-Host "To create draft $tag and push its tag, type 'CREATE $tag'"
    if ($typed -cne "CREATE $tag") { throw 'Confirmation did not match; no tag or release was created.' }
    if (-not $PSCmdlet.ShouldProcess("GitHub draft release $tag",'Create tag and draft release')) { exit 0 }
    if (& git -C $repo tag --list $tag) { throw "Tag $tag already exists locally; refusing to overwrite it." }
    & git -C $repo tag -a $tag -m "SingeeIche $version"
    if ($LASTEXITCODE -ne 0) { throw 'Could not create release tag.' }
    & git -C $repo push origin $tag
    if ($LASTEXITCODE -ne 0) { throw 'Could not push release tag; local tag was left in place.' }
    $notesFile = Join-Path $env:TEMP "SingeeIche-$version-release-notes.md"
    [IO.File]::WriteAllText($notesFile, $ReleaseNotes, [Text.UTF8Encoding]::new($false))
    try {
        $assetPaths = @($expectedFiles | ForEach-Object { Join-Path $dist $_ })
        $assetPaths += Join-Path $dist 'SHA256SUMS'
        & gh release create $tag @assetPaths --draft --verify-tag --title "SingeeIche $version" --notes-file $notesFile
        if ($LASTEXITCODE -ne 0) { throw 'Draft release creation/upload failed; tag remains pushed for safe retry.' }
    } finally { Remove-Item -LiteralPath $notesFile -Force -ErrorAction SilentlyContinue }
    Write-Host "Draft release created: https://github.com/alex-rek/SingeeIche/releases/tag/$tag"
    exit 0
}

if ($Mode -eq 'Publish') {
    $release = & gh release view $tag --json isDraft,isPrerelease
    if ($LASTEXITCODE -ne 0) { throw "Draft release $tag was not found." }
    $releaseState = $release | ConvertFrom-Json
    if (-not $releaseState.isDraft -or $releaseState.isPrerelease) { throw "$tag must be an unpublished stable draft." }
    Assert-ReleaseFiles -NoWrite
    $downloadDir = Join-Path $env:TEMP "SingeeIche-publish-check-$version"
    if (Test-Path $downloadDir) { Remove-Item -LiteralPath $downloadDir -Recurse -Force }
    New-Item -ItemType Directory -Path $downloadDir | Out-Null
    try {
        & gh release download $tag --dir $downloadDir
        if ($LASTEXITCODE -ne 0) { throw 'Could not download the prepared release assets for verification.' }
        foreach ($name in @($expectedFiles + 'SHA256SUMS')) {
            $local = Join-Path $dist $name
            $uploaded = Join-Path $downloadDir $name
            if (-not (Test-Path $uploaded) -or (Get-FileHash -Algorithm SHA256 $local).Hash -ne (Get-FileHash -Algorithm SHA256 $uploaded).Hash) {
                throw "Draft asset is missing or differs from the locally verified file: $name"
            }
        }
    } finally { Remove-Item -LiteralPath $downloadDir -Recurse -Force -ErrorAction SilentlyContinue }
    $typed = Read-Host "To publish the prepared release $tag, type 'PUBLISH $tag'"
    if ($typed -cne "PUBLISH $tag") { throw 'Confirmation did not match; the draft remains unpublished.' }
    if ($PSCmdlet.ShouldProcess("GitHub release $tag",'Publish release')) {
        & gh release edit $tag --draft=false
        if ($LASTEXITCODE -ne 0) { throw 'Draft release could not be published.' }
        Write-Host "Published: https://github.com/alex-rek/SingeeIche/releases/tag/$tag"
    }
}
