<#
  Stalzone Matter DB - the automatic EU prices. GitHub runs this once or twice an hour (workflows/prices.yml).

  It reads the new auction sales from EXBO's official API with update.ps1, and puts the result in prices.json on the
  branch "prices", where the app looks for it. That branch always holds a single version, so the project doesn't grow.
  The other items are read in turns, a few hundred per run, into market.json; history/ has the typical price of each item
  for each day. emission.json has the emissions on the EU server. A price list in data/prices.js, if publish.cmd uploaded one, is read every time.

  The EXBO access comes from two GitHub secrets, EXBO_CLIENT_ID and EXBO_CLIENT_SECRET. It is never written to a file.
#>
param(
    [Parameter(Mandatory = $true)][string]$SalesFile,
    [string]$Root = (Split-Path $PSScriptRoot),
    [string]$Work = (Join-Path ([IO.Path]::GetTempPath()) 'stalzone-prices'),
    [string]$Remote = "https://github.com/$env:GITHUB_REPOSITORY.git",
    [string]$ApiBase = "",          # the rest is only for tests
    [string]$PricesFile = "",
    [int]$PauseMs = 400,
    [int]$MarketCount = 900,
    [int]$Ahead = 8,                # requests on the way at once: about 80 a minute, EXBO allows 400
    [double]$MaxMinutes = 20,       # GitHub ends the run after 28: before that, what was read has to be saved
    [DateTime]$Now = [DateTime]::UtcNow
)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding $false
$env:GIT_TERMINAL_PROMPT = '0'

# GitHub sends an e-mail for every failed run. On the schedule that would be dozens a day, so there only the runs between
# 09:00 and 10:00 UTC count as failed; the others just say what went wrong.
function Stop-Run([string]$text) {
    $loud = $env:GITHUB_EVENT_NAME -ne 'schedule' -or $Now.Hour -eq 9
    Write-Host "::$(if ($loud) { 'error' } else { 'warning' })::$text"
    exit $(if ($loud) { 1 } else { 0 })
}
trap { Stop-Run "Stopped: $($_.Exception.Message)" }

