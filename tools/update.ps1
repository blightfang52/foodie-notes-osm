<#
The monthly job (.github/workflows/update.yml): cuts every state in manifest.json (or all 50 and DC
the first time) from Geofabrik's latest extracts, checks the result and publishes it: the files go
up as a new GitHub release first, then manifest.json is committed, so the app never sees a manifest
whose files aren't there yet.

  ./update.ps1 -DryRun                  # cut and check, publish nothing
  ./update.ps1 -DryRun -States CA,NV    # only some states (a dry run, to try it)
  ./update.ps1 -Daily CA                # the daily job: cut only these, carry the rest over

Daily releases cut only the -Daily states; every other state stays on the release it was last cut in
(its manifest entry gives its own "release" and "filesUrl"), so phones don't download it again.
After publishing, releases nothing in the manifest points to are deleted once a week old.

The GitHub job runs it in three steps, so the slow downloads (Geofabrik can throttle GitHub to
0.5 MB/s) are shared by parallel jobs, each with its own 6 hours:
  -Mode Plan      the release's name and the states split into groups (to $env:GITHUB_OUTPUT)
  -Mode Cut       one group (-States, -Release, -Part): its files and manifest-part-<Part>.json
  -Mode Publish   every group's parts in -Out joined into one manifest, checked and published
Without -Mode it does all three in one go.

Any failed check stops it before anything is published: the files already published stay live,
and GitHub emails the repo owner that the run failed.
#>
param(
    [ValidateSet('All', 'Plan', 'Cut', 'Publish')] [string] $Mode = 'All',
    [switch] $DryRun,
    [string[]] $States = @(),
    # The daily job: cut only these states; the rest are carried over from the last manifest.
    [string[]] $Daily = @(),
    # Set by Plan for Cut and Publish; worked out from the date otherwise.
    [string] $Release = '',
    # Cut: which group this is, for its manifest's name.
    [string] $Part = 'all',
    # Plan: how many groups.
    [int] $Groups = 6,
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

$release = $Release
if (-not $release) {
    $release = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    # Cut again the day one was published (a change to what's kept): "<date>-r2", then -r3…, so phones
    # download it again. A dry run just checks the cut.
    if ($old.release -eq $release -or $old.release -like "$release-r*") {
        if (-not $DryRun) {
            $n = if ($old.release -match '-r(\d+)$') { [int]$Matches[1] + 1 } else { 2 }
            $release = "$release-r$n"
        }
    }
}
if ($States.Count -gt 0 -and -not $DryRun -and $Mode -ne 'Cut') { Fail '-States is for dry runs only: a release has every state (-Daily carries the rest over)' }
$Daily = @($Daily | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ })
$cut = if ($States.Count -gt 0) { @($States | ForEach-Object { $_.Trim().ToUpper() }) } elseif ($Daily.Count -gt 0) { $Daily } else { $all }
$tag = "osm-$release"

if ($Mode -eq 'Plan') {
    # Groups of about the same size, by last month's files (a state not in it counts as a middling one),
    # biggest first into whichever group is smallest so far.
    $weight = @{}
    foreach ($e in $old.states) { $weight[$e.state] = [double]$e.unpacked }
    $middling = if ($weight.Count) { ($weight.Values | Measure-Object -Average).Average } else { 1 }
    $n = [Math]::Max(1, [Math]::Min($Groups, $cut.Count))
    $sums = New-Object double[] $n
    $lists = @(1..$n | ForEach-Object { , (New-Object System.Collections.Generic.List[string]) })
    foreach ($s in ($cut | Sort-Object { if ($weight.ContainsKey($_)) { $weight[$_] } else { $middling } } -Descending)) {
        $i = [Array]::IndexOf($sums, ($sums | Measure-Object -Minimum).Minimum)
        $lists[$i].Add($s)
        $sums[$i] += if ($weight.ContainsKey($s)) { $weight[$s] } else { $middling }
    }
    $groupsJson = ConvertTo-Json -Compress -InputObject @($lists | ForEach-Object { $_ -join ',' })
    Write-Host "Release $release; groups: $groupsJson"
    if ($env:GITHUB_OUTPUT) {
        Add-Content -Path $env:GITHUB_OUTPUT -Value "release=$release" -Encoding utf8
        Add-Content -Path $env:GITHUB_OUTPUT -Value "groups=$groupsJson" -Encoding utf8
    }
    return
}

