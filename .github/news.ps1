<#
  Stalzone Matter DB - the news on the front page. GitHub runs this together with the prices (workflows/prices.yml).

  It reads EXBO's official posts from Steam's public news API and the newest videos from YouTube's public feed, and puts
  title, date, the first lines, a link and a small picture into news.json and pics/ on the branch "news", where the app
  looks for them. That branch always holds a single version. The full posts stay where they are: the app links to them.

  No key is needed.
#>
param(
    [string]$Work = (Join-Path ([IO.Path]::GetTempPath()) 'stalzone-news'),
    [string]$Remote = "https://github.com/$env:GITHUB_REPOSITORY.git",
    [int]$Count = 100,              # posts kept; the rest is only for tests
    [string]$PostsUrl = 'https://api.steampowered.com/ISteamNews/GetNewsForApp/v2/?appid=1818450&maxlength=0&feeds=steam_community_announcements',
    [string]$VideosUrl = 'https://www.youtube.com/feeds/videos.xml?channel_id=UC5OSsDf7iwZrGD-Wq0YQMVA',
    [string]$PicturesUrl = 'https://clan.akamai.steamstatic.com/images',
    [string]$StillsUrl = 'https://i.ytimg.com/vi',
    [DateTime]$Now = [DateTime]::UtcNow
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Drawing
$utf8 = New-Object Text.UTF8Encoding $false
$env:GIT_TERMINAL_PROMPT = '0'
$Now = $Now.ToUniversalTime()
$epoch = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)

# As for the prices: on the schedule only a run between 09:00 and 10:00 UTC counts as failed, so there is no flood of e-mails.
function Stop-Run([string]$text) {
    $loud = $env:GITHUB_EVENT_NAME -ne 'schedule' -or $Now.Hour -eq 9
    Write-Host "::$(if ($loud) { 'error' } else { 'warning' })::$text"
    exit $(if ($loud) { 1 } else { 0 })
}
trap { Stop-Run "News stopped: $($_.Exception.Message)" }

function Invoke-Git {
    $was = $ErrorActionPreference; $ErrorActionPreference = 'Continue'      # git reports progress on the error channel
    try { & git @args } finally { $ErrorActionPreference = $was }
    if ($LASTEXITCODE -ne 0) { throw "git $($args | Where-Object { $_ -in 'ls-remote', 'fetch', 'init', 'add', 'commit', 'push', 'checkout' } | Select-Object -First 1) did not work (code $LASTEXITCODE)" }
}
function Read-Url([string]$url) {           # three tries; returns the bytes
    for ($try = 1; ; $try++) {
        $web = New-Object Net.WebClient
        $web.Headers.Add('User-Agent', 'StalzoneMatterDB')
        try { return , $web.DownloadData($url) }
        catch {
            $why = $_.Exception; while ($why.InnerException -and $why -isnot [Net.WebException]) { $why = $why.InnerException }
            $code = if ($why.Response) { [int]$why.Response.StatusCode } else { 0 }
            if ($try -ge 3 -or ($code -ge 400 -and $code -lt 500 -and $code -ne 429)) { throw $why }
            Start-Sleep -Seconds (3 * $try)
        } finally { $web.Dispose() }
    }
}
function Get-Unix([DateTime]$t) { return [long][Math]::Floor(($t - $epoch).TotalSeconds) }

