<#
The monthly job (.github/workflows/update.yml): cuts every state in manifest.json (or all 50 and DC
the first time) from Geofabrik's latest extracts, checks the result and publishes it: the files go
up as a new GitHub release first, then manifest.json is committed, so the app never sees a manifest
whose files aren't there yet.

  ./update.ps1 -DryRun                  # cut and check, publish nothing
  ./update.ps1 -DryRun -States CA,NV    # only some states (a dry run, to try it)

Any failed check stops it before anything is published: the files already published stay live,
and GitHub emails the repo owner that the run failed.
#>
param(
    [switch] $DryRun,
    [string[]] $States = @(),
    [string] $DuckDb = 'duckdb',
    [string] $Sqlite = '',
    [string] $Out = (Join-Path $PSScriptRoot 'out'),
    [string] $Repo = $(if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { 'blightfang52/foodie-notes-osm' })
)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding $false
$root = Split-Path $PSScriptRoot
$manifestPath = Join-Path $root 'manifest.json'
$old = Get-Content $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$all = @('AL', 'AK', 'AZ', 'AR', 'CA', 'CO', 'CT', 'DE', 'DC', 'FL', 'GA', 'HI', 'ID', 'IL', 'IN', 'IA', 'KS', 'KY',
    'LA', 'ME', 'MD', 'MA', 'MI', 'MN', 'MS', 'MO', 'MT', 'NE', 'NV', 'NH', 'NJ', 'NM', 'NY', 'NC', 'ND', 'OH', 'OK',
    'OR', 'PA', 'RI', 'SC', 'SD', 'TN', 'TX', 'UT', 'VT', 'VA', 'WA', 'WV', 'WI', 'WY')

function Fail([string] $why) { Write-Host "::error::$why"; throw $why }

$release = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
# Cut again the day one was published (a change to what's kept): "<date>-r2", then -r3…, so phones
# download it again. A dry run just checks the cut.
if ($old.release -eq $release -or $old.release -like "$release-r*") {
    if (-not $DryRun) {
        $n = if ($old.release -match '-r(\d+)$') { [int]$Matches[1] + 1 } else { 2 }
        $release = "$release-r$n"
    }
}
if ($States.Count -gt 0 -and -not $DryRun) { Fail '-States is for dry runs only: a release has every state' }
$cut = if ($States.Count -gt 0) { $States } else { $all }

# 1. Cut.
$tag = "osm-$release"
if (Test-Path $Out) { Get-ChildItem $Out -Filter '*.sqlite*' | Remove-Item }
& (Join-Path $PSScriptRoot 'cut-states.ps1') -States $cut -Release $release -Out $Out -DuckDb $DuckDb `
    -Sqlite $Sqlite -FilesUrl "https://github.com/$Repo/releases/download/$tag/"
$new = Get-Content (Join-Path $Out 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json

# 2. Checks: every state there, and none far from last month (a big jump means a broken cut).
$newStates = @($new.states | ForEach-Object { $_.state })
$missing = $cut | Where-Object { $newStates -notcontains $_ }
if ($missing) { Fail "States missing from the cut: $($missing -join ', ')" }
foreach ($e in $new.states) {
    if ($e.places -lt 100) { Fail ("{0}: only {1:N0} places" -f $e.state, $e.places) }
    $was = $old.states | Where-Object { $_.state -eq $e.state }
    if ($was) {
        $ratio = $e.places / [double]$was.places
        if ($ratio -lt 0.8 -or $ratio -gt 1.25) { Fail ("{0}: {1:N0} places, was {2:N0}" -f $e.state, $e.places, $was.places) }
    }
    $file = Join-Path $Out $e.file
    if ((Get-Item $file).Length -ne $e.size) { Fail "$($e.file): size doesn't match the manifest" }
    if ((Get-FileHash $file -Algorithm SHA256).Hash.ToLower() -ne $e.sha256) { Fail "$($e.file): checksum doesn't match" }
}
$total = ($new.states | Measure-Object places -Sum).Sum
Write-Host ("Checks passed: {0} states, {1:N0} places" -f $newStates.Count, $total)

# 3. Release notes.
$lines = $new.states | ForEach-Object { "- {0}.sqlite.gz: {1:N0} places, {2:N1} MB" -f $_.state, $_.places, ($_.size / 1MB) }
$notes = "OpenStreetMap food and drink places in the US as of $release, one file per state ($($newStates.Count) files; {0:N0} places), cut from Geofabrik's extracts.`n`n" -f $total
$notes += ($lines -join "`n") + "`n`nChecksums (SHA-256) are in manifest.json in the repo.`n`n"
$notes += "Data $([char]0xA9) OpenStreetMap contributors, available under the Open Database License (ODbL) 1.0: https://www.openstreetmap.org/copyright`n"
$notesPath = Join-Path $Out 'release-notes.md'
[IO.File]::WriteAllText($notesPath, $notes, $utf8)

if ($DryRun) { Write-Host "Dry run: nothing published. Would publish $tag."; return }

# 4. Publish: the release with its files, then the manifest that points at them.
$files = $new.states | ForEach-Object { Join-Path $Out $_.file }
gh release view $tag --repo $Repo *> $null
if ($LASTEXITCODE -eq 0) {
    gh release upload $tag @files --repo $Repo --clobber
} else {
    gh release create $tag @files --repo $Repo --title "OpenStreetMap $release" --notes-file $notesPath
}
if ($LASTEXITCODE -ne 0) { Fail "Uploading the release failed ($LASTEXITCODE)" }
$assets = (gh release view $tag --repo $Repo --json assets | ConvertFrom-Json).assets
foreach ($e in $new.states) {
    $a = $assets | Where-Object { $_.name -eq $e.file }
    if (-not $a -or $a.size -ne $e.size) { Fail "$($e.file) isn't on the release at the right size" }
}

Copy-Item (Join-Path $Out 'manifest.json') $manifestPath
git -C $root add manifest.json
git -C $root commit -q -m "OpenStreetMap $release" -m ("{0} states, {1:N0} places." -f $newStates.Count, $total)
if ($LASTEXITCODE -ne 0) { Fail 'Committing manifest.json failed' }
git -C $root push -q
if ($LASTEXITCODE -ne 0) { Fail 'Pushing manifest.json failed' }
Write-Host "Published $tag."