function Invoke-Git {
    $was = $ErrorActionPreference; $ErrorActionPreference = 'Continue'      # git reports progress on the error channel
    try { & git @args } finally { $ErrorActionPreference = $was }
    if ($LASTEXITCODE -ne 0) { throw "git $($args | Where-Object { $_ -in 'ls-remote', 'fetch', 'init', 'add', 'commit', 'push', 'show' } | Select-Object -First 1) did not work (code $LASTEXITCODE)" }
}
function Get-Time($text) {
    $when = [DateTime]::MinValue
    $null = [DateTime]::TryParse([string]$text, [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal', [ref]$when)
    return $when
}
function Get-Newest($book) { $a = Get-Time $book.fresh; $b = Get-Time $book.othersAt; if ($a -gt $b) { $a } else { $b } }

if (-not $env:EXBO_CLIENT_ID -or -not $env:EXBO_CLIENT_SECRET) {
    $text = 'No EXBO access yet: add the secrets EXBO_CLIENT_ID and EXBO_CLIENT_SECRET under Settings > Secrets and variables > Actions.'
    if ($env:GITHUB_EVENT_NAME -eq 'workflow_dispatch') { Stop-Run $text }
    Write-Host "::notice::$text"
    exit 0
}

# ---- a small copy of the app's data folder to work in
$SalesFile = [IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $SalesFile))
if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
$null = New-Item -ItemType Directory -Force (Join-Path $Work 'data'), (Join-Path $Work 'branch')
$branch = Join-Path $Work 'branch'; $prices = Join-Path $Work 'data\prices.js'; $list = Join-Path $Work 'price-items.txt'
Copy-Item (Join-Path $Root 'data\core.js') (Join-Path $Work 'data')

$json = [IO.File]::ReadAllText((Join-Path $Root 'data\prices.js')) -replace '^\s*var SZ_PRICES = ', '' -replace ';\s*$', ''
$book = ConvertFrom-Json $json
if ($null -ne $book.watch) {        # the price list from the PC version, with its time
    $lines = @('# the price list in data/prices.js') + @($book.watch | Where-Object { $_ })
    [IO.File]::WriteAllText($list, ($lines -join "`n"), $utf8)
    [IO.File]::SetLastWriteTimeUtc($list, (Get-Time $book.watchAt))
}

# ---- what is online now; it is the start, unless the PC published something newer
if ($env:GITHUB_TOKEN) {
    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
    $env:GIT_CONFIG_VALUE_0 = 'AUTHORIZATION: basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$env:GITHUB_TOKEN"))
}
Invoke-Git -C $branch init -q -b prices
Invoke-Git -C $branch config core.autocrlf false
if (@(Invoke-Git -C $branch ls-remote --heads $Remote prices).Count) {
    Invoke-Git -C $branch fetch -q --depth 1 $Remote prices
    Invoke-Git -C $branch --work-tree=$branch checkout -q FETCH_HEAD -- .
    $old = [IO.File]::ReadAllText((Join-Path $branch 'prices.json'))
    try { $oldBook = ConvertFrom-Json $old } catch { $oldBook = $null }
    if ($oldBook -and (Get-Newest $oldBook) -gt (Get-Newest $book)) { $json = $old; $book = $oldBook }
}
$before = Get-Newest $book
[IO.File]::WriteAllText($prices, "var SZ_PRICES = $json;", $utf8)

# ---- the new sales
$more = @{}; if ($ApiBase) { $more.ApiBase = $ApiBase }; if ($PricesFile) { $more.PricesFile = $PricesFile }
$failed = $null
$market = Join-Path $branch 'market.json'; $emission = Join-Path $branch 'emission.json'
function Get-Stamp { return (@($market, $emission) | ForEach-Object { if (Test-Path $_) { (Get-FileHash $_).Hash } else { '-' } }) -join ' ' }
$was = Get-Stamp
try {
    & (Join-Path $PSScriptRoot 'update.ps1') -PricesOnly -Unattended -OutDir $Work -ListFile $list -SalesFile $SalesFile -MarketFile $market -HistoryDir (Join-Path $branch 'history') -EmissionFile $emission -MarketCount $MarketCount -Ahead $Ahead -PauseMs $PauseMs -MaxMinutes $MaxMinutes @more
} catch { $failed = $_.Exception }

# ---- online with it, also when only a part could be read
$json = [IO.File]::ReadAllText($prices) -replace '^var SZ_PRICES = ', '' -replace ';$', ''
$book = ConvertFrom-Json $json
if ((Test-Path $market) -and [IO.File]::ReadAllText($market).Contains($env:EXBO_CLIENT_SECRET.Trim())) { throw 'the market file has the key in it, so nothing was uploaded' }
if ((Get-Newest $book) -gt $before -or (Get-Stamp) -ne $was) {
    if (@($book.items.PSObject.Properties).Count -lt 50) { throw 'the new price file has too few artefacts, so it was not used' }
    if ($json.Contains($env:EXBO_CLIENT_SECRET.Trim())) { throw 'the new price file has the key in it, so it was not used' }
    [IO.File]::WriteAllText((Join-Path $branch 'prices.json'), $json, $utf8)
    Invoke-Git -C $branch config user.name 'github-actions[bot]'
    Invoke-Git -C $branch config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    Invoke-Git -C $branch add -A
    Invoke-Git -C $branch commit -q -m "EU prices $($Now.ToString('yyyy-MM-dd HH:mm')) UTC"
    Invoke-Git -C $branch push -q --force $Remote HEAD:refs/heads/prices
    Write-Host "Online: prices.json, $([Math]::Round($json.Length / 1KB)) KB$(if (Test-Path $market) { ", market.json, $([Math]::Round((Get-Item $market).Length / 1KB)) KB" }), $(@(Get-ChildItem (Join-Path $branch 'history') -File -ErrorAction SilentlyContinue).Count) price histories"
} else { Write-Host 'Nothing new, so nothing was uploaded.' }

if ($failed -is [UnauthorizedAccessException]) { Stop-Run "$($failed.Message) Put the right Client ID and key in the two secrets." }
if ($failed) { Stop-Run "Not everything was read: $($failed.Message)" }
exit 0
