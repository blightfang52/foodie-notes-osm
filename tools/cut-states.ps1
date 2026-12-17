<#
Cuts OpenStreetMap's food and drink places into one gzipped SQLite file per US state, for the
Foodie Notes app to download (published on this repo's Releases), and writes a manifest.json for
them. Each state comes from Geofabrik's extract of it (download.geofabrik.de), downloaded, cut and
deleted one at a time.

  .\cut-states.ps1 -States CA                 # California only
  .\cut-states.ps1 -States CA,NV -Release 2026-12-10
  .\cut-states.ps1 -States CA -Pbf C:\maps\california.osm.pbf   # an extract already downloaded

Needs the DuckDB CLI (https://github.com/duckdb/duckdb/releases) on PATH or given with -DuckDb,
osmium (osmium-tool: each place's last edit date; -NoEdits leaves the dates empty instead),
and sqlite3 (on PATH, or on Windows the Android SDK's copy). Runs on Windows PowerShell 5.1 and
on PowerShell 7 (Linux, as in the monthly GitHub job: see update.ps1). Output goes to -Out
(default tools/out, not committed).
#>
param(
    [string[]] $States = @('CA'),
    # The release name: the day the extracts were cut (UTC), unless given.
    [string] $Release = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'),
    [string] $Out = (Join-Path $PSScriptRoot 'out'),
    [string] $DuckDb = 'duckdb',
    # Where the app downloads the files from (the release's download folder); left out, they're next to the manifest.
    [string] $FilesUrl = '',
    [string] $Sqlite = '',
    # One state's extract already on disk (with a single -States), instead of downloading it.
    [string] $Pbf = '',
    [string] $Osmium = 'osmium',
    # Leave the last-edit dates empty (no osmium needed): for trying a cut locally.
    [switch] $NoEdits,
    # The last published manifest.json: each state's last file is downloaded to carry its "added"
    # dates on, and to see which places were renamed since (a new place in an old spot).
    [string] $Previous = ''
)
$ErrorActionPreference = 'Stop'
if (-not $Sqlite) {
    $sdkCopy = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\sqlite3.exe' }
    $Sqlite = if ($sdkCopy -and (Test-Path $sdkCopy)) { $sdkCopy } else { 'sqlite3' }
}
$utf8 = New-Object Text.UTF8Encoding $false
New-Item -ItemType Directory -Force $Out | Out-Null
if ($Pbf -and $States.Count -ne 1) { throw '-Pbf is for one state at a time' }

# Geofabrik's name for each state's extract.
$geofabrik = @{
    AL = 'alabama'; AK = 'alaska'; AZ = 'arizona'; AR = 'arkansas'; CA = 'california'; CO = 'colorado'
    CT = 'connecticut'; DE = 'delaware'; DC = 'district-of-columbia'; FL = 'florida'; GA = 'georgia'
    HI = 'hawaii'; ID = 'idaho'; IL = 'illinois'; IN = 'indiana'; IA = 'iowa'; KS = 'kansas'
    KY = 'kentucky'; LA = 'louisiana'; ME = 'maine'; MD = 'maryland'; MA = 'massachusetts'
    MI = 'michigan'; MN = 'minnesota'; MS = 'mississippi'; MO = 'missouri'; MT = 'montana'
    NE = 'nebraska'; NV = 'nevada'; NH = 'new-hampshire'; NJ = 'new-jersey'; NM = 'new-mexico'
    NY = 'new-york'; NC = 'north-carolina'; ND = 'north-dakota'; OH = 'ohio'; OK = 'oklahoma'
    OR = 'oregon'; PA = 'pennsylvania'; RI = 'rhode-island'; SC = 'south-carolina'
    SD = 'south-dakota'; TN = 'tennessee'; TX = 'texas'; UT = 'utah'; VT = 'vermont'
    VA = 'virginia'; WA = 'washington'; WV = 'west-virginia'; WI = 'wisconsin'; WY = 'wyoming'
}
Write-Host "OpenStreetMap release $Release"
# curl streams to disk (Windows PowerShell's Invoke-WebRequest holds a 1 GB file in memory first;
# there "curl" is its alias, so the real one is curl.exe).
$curl = if ($env:OS -eq 'Windows_NT') { 'curl.exe' } else { 'curl' }
$prev = if ($Previous -and (Test-Path $Previous)) { Get-Content $Previous -Raw -Encoding UTF8 | ConvertFrom-Json }

# A place whose name changed to another one since the last file is a new place in an old spot: it
# was added on its last edit. Respellings ("Joe's" to "Joes Pizza") aren't. Every other place keeps
# the later of its two "added" dates, so a renamed one stays new in the next month's file.
$previousSql = @'
ATTACH '__PREVDB__' AS prev (TYPE SQLITE, READ_ONLY);
CREATE TEMP MACRO name_key(n) AS regexp_replace(lower(strip_accents(coalesce(n, ''))), '[^a-z0-9]', '', 'g');
CREATE TEMP MACRO renamed(a, b) AS name_key(a) <> name_key(b) AND name_key(a) <> '' AND name_key(b) <> ''
  AND NOT contains(name_key(a), name_key(b)) AND NOT contains(name_key(b), name_key(a))
  AND levenshtein(name_key(a), name_key(b)) > greatest(2, least(length(name_key(a)), length(name_key(b))) // 4);
CREATE TEMP TABLE was AS __WAS__;
UPDATE cut SET added = CASE WHEN renamed(was.name, cut.name) AND cut.edited IS NOT NULL THEN greatest(cut.edited, cut.added)
    ELSE greatest(cut.added, was.added) END
  FROM was WHERE was.id = cut.id;
SELECT printf('    renamed since the last file: %d', count(*)) FROM cut JOIN was ON was.id = cut.id WHERE renamed(was.name, cut.name);
DETACH prev;
'@

$entries = @()
foreach ($state in $States) {
    $st = $state.ToUpper()
    if (-not $geofabrik.ContainsKey($st)) { throw "No Geofabrik extract known for $st" }
    $pbfFile = $Pbf
    $downloaded = $false
    if (-not $pbfFile) {
        $pbfFile = Join-Path $Out "$st.osm.pbf"
        $url = "https://download.geofabrik.de/north-america/us/$($geofabrik[$st])-latest.osm.pbf"
        Write-Host "Downloading $url"
        # Geofabrik sometimes drops or refuses a connection: try again a few times before giving up.
        $clock = [Diagnostics.Stopwatch]::StartNew()
        & $curl -fsSL --retry 10 --retry-delay 60 --retry-all-errors --connect-timeout 30 -o $pbfFile $url
        if ($LASTEXITCODE -ne 0) { throw "Downloading $st's extract failed ($LASTEXITCODE)" }
        $downloaded = $true
        $mb = (Get-Item $pbfFile).Length / 1MB
        Write-Host ('    downloaded {0:N0} MB in {1:N0} s ({2:N1} MB/s)' -f $mb, $clock.Elapsed.TotalSeconds, ($mb / [Math]::Max(1, $clock.Elapsed.TotalSeconds)))
    }
    # Each food place's last edit, which DuckDB's reader doesn't give: osmium keeps only the tagged
    # places (-R: not their outlines' corners) and writes them as text, one per line
    # ("n123 v4 dV c0 t2024-05-01T10:00:00Z i0 u T..."), cut down here to id and date.
    $datesClock = [Diagnostics.Stopwatch]::StartNew()
    $edits = Join-Path $Out "$st.edits.csv"
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('id,edited,added')
    if (-not $NoEdits) {
        $foodPbf = Join-Path $Out "$st.food.osm.pbf"
        # The same kinds as cut.sql, open or not yet (construction:, planned: and proposed: prefixes).
        $amenities = 'restaurant,cafe,fast_food,bar,pub,ice_cream,food_court,biergarten'
        $shops = 'bakery,pastry,confectionery,tea,coffee,deli,chocolate'
        $filters = foreach ($prefix in '', 'construction:', 'planned:', 'proposed:') { "nw/${prefix}amenity=$amenities"; "nw/${prefix}shop=$shops" }
        & $Osmium tags-filter $pbfFile @filters -R -O -o $foodPbf
        if ($LASTEXITCODE -ne 0) { throw "osmium tags-filter failed for $st ($LASTEXITCODE)" }
        $opl = Join-Path $Out "$st.food.opl"
        & $Osmium cat $foodPbf -f opl -O -o $opl
        if ($LASTEXITCODE -ne 0) { throw "osmium cat failed for $st ($LASTEXITCODE)" }
        # When each was added: a place still on its first version was added on its edit date. Ids are
        # handed out in order, so one edited since was added after every first version with a lower id:
        # the latest of their dates (a little early, never late). Older than all of them: OpenStreetMap's start.
        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($line in [IO.File]::ReadLines($opl)) {
            if ($line -match '^([nw])(\d+) v(\d+) .*?\bt(\d{4}-\d\d-\d\d)') {
                $rows.Add([pscustomobject]@{ kind = $Matches[1]; id = [long]$Matches[2]; first = $Matches[3] -eq '1'; date = $Matches[4] })
            }
        }
        foreach ($group in ($rows | Group-Object kind)) {
            $latest = '2004-08-09'
            foreach ($r in ($group.Group | Sort-Object id)) {
                if ($r.first -and $r.date -gt $latest) { $latest = $r.date }
                $added = if ($r.first) { $r.date } else { $latest }
                $lines.Add("$($r.kind)$($r.id),$($r.date),$added")
            }
        }
        Remove-Item $foodPbf, $opl
        # Geofabrik's extracts carry edit dates: none read means something changed, so stop rather than publish without.
        if ($lines.Count -lt 2) { throw "No edit dates read for $st" }
        Write-Host ('    edit dates in {0:N0} s' -f $datesClock.Elapsed.TotalSeconds)
    }
    # This state's last published file, for its "added" dates and its places' old names.
    $prevDb = ''
    $was = if ($prev) { @($prev.states | Where-Object { $_.state -eq $st })[0] }
    if ($was) {
        $from = ($(if ($was.filesUrl) { $was.filesUrl } else { $prev.filesUrl })) + $was.file
        $prevGz = Join-Path $Out "$st.prev.sqlite.gz"
        & $curl -fsSL --retry 5 --retry-delay 30 --retry-all-errors --connect-timeout 30 -o $prevGz $from
        if ($LASTEXITCODE -eq 0) {
            $prevDb = Join-Path $Out "$st.prev.sqlite"
            $in = [IO.File]::OpenRead($prevGz); $unzip = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
            $outStream = [IO.File]::Create($prevDb); $unzip.CopyTo($outStream); $outStream.Dispose(); $unzip.Dispose(); $in.Dispose()
            Remove-Item $prevGz
            # Older files have no coming table, or no added dates.
            $tables = @(& $Sqlite $prevDb "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('places', 'coming');")
            $wasSql = (@($tables | Where-Object { $_ } | ForEach-Object {
                        $cols = @(& $Sqlite $prevDb "SELECT name FROM pragma_table_info('$_');")
                        "SELECT id, name, $(if ($cols -contains 'added') { 'added' } else { 'NULL::VARCHAR AS added' }) FROM prev.$_"
                    }) -join ' UNION ALL ')
            if (-not $wasSql) { Remove-Item $prevDb; $prevDb = '' }
        } else {
            Write-Host "::warning::Couldn't download $st's last file ($from): renamed places aren't dated this time"
        }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    [IO.File]::WriteAllLines($edits, $lines, $utf8)
    $db = Join-Path $Out "$st.sqlite"
    if (Test-Path $db) { Remove-Item $db }
    $sql = (Get-Content (Join-Path $PSScriptRoot 'cut.sql') -Raw).
        Replace('__PBF__', ($pbfFile -replace '\\', '/')).Replace('__DB__', ($db -replace '\\', '/')).
        Replace('__STATE__', $st).Replace('__RELEASE__', $Release).Replace('__EDITS__', ($edits -replace '\\', '/')).
        Replace('-- __PREVIOUS__', $(if ($prevDb) { $previousSql.Replace('__PREVDB__', ($prevDb -replace '\\', '/')).Replace('__WAS__', $wasSql) } else { '' }))
    $sql | & $DuckDb -no-agent
    if ($LASTEXITCODE -ne 0) { throw "duckdb failed for $st ($LASTEXITCODE)" }
    Write-Host ('    DuckDB cut in {0:N0} s' -f $clock.Elapsed.TotalSeconds)
    if ($downloaded) { Remove-Item $pbfFile }
    Remove-Item $edits
    if ($prevDb) { Remove-Item $prevDb }
    # Index on latitude: a lookup takes a box around Overture's places, then checks longitude and names.
    & $Sqlite $db "CREATE INDEX places_lat ON places(lat); CREATE INDEX coming_lat ON coming(lat); ANALYZE; VACUUM;"
    if ($LASTEXITCODE -ne 0) { throw "sqlite3 failed for $st" }
    $count = [int](& $Sqlite $db "SELECT COUNT(*) FROM places;")
    $coming = [int](& $Sqlite $db "SELECT COUNT(*) FROM coming;")
    # Nearly every place should have its edit date: far fewer means the ids didn't line up.
    if (-not $NoEdits) {
        $dated = [int](& $Sqlite $db "SELECT COUNT(edited) FROM places;")
        if ($dated -lt 0.9 * $count) { throw "$st`: only $dated of $count places have an edit date" }
    }
    # The box the app uses to tell which states cover a place: nearly all places (a few placed far
    # off by mistake left out), with about 5 km to spare.
    $q = "LOAD sqlite; SELECT quantile_cont(lat, 0.0005) - 0.05, quantile_cont(lng, 0.0005) - 0.05, quantile_cont(lat, 0.9995) + 0.05, quantile_cont(lng, 0.9995) + 0.05 FROM sqlite_scan('$($db -replace '\\', '/')', 'places');"
    $box = ((& $DuckDb -no-agent -csv -noheader -c $q) -split ',' | ForEach-Object { [Math]::Round([double]$_, 3) })

    $gz = "$db.gz"
    $in = [IO.File]::OpenRead($db); $outStream = [IO.File]::Create($gz)
    $zip = New-Object IO.Compression.GZipStream($outStream, [IO.Compression.CompressionLevel]::Optimal)
    $in.CopyTo($zip); $zip.Dispose(); $outStream.Dispose(); $in.Dispose()
    $sha = (Get-FileHash $gz -Algorithm SHA256).Hash.ToLower()
    $entries += [ordered]@{
        state = $st; file = "$st.sqlite.gz"; places = $count
        size = (Get-Item $gz).Length; unpacked = (Get-Item $db).Length; sha256 = $sha; box = $box
    }
    Write-Host ("{0}: {1:N0} places (and {2:N0} not open yet), {3:N1} MB SQLite, {4:N1} MB gzipped" -f $st, $count, $coming, ((Get-Item $db).Length / 1MB), ((Get-Item $gz).Length / 1MB))
    # How the "added" dates came out: undated, and added in the last 30 and 90 days.
    $q = "LOAD sqlite; SELECT count(*) FILTER (WHERE added IS NULL), count(*) FILTER (WHERE added >= strftime(current_date - 30, '%Y-%m-%d')), count(*) FILTER (WHERE added >= strftime(current_date - 90, '%Y-%m-%d')), min(added), max(added) FROM sqlite_scan('$($db -replace '\\', '/')', 'places');"
    $a = (& $DuckDb -no-agent -csv -noheader -c $q) -split ','
    Write-Host ("    added: {0} undated, {1} in 30 days, {2} in 90 days, {3} to {4}" -f $a)
}

# The manifest the app reads (committed in this repo; files attached to the release).
$manifest = [ordered]@{ format = 1; release = $Release }
if ($FilesUrl) { $manifest.filesUrl = $FilesUrl }
# Always a list, even of one state.
$manifest.states = @($entries | Sort-Object { $_.state })
[IO.File]::WriteAllText((Join-Path $Out 'manifest.json'), ($manifest | ConvertTo-Json -Depth 4), $utf8)
Write-Host "Manifest written to $(Join-Path $Out 'manifest.json')"