# ---- text
# Some titles have Cyrillic letters inside English words that only look Latin. They break the search for "changes".
$alike = @{}
$i = 0; foreach ($code in 0x430, 0x435, 0x43E, 0x440, 0x441, 0x443, 0x445, 0x410, 0x412, 0x415, 0x41A, 0x41C, 0x41D, 0x41E, 0x420, 0x421, 0x422, 0x425) { $alike["$([int]$code)"] = 'aeopcyxABEKMHOPCTX'[$i]; $i++ }
function Repair-Words([string]$text) {
    return Set-GameName ([regex]::Replace($text, '[A-Za-z\u0400-\u04FF]+', {
        param($m)
        if ($m.Value -cnotmatch '[A-Za-z]' -or $m.Value -cnotmatch '[\u0400-\u04FF]') { return $m.Value }
        return -join ($m.Value.ToCharArray() | ForEach-Object { $c = $alike["$([int]$_)"]; if ($c) { $c } else { $_ } })
    }))
}
# The game's old international name is not used anywhere in the app: it is written as STALZONE.
function Set-GameName([string]$text) {
    return [regex]::Replace($text, '(?i)stal[\s-]*craft', {
        param($m)
        if ($m.Value -cmatch '^[A-Z\s-]+$') { 'STALZONE' } elseif ($m.Value -cmatch '^[A-Z]') { 'Stalzone' } else { 'stalzone' }
    })
}
# Steam's markup -> one plain line
function Get-Plain([string]$text) {
    $text = [regex]::Replace($text, '(?is)\[(img|previewyoutube|video)\b[^\]]*\].*?\[/\1\]', ' ')
    $text = [regex]::Replace($text, '(?i)\[\*\]', " $([char]0x2022) ")
    $text = [regex]::Replace($text, '(?i)\[/?(p|h\d|list|olist|quote|table|tr|td|th|hr|expand|carousel|img|previewyoutube|video)\b[^\]]*\]', ' ')
    $text = [regex]::Replace($text, '(?i)\[/?(b|i|u|s|strike|url|dynamiclink|color|size|center|spoiler|code|c|noparse|\*)(=[^\]]*| [^\]]*)?\]', '')
    $text = [Net.WebUtility]::HtmlDecode(($text -replace '\\([\[\]])', '$1'))
    $text = [regex]::Replace($text, 'https?://\S+', ' ')
    $text = [regex]::Replace($text, '[\s\u200B\uFEFF]+', ' ').Trim()
    return Set-GameName ([regex]::Replace($text, '(?i)\s*(Respectfully|Best regards|Sincerely|Kind regards),?\s*(the\s+)?EXBO( Team)?\.?\s*$', ''))
}
function Get-Start([string]$text, [int]$max = 260) {
    if ($text.Length -le $max) { return $text }
    $cut = $text.LastIndexOf(' ', $max)
    if ($cut -lt $max / 2) { $cut = $max }
    return $text.Substring(0, $cut).TrimEnd(' ', ',', ';', ':', '.', '-', [char]0x2022) + [char]0x2026
}

# ---- server maintenance
# "16 December, 2026  08:00 - 10:30 (CET) ... 03:00 PM - 05:30 PM (GMT+8)": the first line gives the times, and GMT+8, which
# has no summer time, tells how far Central European Time is from UTC that day. Nothing is returned if it can't be read.
function Get-Maintenance([string]$text, [DateTime]$posted) {
    $m = [regex]::Match($text, '(?i)extended\s+until\s+(\d{1,2}):(\d\d)\s*\(?(UTC|GMT)\b(?!\+)')
    if ($m.Success) {
        $to = $posted.Date.AddHours([int]$m.Groups[1].Value).AddMinutes([int]$m.Groups[2].Value)
        if ($to -lt $posted) { $to = $to.AddDays(1) }
        return @($posted, $to)
    }
    $day = [regex]::Match($text, '(?i)\b(\d{1,2})\s+(January|February|March|April|May|June|July|August|September|October|November|December),?\s+(\d{4})')
    $at = [regex]::Match($text, '(?i)\b(\d{1,2}):(\d\d)\s*[-\u2013\u2014]\s*(\d{1,2}):(\d\d)\s*\(?(CET|CEST|UTC|GMT)\b(?!\+)')
    if (-not $day.Success -or -not $at.Success) { return $null }
    $date = [DateTime]::MinValue
    if (-not [DateTime]::TryParseExact("$($day.Groups[1].Value) $($day.Groups[2].Value) $($day.Groups[3].Value)", 'd MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal', [ref]$date)) { return $null }
    $zone = switch ($at.Groups[5].Value.ToUpper()) { 'CET' { 1 } 'CEST' { 2 } default { 0 } }
    $east = [regex]::Match($text, '(?i)\b(\d{1,2}):(\d\d)\s*(AM|PM)?\s*[-\u2013\u2014]\s*\d{1,2}:\d\d\s*(AM|PM)?\s*\(GMT\+8\)')
    if ($zone -and $east.Success) {
        $h = [int]$east.Groups[1].Value
        if ($east.Groups[3].Value) { $h = $h % 12; if ($east.Groups[3].Value -eq 'PM') { $h += 12 } }
        $off = 8 - (($h - [int]$at.Groups[1].Value + 24) % 24)
        if ($off -eq 1 -or $off -eq 2) { $zone = $off }
    }
    $from = $date.AddHours([int]$at.Groups[1].Value - $zone).AddMinutes([int]$at.Groups[2].Value)
    $to = $date.AddHours([int]$at.Groups[3].Value - $zone).AddMinutes([int]$at.Groups[4].Value)
    if ($to -le $from) { $to = $to.AddDays(1) }
    if (($from - $posted).TotalDays -gt 14 -or ($posted - $to).TotalDays -gt 2) { return $null }      # a date that makes no sense
    return @($from, $to)
}