# 1. Cut (this group's states, or all of them).
if ($Mode -in 'All', 'Cut') {
    if (Test-Path $Out) { Get-ChildItem $Out -Filter '*.sqlite*' | Remove-Item }
    if (Test-Path $Out) { Get-ChildItem $Out -Filter 'manifest-part-*.json' | Remove-Item }
    & (Join-Path $PSScriptRoot 'cut-states.ps1') -States $cut -Release $release -Out $Out -DuckDb $DuckDb `
        -Sqlite $Sqlite -FilesUrl "https://github.com/$Repo/releases/download/$tag/" -Previous $manifestPath
    Move-Item -Force (Join-Path $Out 'manifest.json') (Join-Path $Out "manifest-part-$Part.json")
    if ($Mode -eq 'Cut') { Write-Host "Cut $($cut -join ', ') for $release."; return }
}

# Every group's part joined into the one manifest.
$parts = @(Get-ChildItem $Out -Filter 'manifest-part-*.json')
if (-not $parts) { Fail "No cut parts in $Out" }
$joined = @($parts | ForEach-Object { (Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).states })
$dupes = $joined | Group-Object state | Where-Object Count -gt 1
if ($dupes) { Fail "States cut twice: $(($dupes | ForEach-Object Name) -join ', ')" }
foreach ($p in $parts) {
    if ((Get-Content $p.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).release -ne $release) { Fail "$($p.Name) is for another release" }
}
# A daily release: every state not cut stays on the release it was last cut in.
$carried = @()
if ($Daily.Count -gt 0) {
    $carried = @($old.states | Where-Object { $cut -notcontains $_.state } | ForEach-Object {
            $e = [ordered]@{}
            foreach ($prop in $_.PSObject.Properties) { $e[$prop.Name] = $prop.Value }
            if (-not $e.Contains('release')) { $e['release'] = $old.release }
            if (-not $e.Contains('filesUrl')) { $e['filesUrl'] = $old.filesUrl }
            [pscustomobject]$e
        })
}
$joined = @(@($joined) + $carried | Sort-Object state)
$manifest = [ordered]@{ format = 1; release = $release; filesUrl = "https://github.com/$Repo/releases/download/$tag/"; states = $joined }
[IO.File]::WriteAllText((Join-Path $Out 'manifest.json'), ($manifest | ConvertTo-Json -Depth 4), $utf8)
$new = Get-Content (Join-Path $Out 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json

# 2. Checks: every state there, and none far from last month (a big jump means a broken cut).
$newStates = @($new.states | ForEach-Object { $_.state })
$missing = $cut | Where-Object { $newStates -notcontains $_ }
if ($missing) { Fail "States missing from the cut: $($missing -join ', ')" }
if ($Daily.Count -gt 0 -and $newStates.Count -lt $old.states.Count) { Fail "Only $($newStates.Count) states, was $($old.states.Count)" }
$fresh = @($new.states | Where-Object { $cut -contains $_.state })
foreach ($e in $fresh) {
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
$lines = $fresh | ForEach-Object { "- {0}.sqlite.gz: {1:N0} places, {2:N1} MB" -f $_.state, $_.places, ($_.size / 1MB) }
$notes = if ($Daily.Count -gt 0) {
    "OpenStreetMap food and drink places in $($cut -join ', ') as of $release, cut from Geofabrik's extracts. The other states stay on the releases manifest.json lists for them.`n`n"
} else {
    "OpenStreetMap food and drink places in the US as of $release, one file per state ($($newStates.Count) files; {0:N0} places), cut from Geofabrik's extracts.`n`n" -f $total
}
$notes += ($lines -join "`n") + "`n`nChecksums (SHA-256) are in manifest.json in the repo.`n`n"
$notes += "Data $([char]0xA9) OpenStreetMap contributors, available under the Open Database License (ODbL) 1.0: https://www.openstreetmap.org/copyright`n"
$notesPath = Join-Path $Out 'release-notes.md'
[IO.File]::WriteAllText($notesPath, $notes, $utf8)

if ($DryRun) { Write-Host "Dry run: nothing published. Would publish $tag."; return }

# 4. Publish: the release with its files, then the manifest that points at them.
# Always a list (a daily release has one file, and gh then gets it as a single argument).
$files = @($fresh | ForEach-Object { Join-Path $Out $_.file })
gh release view $tag --repo $Repo *> $null
if ($LASTEXITCODE -eq 0) {
    gh release upload $tag @files --repo $Repo --clobber
} else {
    gh release create $tag @files --repo $Repo --title "OpenStreetMap $release" --notes-file $notesPath
}
if ($LASTEXITCODE -ne 0) { Fail "Uploading the release failed ($LASTEXITCODE)" }
$assets = (gh release view $tag --repo $Repo --json assets | ConvertFrom-Json).assets
foreach ($e in $fresh) {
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

# 5. Releases nothing in the manifest points to any more, once a week old (a phone that read the
# last manifest may still be downloading from one for a while).
$used = @($new.states | ForEach-Object { if ($_.filesUrl) { $_.filesUrl } else { $new.filesUrl } } | ForEach-Object { ($_.TrimEnd('/') -split '/')[-1] } | Sort-Object -Unique)
$weekAgo = (Get-Date).ToUniversalTime().AddDays(-7)
$releases = gh release list --repo $Repo --limit 200 --json tagName,createdAt | ConvertFrom-Json
foreach ($r in $releases) {
    if ($r.tagName -notlike 'osm-*' -or $used -contains $r.tagName -or [datetime]$r.createdAt -gt $weekAgo) { continue }
    gh release delete $r.tagName --repo $Repo --yes --cleanup-tag
    if ($LASTEXITCODE -eq 0) { Write-Host "Deleted $($r.tagName): nothing points to it." } else { Write-Host "::warning::Couldn't delete $($r.tagName)" }
}