# ---- pictures: EXBO's are about 2.4 MB each, so small copies are made, once
$branch = Join-Path $Work 'branch'; $pics = Join-Path $branch 'pics'
$jpeg = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
$quality = New-Object Drawing.Imaging.EncoderParameters 1
$quality.Param[0] = New-Object Drawing.Imaging.EncoderParameter([Drawing.Imaging.Encoder]::Quality, [long]80)
$made = 0; $missed = 0
function Get-Picture([string]$name, [string[]]$urls) {      # returns the file's address in the branch, or nothing
    $file = Join-Path $pics $name
    if (Test-Path -LiteralPath $file) { return "pics/$name" }
    foreach ($url in $urls) {
        $in = $null; $big = $null; $small = $null; $g = $null
        try {
            $in = New-Object IO.MemoryStream(, (Read-Url $url))
            $big = [Drawing.Image]::FromStream($in)
            $scale = [Math]::Min(1.0, [Math]::Min(640.0 / $big.Width, 640.0 / $big.Height))      # 1.0: with 1 it would count in whole numbers
            $w = [Math]::Max(1, [int]($big.Width * $scale)); $h = [Math]::Max(1, [int]($big.Height * $scale))
            $small = New-Object Drawing.Bitmap($w, $h, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
            $g = [Drawing.Graphics]::FromImage($small)
            $g.Clear([Drawing.Color]::FromArgb(22, 26, 23))
            $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
            $g.DrawImage($big, 0, 0, $w, $h)
            $small.Save($file, $jpeg, $quality)
            $script:made++
            return "pics/$name"
        } catch { $script:why = $_.Exception.Message }
        finally { foreach ($x in $g, $small, $big, $in) { if ($x) { $x.Dispose() } } }
    }
    $script:missed++
    return $null
}

# ---- what is online now
if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
$null = New-Item -ItemType Directory -Force $branch
if ($env:GITHUB_TOKEN) {
    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
    $env:GIT_CONFIG_VALUE_0 = 'AUTHORIZATION: basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$env:GITHUB_TOKEN"))
}
Invoke-Git -C $branch init -q -b news
Invoke-Git -C $branch config core.autocrlf false
$old = @()
if (@(Invoke-Git -C $branch ls-remote --heads $Remote news).Count) {
    Invoke-Git -C $branch fetch -q --depth 1 $Remote news
    Invoke-Git -C $branch --work-tree=$branch checkout -q FETCH_HEAD -- .
    try { $old = @((ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $branch 'news.json')))).posts) } catch { $old = @() }
}
$null = New-Item -ItemType Directory -Force $pics

# ---- EXBO's posts on Steam
$answer = ConvertFrom-Json ($utf8.GetString((Read-Url "$PostsUrl&count=$Count")))
$raw = @($answer.appnews.newsitems | Where-Object { $_.gid -match '^\d+$' -and $_.title -and $_.feedname -eq 'steam_community_announcements' })
if ($raw.Count -lt 1) { throw "Steam's answer had no posts in it" }
$posts = @(foreach ($p in $raw) {
    $title = (Repair-Words ([Net.WebUtility]::HtmlDecode([string]$p.title))).Trim()
    $text = Get-Plain ([string]$p.contents)
    $when = $epoch.AddSeconds([long]$p.date)
    $test = "$title $text" -cmatch '\bOTS\b|(?i:open test server)'                    # the test server is not the game
    $back = "$title. $text" -match 'servers are (now |already )?(back online|online|available)|maintenance (is|has been|was) (now )?(completed?|finished|over)\b'
    if ($title -match 'ban ?list|cheater') { $text = ($text -split [char]0x2022)[0].Trim() }      # not the players' names
    $kind = if ($title -match 'maintenance' -or $text -match 'will be performing (server )?maintenance') { 'maint' }
        elseif ($title -match 'patch ?notes?|hot ?fix|\bchange(s|d)\b|\bfix(es|ed)\b' -or @($p.tags) -contains 'patchnotes') { 'patch' }
        else { 'news' }
    $one = [ordered]@{ id = "s$($p.gid)"; t = [long]$p.date; k = $kind; h = $title; x = (Get-Start $text)
        u = "https://store.steampowered.com/news/externalpost/steam_community_announcements/$($p.gid)" }
    if (-not $test -and $back) { $one.m = 'up' }
    elseif (-not $test -and $kind -eq 'maint') {
        $one.m = 'plan'
        $time = Get-Maintenance $text $when
        if ($time) { $one.from = Get-Unix $time[0]; $one.to = Get-Unix $time[1] }
    }
    $img = [regex]::Match([string]$p.contents, '\{STEAM_CLAN_IMAGE\}(/\d+/([0-9a-f]{20})[0-9a-f]*\.(?:png|jpe?g|gif))')
    $vid = [regex]::Match([string]$p.contents, '(?i)\[previewyoutube="?([A-Za-z0-9_-]{11})\b')
    $pic = if ($img.Success -and (-not $vid.Success -or $img.Index -lt $vid.Index)) { Get-Picture "$($img.Groups[2].Value).jpg" @("$PicturesUrl$($img.Groups[1].Value)") }
        elseif ($vid.Success) { Get-Picture "y-$($vid.Groups[1].Value).jpg" @("$StillsUrl/$($vid.Groups[1].Value)/maxresdefault.jpg", "$StillsUrl/$($vid.Groups[1].Value)/mqdefault.jpg") }
    if ($pic) { $one.p = $pic }
    $one
})

# ---- the videos; if YouTube doesn't answer, the known ones stay
$videos = @()
try {
    $feed = New-Object Xml.XmlDocument
    $feed.XmlResolver = $null
    $feed.LoadXml($utf8.GetString((Read-Url $VideosUrl)).TrimStart([char]0xFEFF))
    $videos = @(foreach ($e in $feed.GetElementsByTagName('entry')) {
        $id = [string]$e.GetElementsByTagName('yt:videoId')[0].InnerText
        if ($id -notmatch '^[A-Za-z0-9_-]{11}$') { continue }
        $when = [DateTimeOffset]::Parse($e.GetElementsByTagName('published')[0].InnerText, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
        $title = (Repair-Words ([string]$e.GetElementsByTagName('title')[0].InnerText)) -replace '\s*\|\s*STALZONE(\s*\|\s*ENG)?\s*$', ''
        $one = [ordered]@{ id = "y$id"; t = (Get-Unix $when); k = 'video'; h = $title.Trim(); x = ''; u = "https://www.youtube.com/watch?v=$id" }
        $pic = Get-Picture "y-$id.jpg" @("$StillsUrl/$id/maxresdefault.jpg", "$StillsUrl/$id/mqdefault.jpg")
        if ($pic) { $one.p = $pic }
        $one
    })
} catch { Write-Host "::warning::YouTube's videos could not be read: $($_.Exception.Message)" }
if (-not $videos.Count) { $videos = @($old | Where-Object { $_.k -eq 'video' }) }

# ---- online with it
$all = @(@($posts) + @($videos) | Sort-Object { -[long]$_.t })
$json = ConvertTo-Json ([ordered]@{ at = $Now.ToString('yyyy-MM-ddTHH:mm:ssZ'); posts = $all }) -Depth 5 -Compress
[IO.File]::WriteAllText((Join-Path $branch 'news.json'), $json, $utf8)
$used = @{}; foreach ($p in $all) { if ($p.p) { $used[[string]$p.p] = 1 } }
foreach ($f in [IO.Directory]::GetFiles($pics)) { if (-not $used["pics/$([IO.Path]::GetFileName($f))"]) { [IO.File]::Delete($f) } }
Invoke-Git -C $branch config user.name 'github-actions[bot]'
Invoke-Git -C $branch config user.email '41898282+github-actions[bot]@users.noreply.github.com'
Invoke-Git -C $branch add -A
Invoke-Git -C $branch commit -q -m "News $($Now.ToString('yyyy-MM-dd HH:mm')) UTC"
Invoke-Git -C $branch push -q --force $Remote HEAD:refs/heads/news
$have = @{}; foreach ($p in $old) { $have[[string]$p.id] = 1 }
Write-Host "Online: news.json, $([Math]::Round($json.Length / 1KB)) KB, $($posts.Count) posts and $($videos.Count) videos, $(@($all | Where-Object { -not $have[[string]$_.id] }).Count) new. Pictures: $($used.Count), $made made now."
if ($missed) { Write-Host "::warning::$missed pictures could not be made ($why). The next run tries again." }
exit 0
