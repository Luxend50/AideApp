param([switch]$CheckOnly, [int]$Port = 0)

$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
[int]$configuredPort = 0
if ($Port -gt 0) { $configuredPort = $Port }
elseif ($env:DAYBOOK_PORT -and [int]::TryParse($env:DAYBOOK_PORT, [ref]$configuredPort)) { }
if ($configuredPort -lt 1 -or $configuredPort -gt 65535) {
  if ($configuredPort -ne 0) { throw 'The port must be between 1 and 65535.' }
  $configuredPort = 8787
}
$script:Port = $configuredPort
$script:BaseUrl = "http://localhost:$($script:Port)"
$script:GoogleRedirect = ''
$script:GoogleCallbackPort = 0
$script:MicrosoftRedirect = "$($script:BaseUrl)/"
$script:TokenPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\tokens.bin'
$script:ClientIdPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\client-ids.json'
$script:GoogleClientSecretPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\google-client-secret.bin'
$script:HasDataPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\hasdata.bin'
$script:PerigonPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\perigon.bin'
# State below is shared with request-handling runspaces, so every mutable value is a synchronized table.
$script:ClientIds = [hashtable]::Synchronized(@{
  google = [string]$env:GOOGLE_CLIENT_ID
  microsoft = [string]$env:MICROSOFT_CLIENT_ID
  googleSecret = ''
})
$script:TokenStore = [hashtable]::Synchronized(@{})
$script:AuthTransactions = [hashtable]::Synchronized(@{})
$script:BriefingCache = [hashtable]::Synchronized(@{})
$script:ApiCache = [hashtable]::Synchronized(@{})
$script:Locks = @{ Token = New-Object object; Jobs = New-Object object }
$script:CareerState = [hashtable]::Synchronized(@{
  Lock = New-Object object; Pool = $null; SourcePool = $null; Workers = New-Object System.Collections.ArrayList
  Generation = ''; Cv = ''; Preferences = ''; Region = 'all'; Status = 'idle'; Message = ''; Error = ''
  Warnings = @(); Results = @(); Postings = [hashtable]::Synchronized(@{}); EmbedCache = $null; EmbedCachePath = (Join-Path $env:LOCALAPPDATA 'PersonalAide\career-embeddings.tsv')
})
$script:Http = $null
$script:Listener = $null
$script:GoogleCallbackListener = $null

if ($CheckOnly) { return }

Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Net.Http
$securityProtocols = [Net.SecurityProtocolType]::Tls12
if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains 'Tls13') {
  $securityProtocols = $securityProtocols -bor [Enum]::Parse([Net.SecurityProtocolType], 'Tls13')
}
[Net.ServicePointManager]::SecurityProtocol = $securityProtocols
[Net.ServicePointManager]::DefaultConnectionLimit = 32
$script:Http = New-Object System.Net.Http.HttpClient
$script:Http.Timeout = [TimeSpan]::FromSeconds(30)

function ConvertTo-Base64Url {
  param([byte[]]$Bytes)
  return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-RandomToken {
  param([int]$Length = 32)
  $bytes = New-Object byte[] $Length
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
  return ConvertTo-Base64Url $bytes
}

function Encode-QueryValue {
  param([string]$Value)
  return [Uri]::EscapeDataString($Value)
}

function Start-GoogleCallbackListener {
  $lastError = $null
  for ($attempt = 0; $attempt -lt 10; $attempt++) {
    $probe = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $probe.Start()
    try { $port = [int]$probe.LocalEndpoint.Port } finally { $probe.Stop() }
    $listener = New-Object Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$port/")
    try {
      $listener.Start()
      $script:GoogleCallbackListener = $listener
      $script:GoogleCallbackPort = $port
      $script:GoogleRedirect = "http://127.0.0.1:$port"
      return
    } catch {
      $lastError = $_
      $listener.Close()
    }
  }
  throw $lastError
}

function Write-FileAtomic {
  param([string]$Path, [byte[]]$Bytes)
  $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::WriteAllBytes($temp, $Bytes)
    if (Test-Path -LiteralPath $Path) {
      [IO.File]::Replace($temp, $Path, [NullString]::Value)
    } else {
      [IO.File]::Move($temp, $Path)
    }
  } finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
  }
}

function Invoke-WithHasDataLock {
  param([scriptblock]$Action)
  $mutex = New-Object Threading.Mutex($false, 'Local\PersonalAideHasData')
  $locked = $false
  try {
    try { $locked = $mutex.WaitOne(30000) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Instagram settings are busy. Try again shortly.' }
    & $Action
  } finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
  }
}

function Read-HasDataState {
  if (-not (Test-Path -LiteralPath $script:HasDataPath)) {
    return [pscustomobject]@{ key = ''; accounts = @(); attempts = @(); leads = @(); failures = @(); failureDetails = @(); searchMode = 'popular' }
  }
  $encrypted = [IO.File]::ReadAllBytes($script:HasDataPath)
  $plain = [Security.Cryptography.ProtectedData]::Unprotect($encrypted, [Text.Encoding]::UTF8.GetBytes('PersonalAide.HasData.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
  $state = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json -ErrorAction Stop
  if ($null -eq $state -or $null -eq $state.accounts -or $null -eq $state.attempts -or $null -eq $state.leads -or $null -eq $state.failures) { throw 'Saved Instagram settings are invalid.' }
  if ($state.searchMode -ne 'popular') {
    $state.accounts = @(); $state.leads = @(); $state.failures = @()
    $state | Add-Member -NotePropertyName searchMode -NotePropertyValue 'popular' -Force
  }
  if ($null -eq $state.failureDetails) { $state | Add-Member -NotePropertyName failureDetails -NotePropertyValue @() -Force }
  return $state
}

function Write-HasDataState {
  param($State)
  $directory = Split-Path -Parent $script:HasDataPath
  if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
  $json = ConvertTo-Json -InputObject $State -Depth 8 -Compress
  $plain = [Text.Encoding]::UTF8.GetBytes($json)
  $encrypted = [Security.Cryptography.ProtectedData]::Protect($plain, [Text.Encoding]::UTF8.GetBytes('PersonalAide.HasData.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
  Write-FileAtomic $script:HasDataPath $encrypted
}

function Get-HasDataKeywords {
  return @('amman events', 'jordan events', [regex]::Unescape('#\u0641\u0639\u0627\u0644\u064a\u0627\u062a_\u0639\u0645\u0627\u0646'))
}

function ConvertFrom-HasDataReels {
  param($Response, [string]$Keyword)
  if ($null -eq $Response -or $Response.error -or $null -eq $Response.reels -or $Response.reels -isnot [array]) { throw 'HasData returned an unrecognized response.' }
  foreach ($post in $Response.reels) {
    $caption = [string]$post.caption
    $url = [string]$post.url
    if ($url -notmatch '^https://(www\.)?instagram\.com/(p|reel)/[a-zA-Z0-9_-]+/?$') { continue }
    if ($caption -notmatch '(?i)\b(event|concert|orchestra|workshop|exhibition|festival|market|theatre|theater|show|performance|tickets|register|registration|class|fair)\b|\u0641\u0639\u0627\u0644\u064a\u0629|\u0641\u0639\u0627\u0644\u064a\u0627\u062a|\u062d\u0641\u0644|\u0648\u0631\u0634\u0629|\u0645\u0639\u0631\u0636|\u0645\u0647\u0631\u062c\u0627\u0646') { continue }
    if ($caption -match '(?i)\b(party|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve)\b') { continue }
    $kind = 'Possible event'
    if ($caption -match '(?i)\b(concert|orchestra)\b') { $kind = 'Possible concert' }
    elseif ($caption -match '(?i)\b(workshop|class)\b') { $kind = 'Possible workshop' }
    elseif ($caption -match '(?i)\b(exhibition|fair|market|festival)\b') { $kind = 'Possible exhibition or market' }
    $possibleDate = ''
    $dates = [regex]::Matches($caption, '(?i)\b(?:\d{4}-\d{2}-\d{2}|\d{1,2}\s+(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s*,?\s*\d{4}|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+\d{1,2}\s*,?\s*\d{4})\b')
    if ($dates.Count -eq 1) {
      $date = [datetime]::MinValue
      [string[]]$formats = @('yyyy-MM-dd', 'd MMM yyyy', 'd MMMM yyyy', 'MMM d yyyy', 'MMMM d yyyy')
      if ([datetime]::TryParseExact(($dates[0].Value -replace ',', '' -replace '\s+', ' '), $formats, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) { $possibleDate = $date.ToString('yyyy-MM-dd') }
    }
    $account = [string]$post.ownerUsername
    if ($account -notmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.]{0,29}$' -or $account.EndsWith('.') -or $account.Contains('..')) { $account = '' }
    [pscustomobject]@{ keyword = $Keyword; account = $account; url = $url; kind = $kind; possibleDate = $possibleDate }
  }
}

function Get-HasDataSettings {
  Invoke-WithHasDataLock {
    $state = Read-HasDataState
    [pscustomobject]@{ configured = -not [string]::IsNullOrWhiteSpace([string]$state.key); keywords = @(Get-HasDataKeywords) }
  }
}

function Get-HasDataFailureReason {
  param([int]$StatusCode, [bool]$DuringParsing)
  if ($DuringParsing) { return 'HasData returned an error or an unexpected response.' }
  if ($StatusCode -in @(401, 403)) { return "HasData rejected the key or access (HTTP $StatusCode)." }
  if ($StatusCode -eq 402) { return 'HasData reported a billing or credit problem (HTTP 402).' }
  if ($StatusCode -eq 429) { return 'HasData reported a request or credit limit (HTTP 429).' }
  if ($StatusCode -ge 500 -and $StatusCode -le 599) { return "HasData reported a server error (HTTP $StatusCode)." }
  if ($StatusCode -gt 0) { return "HasData request failed (HTTP $StatusCode)." }
  return 'The request failed before a recognizable HTTP response; check the connection.'
}

function Set-HasDataSettings {
  param($Context)
  if ($Context.Request.ContentLength64 -gt 8192 -or $Context.Request.ContentType -notlike 'application/json*') { throw 'Send Instagram settings as JSON.' }
  $reader = New-Object IO.StreamReader($Context.Request.InputStream, $Context.Request.ContentEncoding)
  try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
  if ($body.Length -gt 8192) { throw 'Instagram settings are too large.' }
  try { $settings = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Instagram settings were not valid JSON.' }
  $key = ([string]$settings.key).Trim()
  if ($key.Length -gt 512 -or ($key -and $key -notmatch '^[\x21-\x7e]+$')) { throw 'The HasData API key is invalid.' }
  Invoke-WithHasDataLock {
    $state = Read-HasDataState
    if ($settings.disconnect -eq $true) {
      $state.key = ''; $state.accounts = @(); $state.leads = @(); $state.failures = @(); $state.failureDetails = @()
    } else {
      if ($key) { $state.key = $key }
      if (-not $state.key) { throw 'Enter a HasData API key.' }
    }
    Write-HasDataState $state
  }
}

function Get-HasDataLeads {
  Invoke-WithHasDataLock {
    $state = Read-HasDataState
    if (-not $state.key) {
      return [pscustomobject]@{ configured = $false; leads = @(); warnings = @() }
    }
    $now = [datetime]::UtcNow
    $cutoff = $now.AddHours(-24)
    $state.attempts = @($state.attempts | Where-Object {
      $parsed = [datetime]::MinValue
      [datetime]::TryParse([string]$_.at, [ref]$parsed) -and $parsed.ToUniversalTime() -gt $cutoff
    })
    $warnings = @()
    foreach ($keyword in @(Get-HasDataKeywords)) {
      if (@($state.attempts | Where-Object { $_.keyword -eq $keyword }).Count -gt 0) { continue }
      if ($state.attempts.Count -ge 3) { $warnings += "Daily request limit reached before searching '$keyword'."; continue }
      $state.attempts = @($state.attempts) + @([pscustomobject]@{ keyword = $keyword; at = $now.ToString('o') })
      Write-HasDataState $state
      $duringParsing = $false
      try {
        $uri = 'https://api.hasdata.com/scrape/instagram/popular?keyword=' + (Encode-QueryValue $keyword)
        $response = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ 'x-api-key' = [string]$state.key } -TimeoutSec 12 -MaximumRedirection 0
        $duringParsing = $true
        $leads = @(ConvertFrom-HasDataReels $response $keyword)
        $state.leads = @($state.leads | Where-Object { $_.keyword -ne $keyword }) + $leads
        $state.failures = @($state.failures | Where-Object { $_ -ne $keyword })
        $state.failureDetails = @($state.failureDetails | Where-Object { $_.keyword -ne $keyword })
      } catch {
        if ($state.failures -notcontains $keyword) { $state.failures = @($state.failures) + @($keyword) }
        $statusCode = 0
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $statusCode = [int]$_.Exception.Response.StatusCode }
        $reason = Get-HasDataFailureReason $statusCode $duringParsing
        $state.failureDetails = @($state.failureDetails | Where-Object { $_.keyword -ne $keyword }) + @([pscustomobject]@{ keyword = $keyword; reason = $reason })
      }
      Write-HasDataState $state
    }
    foreach ($keyword in @($state.failures)) {
      $detail = @($state.failureDetails | Where-Object { $_.keyword -eq $keyword } | Select-Object -First 1)
      $reason = if ($detail.Count) { [string]$detail[0].reason } else { 'The earlier error details were not recorded.' }
      $warnings += "Could not search '$keyword'. $reason Saved results may be stale; the next attempt is after 24 hours."
    }
    $seen = @{}
    $uniqueLeads = @($state.leads | Where-Object { if ($seen.ContainsKey($_.url)) { $false } else { $seen[$_.url] = $true; $true } })
    [pscustomobject]@{ configured = $true; leads = $uniqueLeads; warnings = @($warnings) }
  }
}

function Invoke-WithPerigonLock {
  param([scriptblock]$Action)
  $mutex = New-Object Threading.Mutex($false, 'Local\PersonalAidePerigon')
  $locked = $false
  try {
    try { $locked = $mutex.WaitOne(30000) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Perigon settings are busy. Try again shortly.' }
    & $Action
  } finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
  }
}

function Repair-PerigonCaptionEncoding {
  param([string]$Text)
  if ($Text -notmatch '(?:[\u00D8-\u00DB][\u0080-\u00BF]){2,}') { return $Text }
  return [regex]::Replace($Text, '(?:[\u00D8-\u00DB][\u0080-\u00BF])+', {
    param($match)
    [Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(28591).GetBytes($match.Value))
  })
}

function Read-PerigonState {
  if (-not (Test-Path -LiteralPath $script:PerigonPath)) {
    return [pscustomobject]@{ key = ''; attempts = @(); leads = @(); failed = $false; scope = 'jordan-v1'; needsRescan = $false }
  }
  $encrypted = [IO.File]::ReadAllBytes($script:PerigonPath)
  $plain = [Security.Cryptography.ProtectedData]::Unprotect($encrypted, [Text.Encoding]::UTF8.GetBytes('PersonalAide.Perigon.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
  $state = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json -ErrorAction Stop
  if ($null -eq $state -or $null -eq $state.attempts -or $null -eq $state.leads -or $null -eq $state.failed) { throw 'Saved Perigon settings are invalid.' }
  if ($state.scope -ne 'jordan-v1') {
    $hadLeads = @($state.leads).Count -gt 0
    $state.leads = @()
    $state | Add-Member -NotePropertyName scope -NotePropertyValue 'jordan-v1' -Force
    $state | Add-Member -NotePropertyName needsRescan -NotePropertyValue $hadLeads -Force
  }
  if ($null -eq $state.needsRescan) { throw 'Saved Perigon settings are invalid.' }
  foreach ($lead in $state.leads) {
    if ($lead.PSObject.Properties['context'] -and $lead.context -is [string]) {
      $lead.context = Repair-PerigonCaptionEncoding $lead.context
    }
  }
  return $state
}

function Write-PerigonState {
  param($State)
  $directory = Split-Path -Parent $script:PerigonPath
  if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
  $json = ConvertTo-Json -InputObject $State -Depth 8 -Compress
  $encrypted = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($json), [Text.Encoding]::UTF8.GetBytes('PersonalAide.Perigon.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
  Write-FileAtomic $script:PerigonPath $encrypted
}

function Get-PerigonKeywords {
  return @('amman events', 'amman concert', 'amman workshop', 'amman market', 'jordan events',
    [regex]::Unescape('\u0641\u0639\u0627\u0644\u064a\u0627\u062a \u0639\u0645\u0627\u0646'),
    [regex]::Unescape('\u0641\u0639\u0627\u0644\u064a\u0627\u062a \u0627\u0644\u0623\u0631\u062f\u0646'))
}

function ConvertTo-PerigonTimestamp {
  param($Value)
  if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
  if ($Value -is [datetime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) {
    return ([datetimeoffset]$Value).ToUniversalTime()
  }
  if ($Value -isnot [string] -or $Value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$') { return $null }
  $timestamp = [datetimeoffset]::MinValue
  if (-not [datetimeoffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$timestamp)) { return $null }
  return $timestamp.ToUniversalTime()
}

function Test-RecentPerigonTimestamp {
  param($Value, [datetimeoffset]$Now)
  $published = ConvertTo-PerigonTimestamp $Value
  return $null -ne $published -and $published -ge $Now.AddDays(-7) -and $published -le $Now
}

function ConvertFrom-PerigonPosts {
  param($Response)
  if ($null -eq $Response -or $Response.error -or ($null -ne $Response.status -and $Response.status -ne 200) -or $null -eq $Response.results -or $Response.results -isnot [array]) { throw 'Perigon returned an unrecognized response.' }
  foreach ($post in $Response.results) {
    $text = @([string]$post.caption, [string]$post.transcript) + @($post.onScreenText | Where-Object { $_ -is [string] })
    $combined = ($text -join ' ') -replace '\s+', ' '
    $combined = $combined.Trim()
    $reel = [pscustomobject]@{ caption = $combined; url = [string]$post.url; ownerUsername = [string]$post.profileHandle }
    foreach ($lead in @(ConvertFrom-HasDataReels ([pscustomobject]@{ reels = @($reel) }) 'Perigon')) {
      $context = if ($combined.Length -gt 320) { $combined.Substring(0, 317).TrimEnd() + '...' } else { $combined }
      $published = ConvertTo-PerigonTimestamp $post.publishedAt
      $publishedAt = if ($null -ne $published) { $published.ToString('o') } else { '' }
      $lead | Add-Member -NotePropertyName context -NotePropertyValue $context
      $lead | Add-Member -NotePropertyName publishedAt -NotePropertyValue $publishedAt
      $lead
    }
  }
}

function Get-PerigonResponse {
  param([string]$Uri, [string]$Key)
  $response = Invoke-WebRequest -Method Get -Uri $Uri -Headers @{ 'x-api-key' = $Key } -UseBasicParsing -TimeoutSec 12 -MaximumRedirection 0
  $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
  $json = $utf8.GetString($response.RawContentStream.ToArray()).TrimStart([char]0xFEFF)
  return $json | ConvertFrom-Json -ErrorAction Stop
}

function Get-PerigonSettings {
  Invoke-WithPerigonLock {
    $state = Read-PerigonState
    [pscustomobject]@{ configured = -not [string]::IsNullOrWhiteSpace([string]$state.key) }
  }
}

function Set-PerigonSettings {
  param($Context)
  if ($Context.Request.ContentLength64 -gt 8192 -or $Context.Request.ContentType -notlike 'application/json*') { throw 'Send Perigon settings as JSON.' }
  $reader = New-Object IO.StreamReader($Context.Request.InputStream, $Context.Request.ContentEncoding)
  try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
  if ($body.Length -gt 8192) { throw 'Perigon settings are too large.' }
  try { $settings = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Perigon settings were not valid JSON.' }
  $key = ([string]$settings.key).Trim()
  if ($key.Length -gt 512 -or ($key -and $key -notmatch '^[\x21-\x7e]+$')) { throw 'The Perigon API key is invalid.' }
  Invoke-WithPerigonLock {
    $state = Read-PerigonState
    if ($settings.disconnect -eq $true) {
      $state.key = ''; $state.leads = @(); $state.failed = $false; $state.needsRescan = $false
    } else {
      if ($key) { $state.key = $key }
      if (-not $state.key) { throw 'Enter a Perigon API key.' }
    }
    Write-PerigonState $state
  }
}

function Get-PerigonLeads {
  Invoke-WithPerigonLock {
    $state = Read-PerigonState
    if (-not $state.key) { return [pscustomobject]@{ configured = $false; leads = @(); warnings = @() } }
    $now = [datetimeoffset]::UtcNow
    $state.attempts = @($state.attempts | Where-Object {
      $parsed = [datetime]::MinValue
      [datetime]::TryParse([string]$_, [ref]$parsed) -and $parsed.ToUniversalTime() -gt $now.UtcDateTime.AddHours(-24)
    })
    $nextAttemptAt = $null
    if ($state.nextAttemptAt) {
      $nextAttemptAt = ConvertTo-PerigonTimestamp $state.nextAttemptAt
      if ($null -eq $nextAttemptAt) { throw 'Saved Perigon unlock time is invalid.' }
    }
    Write-PerigonState $state
    $canScan = if ($null -ne $nextAttemptAt) { $now -ge $nextAttemptAt } else { $state.attempts.Count -eq 0 }
    if ($canScan) {
      $state.attempts = @($now.ToString('o'))
      $state | Add-Member -NotePropertyName nextAttemptAt -NotePropertyValue $null -Force
      Write-PerigonState $state
      try {
        $query = @(Get-PerigonKeywords | ForEach-Object { 'keywords=' + (Encode-QueryValue $_) }) -join '&'
        $from = $now.AddDays(-7).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $uri = 'https://api.perigon.io/v1/social/instagram/posts?' + $query + '&country=JO&limit=100&from=' + (Encode-QueryValue $from)
        $response = Get-PerigonResponse $uri ([string]$state.key)
        $state.leads = @(ConvertFrom-PerigonPosts $response)
        $state.failed = $false
        $state.needsRescan = $false
      } catch {
        $state.failed = $true
      }
      Write-PerigonState $state
    }
    $warnings = @()
    if ($state.failed) { $warnings += 'Could not search Perigon; check your key, credits and connection. Saved results may be stale; the next attempt is after 24 hours.' }
    if ($state.needsRescan) { $warnings += 'Previous results were cleared because they were not restricted to Jordan. The updated search runs when the 24-hour limit permits.' }
    if ($null -ne $nextAttemptAt -and -not $canScan) { $warnings += "The next Perigon search is available at $($nextAttemptAt.UtcDateTime.ToString('yyyy-MM-dd HH:mm')) UTC." }
    $seen = @{}
    $undated = 0
    $uniqueLeads = @($state.leads | Where-Object {
      if ($null -eq (ConvertTo-PerigonTimestamp $_.publishedAt)) { $undated++; return $false }
      if (-not (Test-RecentPerigonTimestamp $_.publishedAt $now) -or $seen.ContainsKey($_.url)) { return $false }
      $seen[$_.url] = $true
      return $true
    })
    if ($undated) { $warnings += 'Some saved entries have no publication date and are hidden. A new search will find recent posts when the 24-hour limit permits.' }
    [pscustomobject]@{ configured = $true; leads = $uniqueLeads; warnings = @($warnings) }
  }
}

function ConvertFrom-InstagramEmbed {
  param([string]$Html)
  $match = [regex]::Match($Html, '(?s)<div class="Caption">(.*?)(?=<div class="CaptionComments"|</div>)')
  if (-not $match.Success) { throw 'Instagram did not provide a public caption.' }
  $caption = $match.Groups[1].Value -replace '(?s)^\s*<a\b[^>]*>.*?</a>', '' -replace '<[^>]+>', ' '
  $caption = ([Net.WebUtility]::HtmlDecode($caption) -replace '\s+', ' ').Trim()
  if (-not $caption) { throw 'Instagram did not provide a public caption.' }
  if ($caption.Length -gt 320) { return $caption.Substring(0, 317).TrimEnd() + '...' }
  return $caption
}

function Get-InstagramEmbed {
  param([string]$Url)
  $response = Invoke-WebRequest -Method Get -Uri $Url -UseBasicParsing -TimeoutSec 12 -MaximumRedirection 0
  $html = [Text.Encoding]::UTF8.GetString($response.RawContentStream.ToArray())
  return ConvertFrom-InstagramEmbed $html
}

function Get-PerigonEntryContext {
  param([string]$Url)
  if ($Url -notmatch '^https://(?:www\.)?instagram\.com/(p|reel)/([a-zA-Z0-9_-]+)/?$') { throw 'Invalid Instagram entry URL.' }
  $embedUrl = "https://www.instagram.com/$($Matches[1])/$($Matches[2])/embed/captioned/"
  $existing = Invoke-WithPerigonLock {
    $state = Read-PerigonState
    $lead = @($state.leads | Where-Object { $_.url -ceq $Url } | Select-Object -First 1)
    if (-not $lead.Count) { throw 'This entry is no longer in the saved Perigon results.' }
    return [string]$lead[0].context
  }
  if ($existing) { return [pscustomobject]@{ context = $existing } }
  $context = Get-InstagramEmbed $embedUrl
  Invoke-WithPerigonLock {
    $state = Read-PerigonState
    $leads = @($state.leads | Where-Object { $_.url -ceq $Url })
    if (-not $leads.Count) { throw 'This entry is no longer in the saved Perigon results.' }
    foreach ($lead in $leads) {
      if (-not $lead.context) { $lead | Add-Member -NotePropertyName context -NotePropertyValue $context -Force }
    }
    Write-PerigonState $state
    [pscustomobject]@{ context = [string]$leads[0].context }
  }
}

function Get-HttpStatusForError {
  param([string]$Message)
  if ($Message -eq 'not_connected' -or $Message -eq 'reauthorization_required') { return 401 }
  if ($Message -like '*not configured*') { return 503 }
  if ($Message -like '*(429)*' -or $Message -like '*HTTP 429*' -or $Message -like '*Too Many Requests*') { return 429 }
  return 502
}

function ConvertTo-FeedImageUrl {
  param([string]$Value)
  $uri = $null
  $value = [Net.WebUtility]::HtmlDecode($Value)
  if (-not [Uri]::TryCreate($value, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or -not $uri.IsDefaultPort -or $uri.UserInfo) { return '' }
  $hostName = $uri.DnsSafeHost.TrimEnd('.')
  $ip = $null
  if ([Net.IPAddress]::TryParse($hostName, [ref]$ip) -or $hostName -notmatch '\.' -or $hostName -match '\.(localhost|local|internal|test|invalid)$') { return '' }
  return $uri.AbsoluteUri
}

function Get-RssImage {
  param([System.Xml.XmlElement]$Item)
  $mediaNamespace = 'http://search.yahoo.com/mrss/'
  $nodes = @($Item.SelectNodes(".//*[namespace-uri()='$mediaNamespace' and (local-name()='thumbnail' or local-name()='content')] | ./enclosure"))
  foreach ($node in $nodes) {
    $candidate = [string]$node.GetAttribute('url')
    if ($node.LocalName -ne 'thumbnail') {
      $type = [string]$node.GetAttribute('type')
      $medium = [string]$node.GetAttribute('medium')
      if ($type -notlike 'image/*' -and $medium -ne 'image' -and (($type -or $medium) -or $candidate -notmatch '(?i)\.(jpe?g|png|gif|webp|avif)(\?|$)')) { continue }
    }
    $url = ConvertTo-FeedImageUrl $candidate
    if (-not $url) { continue }
    $credit = $node.SelectSingleNode(".//*[namespace-uri()='$mediaNamespace' and (local-name()='credit' or local-name()='copyright')]")
    if (-not $credit -and $node.ParentNode -ne $Item) {
      $credit = $node.ParentNode.SelectSingleNode("./*[namespace-uri()='$mediaNamespace' and (local-name()='credit' or local-name()='copyright')]")
    }
    if (-not $credit) {
      $sourceNode = $Item.SelectSingleNode('source')
      if ($sourceNode -and (ConvertTo-FeedImageUrl ([string]$sourceNode.GetAttribute('url'))) -eq $url) { $credit = $sourceNode }
    }
    return [pscustomobject]@{ url = $url; credit = if ($credit) { [string]$credit.InnerText } else { '' } }
  }
  $description = $Item.SelectSingleNode('description')
  if ($description) {
    $pattern = '<img\b[^>]*\bsrc\s*=\s*(?:"([^"]+)"|''([^'']+)'')'
    foreach ($match in [regex]::Matches([string]$description.InnerText, $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
      $candidate = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
      $url = ConvertTo-FeedImageUrl $candidate
      if ($url) { return [pscustomobject]@{ url = $url; credit = '' } }
    }
  }
  return [pscustomobject]@{ url = ''; credit = '' }
}

function ConvertFrom-RssFeed {
  param([string]$Content, [string]$Topic, [string]$Source, [int]$Max = 10)
  [xml]$feed = $Content
  if (-not $feed.SelectSingleNode('/rss/channel')) { throw 'The news source returned an invalid RSS feed.' }
  $articles = @()
  foreach ($item in @($feed.SelectNodes('/rss/channel/item'))) {
    $titleNode = $item.SelectSingleNode('title')
    $linkNode = $item.SelectSingleNode('link')
    $dateNode = $item.SelectSingleNode('pubDate')
    $descriptionNode = $item.SelectSingleNode('description')
    if (-not $titleNode -or -not $linkNode) { continue }
    $summary = ''
    if ($descriptionNode -and $Source -ne 'NPR') {
      $summary = [Net.WebUtility]::HtmlDecode([string]$descriptionNode.InnerText)
      $summary = [regex]::Replace($summary, '<[^>]*>', ' ')
      $summary = [regex]::Replace($summary, '\s+', ' ').Trim()
    }
    $image = Get-RssImage $item
    $articles += [pscustomobject]@{
      title = [string]$titleNode.InnerText
      url = [string]$linkNode.InnerText
      source = $Source
      published = if ($dateNode) { [string]$dateNode.InnerText } else { '' }
      summary = $summary
      topic = $Topic
      image = $image.url
      imageCredit = $image.credit
    }
    if ($articles.Count -ge $Max) { break }
  }
  return $articles
}

function Get-CachedValue {
  param([string]$Key, [int]$TtlMinutes, [scriptblock]$Producer)
  $entry = $script:ApiCache[$Key]
  if ($entry -and $entry.Expires -gt [DateTime]::UtcNow) { return $entry.Value }
  $value = & $Producer
  if ($script:ApiCache.Count -gt 300) { $script:ApiCache.Clear() }
  $script:ApiCache[$Key] = @{ Value = $value; Expires = [DateTime]::UtcNow.AddMinutes($TtlMinutes) }
  return $value
}

function Get-EventAttribute {
  param([string]$Html, [string]$Name)
  $match = [regex]::Match($Html, '(?:^|\s)' + [regex]::Escape($Name) + '="([^"]*)"')
  if ($match.Success) { return [Net.WebUtility]::HtmlDecode($match.Groups[1].Value) }
  return ''
}

function ConvertTo-EventDate {
  param([string]$Value)
  if ($Value -notmatch '^\d{4}-\d{2}-\d{2}') { return '' }
  $date = [datetime]::MinValue
  if (-not [datetime]::TryParseExact($Value.Substring(0, 10), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) { return '' }
  return $date.ToString('yyyy-MM-dd')
}

function ConvertFrom-EtathkaraEvents {
  param([string]$Content)
  try { $feed = $Content | ConvertFrom-Json -ErrorAction Stop } catch { throw 'eTathkara returned invalid event data.' }
  if ($feed.status -ne $true -or $null -eq $feed.data -or $feed.data -isnot [array]) { throw 'eTathkara returned an unrecognized events response.' }
  foreach ($item in $feed.data) {
    $title = [string]$item.eventNameEn
    $key = [string]$item.eventKey
    if ($item.eventCountry.scEnDesc -ne 'Jordan' -or -not $title -or $key -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') { continue }
    if ("$title $($item.eventType.scEnDesc)" -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
    $start = [datetime]::MinValue
    if (-not [datetime]::TryParseExact([string]$item.eventDate, 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$start)) { continue }
    $end = [datetime]::MinValue
    if (-not [datetime]::TryParseExact([string]$item.eventEndDate, 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$end) -or $end -lt $start) { $end = $start }
    $endDate = $end.ToString('yyyy-MM-dd')
    if (($end - $start).TotalHours -le 12) { $endDate = $start.ToString('yyyy-MM-dd') }
    [pscustomobject]@{
      title = $title; startDate = $start.ToString('yyyy-MM-dd'); endDate = $endDate
      time = $start.ToString('HH:mm'); venue = [string]$item.eventAddressEn
      city = [string]$item.eventCity.scEnDesc; url = "https://etathkara.com/$key"; source = 'eTathkara'
    }
  }
}

function Get-PlatinumlistEventUrls {
  param([string]$Content)
  if ($Content -match '(?i)queue-it|queueittoken|you are now in line' -or $Content -notmatch '(?i)Platinumlist') { throw 'Platinumlist returned an access gate or an unrecognized page.' }
  $links = [regex]::Matches($Content, 'https://jordan\.platinumlist\.net/event-tickets/\d+/[a-zA-Z0-9-]+')
  if ($links.Count -eq 0) { throw 'Platinumlist event listings could not be read.' }
  $links | ForEach-Object { $_.Value } | Select-Object -Unique
}

function ConvertFrom-PlatinumlistEventDetail {
  param([string]$Content, [string]$ExpectedUrl)
  if ($ExpectedUrl -notmatch '^https://jordan\.platinumlist\.net/event-tickets/\d+/[a-zA-Z0-9-]+$' -or $Content -match '(?i)queue-it|queueittoken|you are now in line') { throw 'Platinumlist returned an access gate or invalid event link.' }
  $heading = [regex]::Match($Content, '(?is)<h1\b[^>]*class="[^"]*\bevent-item__name-title\b[^"]*"[^>]*>(.*?)</h1>')
  $description = [regex]::Match($Content, '(?is)<meta\b[^>]*name="description"[^>]*>')
  $date = [regex]::Match($Content, '"datetime"\s*:\s*"(\d{4}-\d{2}-\d{2}) [0-2]\d:[0-5]\d"')
  $category = [regex]::Match($Content, '"event_category"\s*:\s*"([^"]*)"').Groups[1].Value
  if (-not $heading.Success -or -not $description.Success -or -not $date.Success) { throw 'Platinumlist event details could not be read.' }
  $title = [Net.WebUtility]::HtmlDecode(($heading.Groups[1].Value -replace '<[^>]+>', '')).Trim()
  $start = ConvertTo-EventDate $date.Groups[1].Value
  if (-not $title -or -not $start) { throw 'Platinumlist returned invalid event details.' }
  if ("$title $category" -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { return }
  $descriptionText = Get-EventAttribute $description.Value 'content'
  $expectedDate = [datetime]::ParseExact($start, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture).ToString('d MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture)
  if ($descriptionText -notmatch [regex]::Escape($expectedDate)) { throw 'Platinumlist did not expose a verifiable event date.' }
  [pscustomobject]@{
    title = $title; startDate = $start; endDate = $start; time = ''
    venue = ''; city = ''; url = $ExpectedUrl; source = 'Platinumlist'
  }
}

function ConvertFrom-WherepicksEvents {
  param([string]$Content)
  if ($Content -notmatch '"@type"\s*:\s*"ItemList"') { throw 'Wherepicks returned an unrecognized events page.' }
  $cards = [regex]::Matches($Content, '(?is)<article\b[^>]*class="card"[^>]*>.*?</article>')
  if ($cards.Count -eq 0 -and $Content -notmatch '"numberOfItems"\s*:\s*0\b') { throw 'Wherepicks event listings could not be read.' }
  foreach ($card in $cards) {
    $html = $card.Value
    $opening = [regex]::Match($html, '(?is)^<article\b[^>]*>').Value
    $button = [regex]::Match($html, '(?is)<button\b[^>]*class="save"[^>]*>').Value
    $startTag = [regex]::Match($html, '(?is)<span\b[^>]*\bdata-start="[^"]*"[^>]*>').Value
    $category = Get-EventAttribute $opening 'data-k'
    $title = Get-EventAttribute $button 'data-t'
    $path = Get-EventAttribute $button 'data-u'
    $start = ConvertTo-EventDate (Get-EventAttribute $startTag 'data-start')
    $end = ConvertTo-EventDate (Get-EventAttribute $startTag 'data-end')
    if (-not $title -or -not $start -or $path -notmatch '^/en/e/[a-zA-Z0-9-]+/[a-zA-Z0-9-]+$') { continue }
    if ($category -match '(?i)(^|\s)(nightlife|party)(\s|$)' -or $title -match '(?i)\b(party|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve)\b') { continue }
    if (-not $end -or $end -lt $start) { $end = $start }
    $meta = [regex]::Match($html, '(?is)<div class="meta">(.*?)</div>').Groups[1].Value
    $time = [regex]::Match($meta, '(?<!\d)(?:[01]\d|2[0-3]):[0-5]\d(?!\d)').Value
    $city = Get-EventAttribute $button 'data-c'
    if ($city) { $city = (Get-Culture).TextInfo.ToTitleCase($city.Replace('-', ' ')) }
    [pscustomobject]@{
      title = $title; startDate = $start; endDate = $end; time = $time
      venue = Get-EventAttribute $button 'data-v'; city = $city
      url = "https://wherepicks.com$path"; source = 'Wherepicks'
    }
  }
}

function ConvertFrom-PlanJordanEvents {
  param([string]$Content)
  $scripts = [regex]::Matches($Content, '(?is)<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>')
  if ($scripts.Count -eq 0) { throw 'Plan Jordan returned an unrecognized events page.' }
  foreach ($script in $scripts) {
    try { $item = $script.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Plan Jordan returned invalid event data.' }
    if ($item.'@type' -ne 'Event') { continue }
    $start = ConvertTo-EventDate ([string]$item.startDate)
    $end = ConvertTo-EventDate ([string]$item.endDate)
    $url = [string]$item.url
    if (-not $item.name -or -not $start -or $url -notmatch '^https://calendar\.jo/Events/View/\d+$') { continue }
    if ("$($item.name) $($item.description)" -match '(?i)\b(party|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
    if (-not $end -or $end -lt $start) { $end = $start }
    [pscustomobject]@{
      title = [string]$item.name; startDate = $start; endDate = $end; time = ''
      venue = ''; city = [string]$item.location.address.addressLocality
      url = $url; source = 'Jordan Calendar via Plan Jordan'
    }
  }
}

function ConvertFrom-TzkrtiEvents {
  param([string]$Content)
  $blocks = [regex]::Matches($Content, '(?s):events="([^"]*)"')
  if ($blocks.Count -eq 0) { throw 'Tzkrti event listings could not be read.' }
  $seen = @{}
  foreach ($block in $blocks) {
    try { $items = [Net.WebUtility]::HtmlDecode($block.Groups[1].Value) | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'Tzkrti returned invalid event data.' }
    if ($items -isnot [array]) { throw 'Tzkrti returned an unrecognized events response.' }
    foreach ($item in $items) {
      $id = [string]$item.id
      $title = [string]$item.name.en
      if (-not $title) { $title = [string]$item.name.ar }
      if ($id -notmatch '^\d+$' -or $seen.ContainsKey($id) -or -not $title -or $item.place_obj.city.country.iso -ne 'JO' -or $item.is_past -eq 1) { continue }
      if ("$title $($item.category.name.en)" -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
      $start = [datetime]::MinValue
      if (-not [datetime]::TryParseExact([string]$item.start_date, 'ddd, MMM d, yyyy h:mm tt', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$start)) { continue }
      $seen[$id] = $true
      [pscustomobject]@{
        title = $title; startDate = $start.ToString('yyyy-MM-dd'); endDate = $start.ToString('yyyy-MM-dd')
        time = $start.ToString('HH:mm'); venue = [string]$item.place.en; city = [string]$item.city_name.en
        url = "https://tzkrti.com/en/events/$id"; source = 'Tzkrti'
      }
    }
  }
}

function ConvertFrom-EventbriteEvents {
  param([string]$Content)
  $scripts = [regex]::Matches($Content, '(?is)<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>')
  $found = $false
  foreach ($script in $scripts) {
    try { $list = $script.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'Eventbrite returned invalid event data.' }
    if ($list.'@type' -ne 'ItemList') { continue }
    $found = $true
    foreach ($entry in $list.itemListElement) {
      $item = $entry.item
      $url = [string]$item.url
      $start = ConvertTo-EventDate ([string]$item.startDate)
      $end = ConvertTo-EventDate ([string]$item.endDate)
      if ($item.'@type' -ne 'Event' -or -not $item.name -or -not $start -or $item.location.address.addressCountry -ne 'JO' -or $url -notmatch '^https://www\.eventbrite\.com/e/[a-zA-Z0-9-]+$') { continue }
      if ($item.eventStatus -match 'EventCancelled|EventPostponed' -or "$($item.name) $($item.description)" -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
      if (-not $end -or $end -lt $start) { $end = $start }
      [pscustomobject]@{
        title = [string]$item.name; startDate = $start; endDate = $end; time = ''
        venue = [string]$item.location.name; city = [string]$item.location.address.addressLocality
        url = $url; source = 'Eventbrite'
      }
    }
  }
  if (-not $found) { throw 'Eventbrite event listings could not be read.' }
}

function Get-BookatEventUrls {
  param([string]$Content)
  $links = [regex]::Matches($Content, 'https://bookat\.net/event/[a-zA-Z0-9%_-]+/\d+')
  if ($links.Count -eq 0 -and $Content -notmatch '(?is)class="listing-empty"[^>]*>.*?No events found') { throw 'BOOK@ event listings could not be read.' }
  $links | ForEach-Object { $_.Value } | Select-Object -Unique
}

function ConvertFrom-BookatEventDetail {
  param([string]$Content, [string]$ExpectedUrl)
  if ($ExpectedUrl -notmatch '^https://bookat\.net/event/[a-zA-Z0-9%_-]+/\d+$') { throw 'Invalid BOOK@ event link.' }
  $heading = [regex]::Match($Content, '(?is)<h2\s+class="title"[^>]*>(.*?)</h2>')
  $calendar = [regex]::Match($Content, 'dates=(\d{8})T(\d{4})/(\d{8})T\d{4}&(?:amp;)?ctz=Asia/Amman')
  $visible = [regex]::Match($Content, '(?i)(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun),\s+(\d{1,2})(?:st|nd|rd|th)\s+([A-Za-z]{3})\s+(\d{4})')
  if (-not $heading.Success -or -not $calendar.Success -or -not $visible.Success) { throw 'BOOK@ event details could not be read.' }
  if ($heading.Value -match '(?i)>\s*(Over|Cancelled|Canceled|Postponed)\s*<') { return }
  $title = [Net.WebUtility]::HtmlDecode(($heading.Groups[1].Value -replace '<[^>]*>', '')).Trim()
  $startDate = [datetime]::MinValue
  $endDate = [datetime]::MinValue
  $displayDate = [datetime]::MinValue
  if (-not [datetime]::TryParseExact($calendar.Groups[1].Value, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$startDate) -or
      -not [datetime]::TryParseExact($calendar.Groups[3].Value, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$endDate) -or
      -not [datetime]::TryParseExact(('{0} {1} {2}' -f $visible.Groups[1].Value, $visible.Groups[2].Value, $visible.Groups[3].Value), 'd MMM yyyy', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$displayDate) -or $startDate -ne $displayDate) { throw 'BOOK@ returned inconsistent event dates.' }
  $details = [regex]::Match($Content, '(?is)<div class="event-details-content">(.*?)(?:<footer\b|$)').Groups[1].Value
  if (-not $title -or $details -notmatch '(?i)\bJordan\b' -or $title -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { return }
  if ($endDate -lt $startDate) { $endDate = $startDate }
  $clock = $calendar.Groups[2].Value
  [pscustomobject]@{
    title = $title; startDate = $startDate.ToString('yyyy-MM-dd'); endDate = $endDate.ToString('yyyy-MM-dd')
    time = $clock.Substring(0, 2) + ':' + $clock.Substring(2, 2); venue = ''; city = ''
    url = $ExpectedUrl; source = 'BOOK@'
  }
}

function ConvertFrom-JoVibeEvents {
  param([string]$Content)
  if ($Content -notmatch 'jo-vibe|jovibe|/events/') { throw 'Jo Vibe returned an unrecognized events page.' }
  $cards = [regex]::Matches($Content, '(?is)<a\b[^>]*href="/events/[^"]*"[^>]*>.*?</a>')
  foreach ($card in $cards) {
    $html = $card.Value
    if ($html -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
    $link = [regex]::Match($html, 'href="(/events/[^"]*)"')
    $date = [regex]::Match($html, '([0-3]\d)(JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC)')
    $titleMatch = [regex]::Match($html, '(?is)(?:Concert|Family Activity|Workshop|Sports|Party)([^<]+)')
    $title = ''
    if ($titleMatch.Success) { $title = [Net.WebUtility]::HtmlDecode($titleMatch.Groups[1].Value).Trim() }
    if (-not $title) {
      $title = [regex]::Match($html, '(?is)(?:</span>\s*)?([^<>]{3,160})\s*(?:</a>|$)')
      if ($title.Success) { $title = [Net.WebUtility]::HtmlDecode($title.Groups[1].Value).Trim() }
    }
    if (-not $link.Success -or -not $date.Success -or -not $title) { continue }
    $year = [datetime]::UtcNow.Year
    $start = [datetime]::MinValue
    $dateText = $date.Groups[1].Value + $date.Groups[2].Value + $year
    if (-not [datetime]::TryParseExact($dateText, 'ddMMMyyyy', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$start)) { continue }
    if ($start.Date -lt [datetime]::UtcNow.Date) { $start = $start.AddYears(1) }
    if ("$title" -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { continue }
    $venue = [regex]::Match($html, '(?is)(?:Mövenpick Hotel Amman|Dunes Club[^<]*|Rumors Lounge[^<]*|Trax Jo[^<]*|[A-Z][^<]{2,80})').Value
    [pscustomobject]@{
      title = $title; startDate = $start.ToString('yyyy-MM-dd'); endDate = $start.ToString('yyyy-MM-dd'); time = ''
      venue = [Net.WebUtility]::HtmlDecode($venue).Trim(); city = 'Amman'
      url = 'https://jo-vibe.com' + $link.Groups[1].Value; source = 'Jo Vibe'
    }
  }
}

function Get-JoVibeEventUrls {
  param([string]$Content)
  $links = [regex]::Matches($Content, 'href="/events/([a-zA-Z0-9_-]+)"')
  if ($links.Count -eq 0) { throw 'Jo Vibe event listings could not be read.' }
  $links | ForEach-Object { '/events/' + $_.Groups[1].Value } | Select-Object -Unique
}

function ConvertFrom-JoVibeEventDetail {
  param([string]$Content, [string]$ExpectedUrl)
  if ($ExpectedUrl -notmatch '^/events/[a-zA-Z0-9_-]+$') { throw 'Invalid Jo Vibe event link.' }
  $name = [regex]::Match($Content, 'alt="([^"]+)"')
  $alts = [regex]::Matches($Content, 'alt="([^"]+)"')
  foreach ($alt in $alts) {
    $candidate = [Net.WebUtility]::HtmlDecode($alt.Groups[1].Value).Trim()
    if ($candidate -and $candidate -notmatch '(?i)^jo vibe$|gateway|photo \d+ of \d+$') { $name = $alt; break }
  }
  if (-not $name.Success) { $name = [regex]::Match($Content, '"name":"((?:\\.|[^"])*)"') }
  $startMatch = [regex]::Match($Content, 'startDate.{0,20}(\d{4}-\d{2}-\d{2})')
  $endMatch = [regex]::Match($Content, 'endDate.{0,20}(\d{4}-\d{2}-\d{2})')
  $timeMatch = [regex]::Match($Content.Replace('\"', '"'), '"startTime"\s*:\s*"((?:[01]\d|2[0-3]):[0-5]\d)')
  if (-not $name.Success -or -not $startMatch.Success -or -not $endMatch.Success) { throw 'Jo Vibe event details could not be read.' }
  $title = [Net.WebUtility]::HtmlDecode($name.Groups[1].Value.Replace('\u0026', '&').Replace('\u2019', "`u2019")).Trim()
  $start = ConvertTo-EventDate $startMatch.Groups[1].Value
  $end = ConvertTo-EventDate $endMatch.Groups[1].Value
  if (-not $title -or -not $start -or -not $end) { throw 'Jo Vibe returned invalid event details.' }
  if ($title -match '(?i)\b(party|nightlife|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve|countdown)\b') { return }
  if ($Content -match '"status":"(?:cancelled|cancelled|ended)"') { return }
  $time = if ($timeMatch.Success) { $timeMatch.Groups[1].Value } else { '' }
  $venue = ''
  $venueMatch = [regex]::Match($Content, '(Rumors Lounge|Dunes Club[^"\\]*|Trax Jo|Mövenpick Hotel Amman|Islamic Educational College[^"\\]*)')
  if ($venueMatch.Success) { $venue = [Net.WebUtility]::HtmlDecode($venueMatch.Groups[1].Value) }
  [pscustomobject]@{
    title = $title; startDate = $start; endDate = $end; time = $time
    venue = $venue; city = 'Amman'; url = 'https://jo-vibe.com' + $ExpectedUrl; source = 'Jo Vibe'
  }
}

function Get-JFAEventUrls {
  param([string]$Content)
  $links = [regex]::Matches($Content, 'href="(/event/[a-zA-Z0-9_-]+)"')
  if ($links.Count -eq 0) { throw 'Jordan Football Association ticket listings could not be read.' }
  $links | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
}

function ConvertFrom-JFAEventDetail {
  param([string]$Content, [string]$ExpectedUrl)
  if ($ExpectedUrl -notmatch '^/event/[a-zA-Z0-9_-]+$') { throw 'Invalid Jordan Football Association event link.' }
  $heading = [regex]::Match($Content, '(?is)<h4[^>]*>(.*?)</h4>')
  $date = [regex]::Match($Content, '(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\s+(\d{1,2})\s+(January|February|March|April|May|June|July|August|September|October|November|December)\s+(\d{4}),?\s+([0-2]\d:[0-5]\d\s+[ap]m)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if (-not $heading.Success -or -not $date.Success) { throw 'Jordan Football Association event details could not be read.' }
  $title = [Net.WebUtility]::HtmlDecode(($heading.Groups[1].Value -replace '<[^>]+>', '')).Trim()
  $dateText = '{0} {1} {2} {3}' -f $date.Groups[2].Value, $date.Groups[3].Value, $date.Groups[4].Value, $date.Groups[5].Value
  $start = [datetime]::MinValue
  if (-not [datetime]::TryParseExact($dateText, 'd MMMM yyyy h:mm tt', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$start)) { throw 'Jordan Football Association returned an invalid event date.' }
  [pscustomobject]@{
    title = $title; startDate = $start.ToString('yyyy-MM-dd'); endDate = $start.ToString('yyyy-MM-dd'); time = $start.ToString('HH:mm')
    venue = ''; city = 'Amman'; url = 'https://www.ticket-jfa.jo' + $ExpectedUrl; source = 'Jordan Football Association'
  }
}

function Get-MissingConcertUrls {
  param([string]$Content, [object[]]$Events)
  $known = @{}
  foreach ($event in $Events) { $known[$event.url] = $true }
  $scripts = [regex]::Matches($Content, '(?is)<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>')
  foreach ($script in $scripts) {
    $item = $script.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
    if ($item.'@type' -ne 'ItemList') { continue }
    foreach ($entry in $item.itemListElement) {
      $url = [string]$entry.url
      if ($url -notmatch '^https://wherepicks\.com/en/e/[a-zA-Z0-9-]+/[a-zA-Z0-9-]+$' -or $known.ContainsKey($url)) { continue }
      if ($entry.name -match '(?i)\b(party|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve)\b') { continue }
      $known[$url] = $true
      $url
    }
  }
}

function ConvertFrom-WherepicksEventDetail {
  param([string]$Content, [string]$ExpectedUrl)
  $scripts = [regex]::Matches($Content, '(?is)<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>')
  if ($scripts.Count -eq 0) { throw 'Wherepicks event details could not be read.' }
  foreach ($script in $scripts) {
    $item = $script.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
    if ($item.'@type' -ne 'Event') { continue }
    $start = ConvertTo-EventDate ([string]$item.startDate)
    $end = ConvertTo-EventDate ([string]$item.endDate)
    if (-not $item.name -or -not $start -or $item.url -ne $ExpectedUrl) { throw 'Wherepicks returned invalid event details.' }
    if ($item.eventStatus -match 'EventCancelled|EventPostponed' -or "$($item.name) $($item.description)" -match '(?i)\b(party|nightclub|rave|dj|nye|new year(?:[\u0027\u2019]?s)? eve)\b') { return }
    if (-not $end -or $end -lt $start) { $end = $start }
    $time = ''
    if ($item.startDate -match '^\d{4}-\d{2}-\d{2}T([0-2]\d:[0-5]\d):\d\d\+03:00$') { $time = $Matches[1] }
    [pscustomobject]@{
      title = [string]$item.name; startDate = $start; endDate = $end; time = $time
      venue = [string]$item.location.name; city = [string]$item.location.address.addressLocality
      url = $ExpectedUrl; source = 'Wherepicks'
    }
    return
  }
  throw 'Wherepicks event details were missing.'
}

function Get-EventDetails {
  param([object[]]$Requests)
  if (-not $Requests.Count) { return }
  $pool = [runspacefactory]::CreateRunspacePool(1, 4)
  $jobs = @()
  try {
    $pool.Open()
    foreach ($request in $Requests) {
      $shell = [powershell]::Create()
      $shell.RunspacePool = $pool
      $null = $shell.AddScript({
        param($Url, $Expected)
        try {
          $response = Invoke-WebRequest -Method Get -Uri $Url -UseBasicParsing -TimeoutSec 8 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
          [pscustomobject]@{ Expected = $Expected; Content = [string]$response.Content; Error = '' }
        } catch {
          [pscustomobject]@{ Expected = $Expected; Content = ''; Error = $_.Exception.Message }
        }
      }).AddArgument($request.Url).AddArgument($request.Expected)
      $jobs += @{ Shell = $shell; Handle = $shell.BeginInvoke() }
    }
    foreach ($job in $jobs) {
      $job.Shell.EndInvoke($job.Handle)
    }
  } finally {
    foreach ($job in $jobs) { $job.Shell.Dispose() }
    $pool.Dispose()
  }
}

function Get-JordanEvents {
  param([bool]$Force = $false, [string]$Source = '')
  $sources = @(
      @{ label = 'eTathkara'; url = 'https://etathkara.com/api/events/listAllEvents'; parser = 'ConvertFrom-EtathkaraEvents' },
      @{ label = 'Platinumlist'; url = 'https://jordan.platinumlist.net/'; parser = 'Get-PlatinumlistEventUrls' },
      @{ label = 'Wherepicks Amman'; url = 'https://wherepicks.com/en/jordan/amman'; parser = 'ConvertFrom-WherepicksEvents' },
      @{ label = 'Wherepicks Jordan'; url = 'https://wherepicks.com/en/jordan'; parser = 'ConvertFrom-WherepicksEvents' },
      @{ label = 'Wherepicks concerts'; url = 'https://wherepicks.com/en/jordan/amman/concerts'; parser = 'ConvertFrom-WherepicksEvents' },
      @{ label = 'Plan Jordan'; url = 'https://planjordan.com/en/events/'; parser = 'ConvertFrom-PlanJordanEvents' },
      @{ label = 'Jo Vibe'; url = 'https://jo-vibe.com/events?listType=explore'; parser = 'ConvertFrom-JoVibeEvents' },
      @{ label = 'Jordan Football Association'; url = 'https://www.ticket-jfa.jo/'; parser = 'Get-JFAEventUrls' },
      @{ label = 'Tzkrti'; url = 'https://tzkrti.com/en'; parser = 'ConvertFrom-TzkrtiEvents' },
      @{ label = 'Eventbrite'; url = 'https://www.eventbrite.com/d/jordan/amman/'; parser = 'ConvertFrom-EventbriteEvents' },
      @{ label = 'BOOK@'; url = 'https://bookat.net/events'; parser = 'Get-BookatEventUrls' }
  )
  if ($Source) {
    $sources = @($sources | Where-Object { $_.label -eq $Source })
    if ($sources.Count -eq 0) { throw 'Choose a supported event source.' }
  }
  $cacheKey = if ($Source) { "jordan-events:$Source" } else { 'jordan-events' }
  if ($Force) { $script:ApiCache.Remove($cacheKey) }
  return Get-CachedValue $cacheKey 10 {
    $events = @()
    $unavailable = @()
    $successes = 0
    foreach ($eventSource in $sources) {
      try {
        $response = Invoke-WebRequest -Method Get -Uri $eventSource.url -UseBasicParsing -TimeoutSec 12 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
        $detailRequests = @()
        $detailParser = ''
        $detailWarning = ''
        if ($eventSource.label -eq 'Platinumlist') {
          $urls = @(& $eventSource.parser ([string]$response.Content) | Select-Object -First 8)
          $detailParser = 'ConvertFrom-PlatinumlistEventDetail'
          $detailWarning = 'some Platinumlist event details'
          $detailRequests = @($urls | ForEach-Object { @{ Url = $_; Expected = $_ } })
        } elseif ($eventSource.label -eq 'Jordan Football Association') {
          $urls = @(& $eventSource.parser ([string]$response.Content) | Select-Object -First 8)
          $detailParser = 'ConvertFrom-JFAEventDetail'
          $detailWarning = 'some Jordan Football Association event details'
          $detailRequests = @($urls | ForEach-Object { @{ Url = 'https://www.ticket-jfa.jo' + $_; Expected = $_ } })
        } elseif ($eventSource.label -eq 'BOOK@') {
          $urls = @(& $eventSource.parser ([string]$response.Content) | Select-Object -First 8)
          $detailParser = 'ConvertFrom-BookatEventDetail'
          $detailWarning = 'some BOOK@ event details'
          $detailRequests = @($urls | ForEach-Object { @{ Url = $_; Expected = $_ } })
        } elseif ($eventSource.label -eq 'Jo Vibe') {
          $urls = @(Get-JoVibeEventUrls ([string]$response.Content) | Select-Object -First 8)
          $detailParser = 'ConvertFrom-JoVibeEventDetail'
          $detailWarning = 'some Jo Vibe event details'
          $detailRequests = @($urls | ForEach-Object { @{ Url = 'https://jo-vibe.com' + $_; Expected = $_ } })
        } else {
          $events += @(& $eventSource.parser ([string]$response.Content))
        }
        if ($eventSource.label -eq 'Wherepicks concerts') {
          $missing = @(Get-MissingConcertUrls ([string]$response.Content) $events | Select-Object -First 8)
          $detailParser = 'ConvertFrom-WherepicksEventDetail'
          $detailWarning = 'some Wherepicks concert details'
          $detailRequests = @($missing | ForEach-Object { @{ Url = $_; Expected = $_ } })
        }
        foreach ($detail in @(Get-EventDetails $detailRequests)) {
          try {
            if ($detail.Error) { throw $detail.Error }
            $events += @(& $detailParser $detail.Content $detail.Expected)
          } catch {
            Write-Warning "Could not load a $($eventSource.label) event: $($_.Exception.Message)"
            if ($unavailable -notcontains $detailWarning) { $unavailable += $detailWarning }
          }
        }
        $successes++
      } catch {
        Write-Warning "Could not load $($eventSource.label) events: $($_.Exception.Message)"
        $unavailable += $eventSource.label
      }
    }
    if ($successes -eq 0) { throw 'Event sources are unavailable. Try again shortly.' }
    $seenUrls = @{}
    $seenTitles = @{}
    $unique = @()
    foreach ($event in $events) {
      $key = ($event.title -replace '[^\p{L}\p{N}]', '').ToLowerInvariant() + '|' + $event.startDate
      if ($seenUrls.ContainsKey($event.url) -or $seenTitles.ContainsKey($key)) { continue }
      $seenUrls[$event.url] = $true
      $seenTitles[$key] = $true
      $unique += $event
    }
    [pscustomobject]@{ events = @($unique); unavailable = @($unavailable) }
  }
}

function Remove-ExpiredAuthTransactions {
  $now = [DateTime]::UtcNow
  foreach ($key in @($script:AuthTransactions.Keys)) {
    if (($now - $script:AuthTransactions[$key].Created).TotalMinutes -gt 10) {
      $script:AuthTransactions.Remove($key)
    }
  }
}

function Load-TokenStore {
  if (-not (Test-Path -LiteralPath $script:TokenPath)) { return }
  $encrypted = [IO.File]::ReadAllBytes($script:TokenPath)
  $entropy = [Text.Encoding]::UTF8.GetBytes('PersonalAide.LocalTokens.v1')
  $bytes = [Security.Cryptography.ProtectedData]::Unprotect(
    $encrypted,
    $entropy,
    [Security.Cryptography.DataProtectionScope]::CurrentUser
  )
  $stored = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
  foreach ($property in $stored.PSObject.Properties) {
    $script:TokenStore[$property.Name] = $property.Value
  }
}

function Save-TokenStore {
  [Threading.Monitor]::Enter($script:Locks.Token)
  try { Save-TokenStoreCore } finally { [Threading.Monitor]::Exit($script:Locks.Token) }
}

function Save-TokenStoreCore {
  $directory = Split-Path -Parent $script:TokenPath
  if (-not (Test-Path -LiteralPath $directory)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
  }
  $json = ConvertTo-Json -InputObject $script:TokenStore -Depth 8 -Compress
  $plain = [Text.Encoding]::UTF8.GetBytes($json)
  $entropy = [Text.Encoding]::UTF8.GetBytes('PersonalAide.LocalTokens.v1')
  $encrypted = [Security.Cryptography.ProtectedData]::Protect(
    $plain,
    $entropy,
    [Security.Cryptography.DataProtectionScope]::CurrentUser
  )
  Write-FileAtomic $script:TokenPath $encrypted
}

function Load-ClientIds {
  if (-not (Test-Path -LiteralPath $script:ClientIdPath)) { return }
  $stored = Get-Content -LiteralPath $script:ClientIdPath -Raw | ConvertFrom-Json
  if ($stored.PSObject.Properties['googleClientId']) { $script:ClientIds.google = [string]$stored.googleClientId }
  if ($stored.PSObject.Properties['microsoftClientId']) { $script:ClientIds.microsoft = [string]$stored.microsoftClientId }
}

function Save-ClientIds {
  $directory = Split-Path -Parent $script:ClientIdPath
  if (-not (Test-Path -LiteralPath $directory)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
  }
  $stored = @{
    googleClientId = $script:ClientIds.google
    microsoftClientId = $script:ClientIds.microsoft
  }
  $json = ConvertTo-Json -InputObject $stored -Compress
  Write-FileAtomic $script:ClientIdPath ([Text.Encoding]::UTF8.GetBytes($json))
}

function Get-LastFourDigits {
  param([string]$Value)
  if ([string]::IsNullOrEmpty($Value)) { return '' }
  $Value = $Value -replace '\.apps\.googleusercontent\.com$', ''
  $start = [Math]::Max(0, $Value.Length - 4)
  return $Value.Substring($start)
}

function Load-GoogleClientSecret {
  if (-not (Test-Path -LiteralPath $script:GoogleClientSecretPath)) { return }
  $encrypted = [IO.File]::ReadAllBytes($script:GoogleClientSecretPath)
  $entropy = [Text.Encoding]::UTF8.GetBytes('PersonalAide.GoogleClientSecret.v1')
  $bytes = [Security.Cryptography.ProtectedData]::Unprotect(
    $encrypted,
    $entropy,
    [Security.Cryptography.DataProtectionScope]::CurrentUser
  )
  $script:ClientIds.googleSecret = [Text.Encoding]::UTF8.GetString($bytes)
}

function Save-GoogleClientSecret {
  param([string]$Secret)
  $directory = Split-Path -Parent $script:GoogleClientSecretPath
  if (-not (Test-Path -LiteralPath $directory)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
  }
  $plain = [Text.Encoding]::UTF8.GetBytes($Secret)
  $entropy = [Text.Encoding]::UTF8.GetBytes('PersonalAide.GoogleClientSecret.v1')
  $encrypted = [Security.Cryptography.ProtectedData]::Protect(
    $plain,
    $entropy,
    [Security.Cryptography.DataProtectionScope]::CurrentUser
  )
  Write-FileAtomic $script:GoogleClientSecretPath $encrypted
  $script:ClientIds.googleSecret = $Secret
}

function Set-GoogleCredentials {
  param($Context)
  if ($Context.Request.ContentLength64 -gt 8192) { throw 'The Google credentials request is too large.' }
  if ($Context.Request.ContentType -notlike 'application/json*') { throw 'Send the Google client ID and secret as JSON.' }
  $reader = New-Object IO.StreamReader($Context.Request.InputStream, $Context.Request.ContentEncoding)
  try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
  if ($body.Length -gt 8192) { throw 'The Google credentials request is too large.' }
  try { $credentials = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'The Google credentials request was not valid JSON.' }
  $clientId = ([string]$credentials.googleClientId).Trim()
  $clientSecret = [string]$credentials.googleClientSecret
  if (-not $clientId -or $clientId.Length -gt 256 -or $clientId -notmatch '^[A-Za-z0-9._-]+$') {
    throw 'The Google client ID is invalid.'
  }
  if ([string]::IsNullOrWhiteSpace($clientSecret) -or $clientSecret.Length -gt 2048 -or $clientSecret -match '[\r\n]') {
    throw 'The Google client secret is invalid.'
  }

  $previousClientId = $script:ClientIds.google
  $script:ClientIds.google = $clientId
  try {
    Save-ClientIds
    Save-GoogleClientSecret $clientSecret
  } catch {
    $script:ClientIds.google = $previousClientId
    Save-ClientIds
    throw
  }
}

function Set-ClientIds {
  param($Context)
  if ($Context.Request.ContentLength64 -gt 8192) { throw 'The settings request is too large.' }
  if ($Context.Request.ContentType -notlike 'application/json*') { throw 'Send client IDs as JSON.' }
  $reader = New-Object IO.StreamReader($Context.Request.InputStream, $Context.Request.ContentEncoding)
  try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
  if ($body.Length -gt 8192) { throw 'The settings request is too large.' }
  try { $configuration = $body | ConvertFrom-Json } catch { throw 'The client ID settings were not valid JSON.' }
  $microsoftClientId = ([string]$configuration.microsoftClientId).Trim()
  if ($microsoftClientId.Length -gt 256 -or ($microsoftClientId -and $microsoftClientId -notmatch '^[A-Za-z0-9._-]+$')) {
    throw 'The Microsoft client ID contains unsupported characters or is too long.'
  }
  $script:ClientIds.microsoft = $microsoftClientId
  Save-ClientIds
}

function Get-ProviderConfig {
  param([string]$Provider)
  if ($Provider -in @('google', 'google2')) {
    if ([string]::IsNullOrWhiteSpace($script:ClientIds.google)) {
      throw 'Google sign-in is not configured. Enter the Google client ID and secret in Connections & settings.'
    }
    if ([string]::IsNullOrWhiteSpace($script:ClientIds.googleSecret)) {
      throw 'Google sign-in is not configured. Enter the Google client ID and secret in Connections & settings.'
    }
    return @{
      ClientId = $script:ClientIds.google
      ClientSecret = $script:ClientIds.googleSecret
      AuthUrl = 'https://accounts.google.com/o/oauth2/v2/auth'
      TokenUrl = 'https://oauth2.googleapis.com/token'
      RedirectUri = $script:GoogleRedirect
      Scope = 'openid email https://www.googleapis.com/auth/gmail.readonly'
    }
  }
  if ($Provider -eq 'microsoft') {
    if ([string]::IsNullOrWhiteSpace($script:ClientIds.microsoft)) {
      throw 'Microsoft sign-in is not configured. Add your Microsoft application ID in Connections & settings.'
    }
    return @{
      ClientId = $script:ClientIds.microsoft
      AuthUrl = 'https://login.microsoftonline.com/common/oauth2/v2.0/authorize'
      TokenUrl = 'https://login.microsoftonline.com/common/oauth2/v2.0/token'
      RedirectUri = $script:MicrosoftRedirect
      Scope = 'openid profile email offline_access Mail.Read'
    }
  }
  throw 'Unknown email provider.'
}

function Start-ProviderAuthorization {
  param($Context, [string]$Provider)
  $config = Get-ProviderConfig $Provider
  Remove-ExpiredAuthTransactions
  $state = New-RandomToken 32
  $verifier = New-RandomToken 48
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $challengeBytes = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier))
  } finally { $sha.Dispose() }
  $challenge = ConvertTo-Base64Url $challengeBytes
  $script:AuthTransactions[$state] = @{
    Provider = $Provider
    Verifier = $verifier
    Created = [DateTime]::UtcNow
  }
  $parameters = @(
    'client_id=' + (Encode-QueryValue $config.ClientId)
    'redirect_uri=' + (Encode-QueryValue $config.RedirectUri)
    'response_type=code'
    'response_mode=query'
    'scope=' + (Encode-QueryValue $config.Scope)
    'state=' + (Encode-QueryValue $state)
    'code_challenge=' + (Encode-QueryValue $challenge)
    'code_challenge_method=S256'
  )
  if ($Provider -in @('google', 'google2')) {
    $parameters += 'access_type=offline'
    $parameters += 'prompt=' + (Encode-QueryValue 'consent select_account')
  }
  $Context.Response.Redirect($config.AuthUrl + '?' + ($parameters -join '&'))
}

function Invoke-ProviderTokenRequest {
  param([string]$Provider, [string]$TokenUrl, $Form)
  try {
    return Invoke-RestMethod -Method Post -Uri $TokenUrl -ContentType 'application/x-www-form-urlencoded' -Body $Form -TimeoutSec 30
  } catch {
    $exception = $_.Exception
    $response = $exception.Response
    $details = $null
    if ($response) {
      $stream = $response.GetResponseStream()
      if ($stream) {
        $reader = New-Object IO.StreamReader($stream)
        try { $responseBody = $reader.ReadToEnd() } finally { $reader.Dispose() }
        if ($responseBody) {
          try { $details = $responseBody | ConvertFrom-Json -ErrorAction Stop } catch { $details = $null }
        }
      }
    }
    if ($details -and $details.error) {
      $errorName = [string]$details.error
      $description = [string]$details.error_description
      if ($description.Length -gt 1600) { $description = $description.Substring(0, 1600) }
      $message = "$Provider token exchange failed ($errorName)"
      if ($description) { $message += ": $description" }
      throw $message
    }
    throw "$Provider token exchange failed: $($exception.Message)"
  }
}

function Complete-ProviderAuthorization {
  param($Context)
  $state = $Context.Request.QueryString['state']
  $code = $Context.Request.QueryString['code']
  $oauthError = $Context.Request.QueryString['error']
  if ([string]::IsNullOrWhiteSpace($state)) { throw 'The sign-in response did not include a valid state.' }
  if (-not $script:AuthTransactions.ContainsKey($state)) {
    throw 'The sign-in request expired or did not match. Start again from the app.'
  }
  $transaction = $script:AuthTransactions[$state]
  $script:AuthTransactions.Remove($state)
  if (([DateTime]::UtcNow - $transaction.Created).TotalMinutes -gt 10) {
    throw 'The sign-in request expired. Start again from the app.'
  }
  $provider = $transaction.Provider
  if ($oauthError) {
    $description = [string]$Context.Request.QueryString['error_description']
    if ($description.Length -gt 1600) { $description = $description.Substring(0, 1600) }
    $details = @()
    foreach ($name in @('error_codes', 'correlation_id', 'trace_id', 'timestamp')) {
      $value = [string]$Context.Request.QueryString[$name]
      if ($value) { $details += "$name=$value" }
    }
    $message = "$provider sign-in failed ($oauthError)"
    if ($description) { $message += ": $description" }
    if ($details.Count) { $message += " [$($details -join '; ')]" }
    throw $message
  }
  if ([string]::IsNullOrWhiteSpace($code)) { throw 'The sign-in response did not include an authorization code.' }
  $config = Get-ProviderConfig $provider
  $form = @{
    client_id = $config.ClientId
    code = $code
    code_verifier = $transaction.Verifier
    grant_type = 'authorization_code'
    redirect_uri = $config.RedirectUri
  }
  if ($provider -in @('google', 'google2')) { $form.client_secret = $config.ClientSecret }
  $token = Invoke-ProviderTokenRequest $provider $config.TokenUrl $form
  if (-not $token.access_token) { throw 'The provider did not return an access token.' }
  $email = ''
  if ($provider -in @('google', 'google2')) {
    $profile = Invoke-GmailApiRequest 'https://gmail.googleapis.com/gmail/v1/users/me/profile' @{ Authorization = "Bearer $($token.access_token)" }
    $email = [string]$profile.emailAddress
    if (-not $email -or $email -notmatch '^[^@\s]+@[^@\s]+$') { throw 'Google did not return a valid mailbox address.' }
    $other = if ($provider -eq 'google') { 'google2' } else { 'google' }
    if ($script:TokenStore.ContainsKey($other) -and $script:TokenStore[$other].email -and $script:TokenStore[$other].email -ieq $email) {
      throw 'That Gmail account is already connected in the other mailbox slot. Choose a different account.'
    }
  }
  $expiresIn = 3600
  if ($token.expires_in) { $expiresIn = [int]$token.expires_in }
  $script:TokenStore[$provider] = [pscustomobject]@{
    access_token = [string]$token.access_token
    refresh_token = [string]$token.refresh_token
    expires_at = [DateTimeOffset]::UtcNow.AddSeconds($expiresIn).ToUnixTimeSeconds()
    scope = [string]$token.scope
    email = $email
  }
  Save-TokenStore
  return $provider
}

function Get-AccessToken {
  param([string]$Provider)
  [Threading.Monitor]::Enter($script:Locks.Token)
  try { return Get-AccessTokenCore $Provider } finally { [Threading.Monitor]::Exit($script:Locks.Token) }
}

function Get-AccessTokenCore {
  param([string]$Provider)
  if (-not $script:TokenStore.ContainsKey($Provider)) {
    throw 'not_connected'
  }
  $current = $script:TokenStore[$Provider]
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ([long]$current.expires_at -gt ($now + 90)) {
    return [string]$current.access_token
  }
  if ([string]::IsNullOrWhiteSpace([string]$current.refresh_token)) {
    throw 'reauthorization_required'
  }
  $config = Get-ProviderConfig $Provider
  $form = @{
    client_id = $config.ClientId
    refresh_token = [string]$current.refresh_token
    grant_type = 'refresh_token'
  }
  if ($Provider -in @('google', 'google2')) { $form.client_secret = $config.ClientSecret }
  if ($Provider -eq 'microsoft') { $form.scope = $config.Scope }
  try {
    $refreshed = Invoke-RestMethod -Method Post -Uri $config.TokenUrl -ContentType 'application/x-www-form-urlencoded' -Body $form -TimeoutSec 30
  } catch {
    throw 'reauthorization_required'
  }
  $nextRefresh = [string]$current.refresh_token
  if ($refreshed.refresh_token) { $nextRefresh = [string]$refreshed.refresh_token }
  $seconds = 3600
  if ($refreshed.expires_in) { $seconds = [int]$refreshed.expires_in }
  $script:TokenStore[$Provider] = [pscustomobject]@{
    access_token = [string]$refreshed.access_token
    refresh_token = $nextRefresh
    expires_at = [DateTimeOffset]::UtcNow.AddSeconds($seconds).ToUnixTimeSeconds()
    scope = [string]$current.scope
    email = [string]$current.email
  }
  Save-TokenStore
  return [string]$refreshed.access_token
}

function Invoke-GmailApiRequest {
  param([string]$Uri, $Headers)
  try {
    return Invoke-RestMethod -Method Get -Uri $Uri -Headers $Headers -TimeoutSec 30
  } catch {
    $statusCode = 0
    $reason = ''
    $description = ''
    $response = $_.Exception.Response
    if ($response) {
      try { $statusCode = [int]$response.StatusCode } catch { }
      $stream = $response.GetResponseStream()
      if ($stream) {
        $reader = New-Object IO.StreamReader($stream)
        try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
        if ($body) {
          try { $errorBody = $body | ConvertFrom-Json -ErrorAction Stop } catch { $errorBody = $null }
          if ($errorBody -and $errorBody.error) {
            $description = [string]$errorBody.error.message
            if ($description.Length -gt 500) { $description = $description.Substring(0, 500) }
            if ($errorBody.error.errors) {
              $firstError = $errorBody.error.errors | Select-Object -First 1
              $reason = [string]$firstError.reason
            }
          }
        }
      }
    }
    $message = 'Gmail API request failed'
    if ($statusCode) { $message += " (HTTP $statusCode" }
    if ($reason) {
      if ($statusCode) { $message += ", $reason" } else { $message += " ($reason" }
    }
    if ($statusCode -or $reason) { $message += ')' }
    if ($description) { $message += ": $description" }
    throw $message
  }
}

function Get-GmailMessageDetails {
  param([string[]]$Ids, [string]$AccessToken)
  $tasks = @()
  foreach ($id in $Ids) {
    $uri = 'https://gmail.googleapis.com/gmail/v1/users/me/messages/' + (Encode-QueryValue $id) + '?format=metadata&metadataHeaders=From&metadataHeaders=Subject&metadataHeaders=Date'
    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $uri)
    $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $AccessToken)
    $tasks += $script:Http.SendAsync($request)
  }
  try { [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks) } catch { }
  $details = @()
  $firstFailure = ''
  foreach ($task in $tasks) {
    if ($task.IsFaulted -or $task.IsCanceled) {
      if (-not $firstFailure) { $firstFailure = 'Gmail API request failed: the service did not respond.' }
      continue
    }
    $response = $task.Result
    try {
      if ($response.IsSuccessStatusCode) {
        $details += ($response.Content.ReadAsStringAsync().Result | ConvertFrom-Json)
      } elseif (-not $firstFailure) {
        $firstFailure = "Gmail API request failed (HTTP $([int]$response.StatusCode))."
      }
    } finally { $response.Dispose() }
  }
  if ($Ids.Count -gt 0 -and $details.Count -eq 0) { throw $firstFailure }
  return $details
}

function Get-MailMessages {
  param([string]$Provider, [int]$Limit = 10)
  if ($Limit -lt 1) { $Limit = 10 }
  if ($Limit -gt 30) { $Limit = 30 }
  $accessToken = Get-AccessToken $Provider
  $headers = @{ Authorization = "Bearer $accessToken" }
  if ($Provider -in @('google', 'google2')) {
    $list = Invoke-GmailApiRequest "https://gmail.googleapis.com/gmail/v1/users/me/messages?maxResults=$Limit&labelIds=INBOX" $headers
    $messages = @()
    $ids = @($list.messages | ForEach-Object { [string]$_.id })
    if ($ids.Count -eq 0) { return $messages }
    foreach ($detail in (Get-GmailMessageDetails $ids $accessToken)) {
      $from = ''
      $subject = '(no subject)'
      $date = ''
      foreach ($header in $detail.payload.headers) {
        if ($header.name -ieq 'From') { $from = [string]$header.value }
        if ($header.name -ieq 'Subject') { $subject = [string]$header.value }
        if ($header.name -ieq 'Date') { $date = [string]$header.value }
      }
      $messages += [pscustomobject]@{
        id = [string]$detail.id
        provider = if ($Provider -eq 'google2') { 'Gmail 2' } else { 'Gmail' }
        mailbox = $Provider
        from = $from
        subject = $subject
        preview = [string]$detail.snippet
        received = $date
        isRead = -not ($detail.labelIds -contains 'UNREAD')
        url = if ($script:TokenStore[$Provider].email) { 'https://mail.google.com/mail/?authuser=' + (Encode-QueryValue ([string]$script:TokenStore[$Provider].email)) + '#inbox/' + [string]$detail.id } else { 'https://mail.google.com/mail/u/0/#inbox/' + [string]$detail.id }
      }
    }
    return $messages
  }
  $uri = "https://graph.microsoft.com/v1.0/me/messages?`$top=$Limit&`$select=id,subject,from,receivedDateTime,bodyPreview,isRead,webLink&`$orderby=receivedDateTime%20desc"
  $result = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 30
  $messages = @()
  foreach ($item in $result.value) {
    $from = ''
    if ($item.from.emailAddress) {
      $from = [string]$item.from.emailAddress.name
      if ($item.from.emailAddress.address) { $from += ' <' + [string]$item.from.emailAddress.address + '>' }
    }
    $messages += [pscustomobject]@{
      id = [string]$item.id
      provider = 'Outlook'
      from = $from
      subject = [string]$item.subject
      preview = [string]$item.bodyPreview
      received = [string]$item.receivedDateTime
      isRead = [bool]$item.isRead
      url = [string]$item.webLink
    }
  }
  return $messages
}

function Get-UnreadCount {
  param([string]$Provider)
  $accessToken = Get-AccessToken $Provider
  $headers = @{ Authorization = "Bearer $accessToken" }
  if ($Provider -in @('google', 'google2')) {
    $result = Invoke-GmailApiRequest 'https://gmail.googleapis.com/gmail/v1/users/me/labels/INBOX' $headers
    $value = $result.messagesUnread
  } else {
    $result = Invoke-RestMethod -Method Get -Uri 'https://graph.microsoft.com/v1.0/me/mailFolders/inbox?$select=unreadItemCount' -Headers $headers -TimeoutSec 30
    $value = $result.unreadItemCount
  }
  $count = 0
  if ($null -eq $value -or -not [int]::TryParse([string]$value, [ref]$count) -or $count -lt 0) {
    throw 'The provider did not return a valid unread count.'
  }
  return $count
}

function Get-UnreadMessageIds {
  param([string]$Provider)
  $headers = @{ Authorization = "Bearer $(Get-AccessToken $Provider)" }
  $ids = New-Object 'System.Collections.Generic.List[string]'
  $seenPages = New-Object 'System.Collections.Generic.HashSet[string]'
  if ($Provider -in @('google', 'google2')) {
    $token = ''
    do {
      $uri = 'https://gmail.googleapis.com/gmail/v1/users/me/messages?maxResults=500&labelIds=INBOX&labelIds=UNREAD'
      if ($token) { $uri += '&pageToken=' + (Encode-QueryValue $token) }
      if (-not $seenPages.Add($uri)) { throw 'Repeated Gmail pagination token.' }
      $page = Invoke-GmailApiRequest $uri $headers
      foreach ($message in @($page.messages)) {
        if ($null -eq $message) { continue }
        if (-not $message.id) { throw 'Gmail returned an unread message without an ID.' }
        $ids.Add([string]$message.id)
      }
      $token = [string]$page.nextPageToken
    } while ($token)
  } else {
    $uri = 'https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages?$filter=isRead%20eq%20false&$select=id&$top=100'
    while ($uri) {
      $next = [Uri]$uri
      if ($next.Scheme -ne 'https' -or $next.Host -ne 'graph.microsoft.com' -or -not $next.IsDefaultPort -or $next.UserInfo) {
        throw 'Invalid Microsoft Graph pagination link.'
      }
      if (-not $seenPages.Add($uri)) { throw 'Repeated Microsoft Graph pagination link.' }
      $page = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 30
      if ($null -eq $page.value) { throw 'Microsoft Graph returned an invalid unread message list.' }
      foreach ($message in @($page.value)) {
        if (-not $message.id) { throw 'Microsoft Graph returned an unread message without an ID.' }
        $ids.Add([string]$message.id)
      }
      $uri = [string]$page.'@odata.nextLink'
    }
  }
  return $ids.ToArray()
}

function Get-Briefing {
  param([string]$Topic)
  $feeds = @{
    world = @{ Url = 'https://www.france24.com/en/rss'; Source = 'France 24'; Pattern = '' }
    explore = @{ Url = 'https://www.france24.com/en/business/rss'; Source = 'France 24'; Pattern = '' }
    iran = @{ Url = 'https://www.france24.com/en/middle-east/rss'; Source = 'France 24'; Pattern = '\b(iran\w*|tehran)\b' }
    'middle-east' = @{ Url = 'https://www.france24.com/en/middle-east/rss'; Source = 'France 24'; Pattern = '' }
    'us-politics' = @{ Url = 'https://www.france24.com/en/americas/rss'; Source = 'France 24'; Pattern = '\b(trump|biden|white house|congress|senate|senator|republican|democrat|u\.s\.|united states|us president|american president)\b' }
    ukraine = @{ Url = 'https://www.france24.com/en/europe/rss'; Source = 'France 24'; Pattern = '\b(ukrain\w*|russia\w*|kremlin|putin|kyiv|moscow)\b' }
    jordan = @{ Url = 'https://www.jordannews.jo/rss'; Source = 'Jordan News' }
  }
  if (-not $feeds.ContainsKey($Topic)) { throw 'Choose a supported briefing topic.' }
  $now = [DateTime]::UtcNow
  if ($script:BriefingCache.ContainsKey($Topic) -and $script:BriefingCache[$Topic].Expires -gt $now) {
    return $script:BriefingCache[$Topic].Articles
  }
  $feedConfig = $feeds[$Topic]
  $response = Invoke-WebRequest -Method Get -Uri $feedConfig.Url -UseBasicParsing -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
  $articles = @(ConvertFrom-RssFeed -Content $response.Content -Topic $Topic -Source $feedConfig.Source -Max 100)
  if ($feedConfig.Pattern) {
    $articles = @($articles | Where-Object { "$($_.title) $($_.summary)" -match $feedConfig.Pattern })
  }
  $articles = @($articles | Select-Object -First 10)
  $script:BriefingCache[$Topic] = @{
    Articles = $articles
    Expires = [DateTime]::UtcNow.AddMinutes(10)
  }
  return $articles
}

function ConvertFrom-RoyaJordanNews {
  param([string]$Content)
  $links = [regex]::Matches($Content, '(?is)<a\b[^>]*href="/news/(\d+)"[^>]*>(.*?)</a>')
  if ($links.Count -eq 0) { throw 'Roya Jordan news could not be read.' }
  $seen = @{}
  $count = 0
  foreach ($link in $links) {
    $id = $link.Groups[1].Value
    $title = [Net.WebUtility]::HtmlDecode(($link.Groups[2].Value -replace '<[^>]*>', '')).Trim()
    if (-not $title -or $seen.ContainsKey($id)) { continue }
    $seen[$id] = $true
    $count++
    [pscustomobject]@{
      title = $title; url = "https://en.royanews.tv/news/$id"; source = 'Roya News'
      published = ''; summary = ''; topic = ''; image = ''; imageCredit = ''
    }
  }
  if ($count -eq 0) { throw 'Roya Jordan news articles could not be read.' }
}

function ConvertFrom-GoogleNewsFeed {
  param([string]$Content, [string]$Source, [string]$PublisherHost)
  [xml]$feed = $Content
  if (-not $feed.SelectSingleNode('/rss/channel')) { throw 'Google News returned an invalid RSS feed.' }
  $items = @($feed.SelectNodes('/rss/channel/item'))
  $count = 0
  foreach ($item in $items) {
    $publisher = $item.SelectSingleNode('source')
    $title = $item.SelectSingleNode('title')
    $link = $item.SelectSingleNode('link')
    $date = $item.SelectSingleNode('pubDate')
    if (-not $publisher -or -not $title -or -not $link) { continue }
    $publisherUri = $null
    $articleUri = $null
    if (-not [uri]::TryCreate($publisher.GetAttribute('url'), [UriKind]::Absolute, [ref]$publisherUri) -or
        $publisherUri.Scheme -notin @('http', 'https') -or
        $publisherUri.Host -notin @($PublisherHost, "www.$PublisherHost")) { continue }
    if (-not [uri]::TryCreate($link.InnerText, [UriKind]::Absolute, [ref]$articleUri) -or
        $articleUri.Scheme -ne 'https' -or $articleUri.Host -ne 'news.google.com' -or
        -not $articleUri.AbsolutePath.StartsWith('/rss/articles/')) { continue }
    $headline = [regex]::Replace($title.InnerText, '\s+-\s+' + [regex]::Escape($publisher.InnerText) + '$', '').Trim()
    if (-not $headline -or ($PublisherHost -eq 'jordantimes.com' -and $headline -eq 'Local')) { continue }
    $count++
    [pscustomobject]@{
      title = $headline; url = $articleUri.AbsoluteUri; source = "$Source via Google News"
      published = if ($date) { [string]$date.InnerText } else { '' }
      summary = ''; topic = ''; image = ''; imageCredit = ''
    }
  }
  if ($items.Count -gt 0 -and $count -eq 0) { throw "Google News returned no verified $Source articles." }
}

function Get-NewsFeed {
  param([string]$Feed, [switch]$Force)
  $feeds = @{
    'france-world' = @{ Url = 'https://www.france24.com/en/rss'; Source = 'France 24' }
    'france-middle-east' = @{ Url = 'https://www.france24.com/en/middle-east/rss'; Source = 'France 24' }
    'france-americas' = @{ Url = 'https://www.france24.com/en/americas/rss'; Source = 'France 24' }
    'france-europe' = @{ Url = 'https://www.france24.com/en/europe/rss'; Source = 'France 24' }
    'france-business' = @{ Url = 'https://www.france24.com/en/business/rss'; Source = 'France 24' }
    'aljazeera' = @{ Url = 'https://www.aljazeera.com/xml/rss/all.xml'; Source = 'Al Jazeera' }
    'wsj-world' = @{ Url = 'https://feeds.content.dowjones.io/public/rss/RSSWorldNews'; Source = 'The Wall Street Journal' }
    'wsj-politics' = @{ Url = 'https://feeds.content.dowjones.io/public/rss/socialpoliticsfeed'; Source = 'The Wall Street Journal' }
    'wsj-technology' = @{ Url = 'https://feeds.content.dowjones.io/public/rss/RSSWSJD'; Source = 'The Wall Street Journal' }
    'npr-world' = @{ Url = 'https://feeds.npr.org/1004/rss.xml'; Source = 'NPR' }
    'npr-politics' = @{ Url = 'https://feeds.npr.org/1014/rss.xml'; Source = 'NPR' }
    'rt' = @{ Url = 'https://www.rt.com/rss/'; Source = 'RT' }
    'jordan-news' = @{ Url = 'https://www.jordannews.jo/rss'; Source = 'Jordan News' }
    'roya-jordan' = @{ Url = 'https://en.royanews.tv/section/1'; Source = 'Roya News' }
    'bbc-world' = @{ Url = 'https://feeds.bbci.co.uk/news/world/rss.xml'; Source = 'BBC News' }
    'bbc-middle-east' = @{ Url = 'https://feeds.bbci.co.uk/news/world/middle_east/rss.xml'; Source = 'BBC News' }
    'bbc-business' = @{ Url = 'https://feeds.bbci.co.uk/news/business/rss.xml'; Source = 'BBC News' }
    'ft-world' = @{ Url = 'https://www.ft.com/world?format=rss'; Source = 'Financial Times' }
    'ft-business' = @{ Url = 'https://www.ft.com/companies?format=rss'; Source = 'Financial Times' }
    'reuters' = @{ Url = 'https://news.google.com/rss/search?q=when%3A7d+site%3Areuters.com&ceid=US%3Aen&hl=en-US&gl=US'; Source = 'Reuters'; PublisherHost = 'reuters.com' }
    'jordan-times' = @{ Url = 'https://news.google.com/rss/search?q=when%3A7d+site%3Ajordantimes.com%2Fnews%2Flocal&ceid=US%3Aen&hl=en-US&gl=US'; Source = 'Jordan Times'; PublisherHost = 'jordantimes.com' }
    'petra' = @{ Url = 'https://news.google.com/rss/search?q=when%3A7d+site%3Apetra.gov.jo%2Fen&ceid=US%3Aen&hl=en-US&gl=US'; Source = 'Petra'; PublisherHost = 'petra.gov.jo' }
    'al-mamlaka' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Aalmamlakatv.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Al Mamlaka'; PublisherHost = 'almamlakatv.com' }
    'al-rai' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Aalrai.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Al Rai'; PublisherHost = 'alrai.com' }
    'ad-dustour' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Aaddustour.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Ad-Dustour'; PublisherHost = 'addustour.com' }
    'khaberni' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Akhaberni.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Khaberni'; PublisherHost = 'khaberni.com' }
    'jordan-zad' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Ajordanzad.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Jordan Zad'; PublisherHost = 'jordanzad.com' }
    'ammon-news' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Aammonnews.net&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Ammon News'; PublisherHost = 'ammonnews.net' }
    'al-wakaai' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Aalwakaai.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Al Wakaai'; PublisherHost = 'alwakaai.com' }
    'nabaa-jordan' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Anabaajordan.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Nabaa Jordan'; PublisherHost = 'nabaajordan.com' }
    'saraya-news' = @{ Url = 'https://news.google.com/rss/search?q=when%3A1d+site%3Asarayanews.com&hl=ar&gl=JO&ceid=JO%3Aar'; Source = 'Saraya News'; PublisherHost = 'sarayanews.com' }
    'al-ghad' = @{ Url = 'https://alghad.com/rss'; Source = 'Al Ghad' }
    '7iber' = @{ Url = 'https://www.7iber.com/feed/'; Source = '7iber' }
    'tehran-times' = @{ Url = 'https://www.tehrantimes.com/rss'; Source = 'Tehran Times' }
    'irna' = @{ Url = 'https://en.irna.ir/rss'; Source = 'IRNA' }
    'mehr' = @{ Url = 'https://en.mehrnews.com/rss'; Source = 'Mehr News Agency' }
  }
  if (-not $feeds.ContainsKey($Feed)) { throw 'Choose a supported news feed.' }
  $key = "feed:$Feed"
  $cached = $script:BriefingCache[$key]
  if (-not $Force -and $cached -and $cached.Expires -gt [DateTime]::UtcNow) { return $cached.Articles }
  $config = $feeds[$Feed]
  $response = Invoke-WebRequest -Method Get -Uri $config.Url -UseBasicParsing -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
  if ($Feed -eq 'roya-jordan') {
    $articles = @(ConvertFrom-RoyaJordanNews ([string]$response.Content))
  } elseif ($config.PublisherHost) {
    $articles = @(ConvertFrom-GoogleNewsFeed -Content ([string]$response.Content) -Source $config.Source -PublisherHost $config.PublisherHost)
  } else {
    $articles = @(ConvertFrom-RssFeed -Content $response.Content -Topic '' -Source $config.Source -Max 100)
    if ($Feed -eq 'al-ghad') {
      $articles = @($articles | Where-Object { $_.url -match '^https://alghad\.com/Section-199/' })
    } elseif ($Feed -eq '7iber') {
      $articles = @($articles | Where-Object { "$($_.title) $($_.summary)" -match '\u0627\u0644[\u0623\u0627]\u0631\u062f\u0646|\u0639\u0645\u0651?\u0627\u0646' })
    }
  }
  $script:BriefingCache[$key] = @{ Articles = $articles; Expires = [DateTime]::UtcNow.AddMinutes(10) }
  return $articles
}

function ConvertTo-Coordinate {
  param([string]$Text, [double]$Min, [double]$Max)
  $value = 0.0
  if (-not [double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) { return $null }
  if ([double]::IsNaN($value) -or $value -lt $Min -or $value -gt $Max) { return $null }
  return [math]::Round($value, 3)
}

function Get-Weather {
  param([double]$Latitude = 31.9539, [double]$Longitude = 35.9106)
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $lat = $Latitude.ToString($inv)
  $lon = $Longitude.ToString($inv)
  return Get-CachedValue "weather:$lat,$lon" 10 {
    $uri = "https://api.open-meteo.com/v1/forecast?latitude=$lat&longitude=$lon&current=temperature_2m,relative_humidity_2m,apparent_temperature,precipitation,weather_code,wind_speed_10m&daily=weather_code,temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=3"
    Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 30
  }
}

function Search-Locations {
  param([string]$Query)
  $q = $Query.Trim()
  if ($q.Length -lt 2 -or $q.Length -gt 80) { throw 'Enter between 2 and 80 characters to search for a place.' }
  return Get-CachedValue "geo:$($q.ToLowerInvariant())" 1440 {
    $uri = 'https://geocoding-api.open-meteo.com/v1/search?count=5&language=en&format=json&name=' + (Encode-QueryValue $q)
    $result = Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 30
    @($result.results | ForEach-Object {
      [pscustomobject]@{
        name = [string]$_.name
        region = [string]$_.admin1
        country = [string]$_.country
        latitude = [double]$_.latitude
        longitude = [double]$_.longitude
      }
    })
  }
}

function Search-Jobs {
  param([string]$Source, [switch]$AllowQuery)
  $kind = $Source
  $sources = @{
    remotive = @{ uri = 'https://remotive.com/api/remote-jobs?limit=100'; ttl = 360; name = 'Remotive' }
    remoteok = @{ uri = 'https://remoteok.com/api'; ttl = 60; name = 'Remote OK' }
    himalayas = @{ uri = 'https://himalayas.app/jobs/api/search?worldwide=true&page=1'; ttl = 60; name = 'Himalayas' }
    careem = @{ uri = 'https://boards-api.greenhouse.io/v1/boards/careem/jobs?content=true'; ttl = 60; name = 'Careem' }
    agoda = @{ uri = 'https://boards-api.greenhouse.io/v1/boards/agoda/jobs?content=true'; ttl = 60; name = 'Agoda' }
    stripe = @{ uri = 'https://boards-api.greenhouse.io/v1/boards/stripe/jobs?content=true'; ttl = 60; name = 'Stripe' }
    cloudflare = @{ uri = 'https://boards-api.greenhouse.io/v1/boards/cloudflare/jobs?content=true'; ttl = 60; name = 'Cloudflare' }
    airbnb = @{ uri = 'https://boards-api.greenhouse.io/v1/boards/airbnb/jobs?content=true'; ttl = 60; name = 'Airbnb' }
    jobicy = @{ uri = 'https://jobicy.com/api/v2/remote-jobs?count=50&geo=anywhere'; ttl = 60; name = 'Jobicy' }
    workingnomads = @{ uri = 'https://www.workingnomads.com/api/exposed_jobs/'; ttl = 60; name = 'Working Nomads' }
  }
  foreach ($board in @(
    @('gitlab', 'GitLab'), @('databricks', 'Databricks'), @('datadog', 'Datadog'), @('elastic', 'Elastic'), @('mongodb', 'MongoDB'),
    @('canonical', 'Canonical'), @('okta', 'Okta'), @('fivetran', 'Fivetran'), @('sigmacomputing', 'Sigma Computing'),
    @('xendit', 'Xendit'), @('wise', 'Wise'), @('figma', 'Figma'), @('coinbase', 'Coinbase'), @('binance', 'Binance'), @('okx', 'OKX'), @('twilio', 'Twilio'),
    @('affirm', 'Affirm'), @('brex', 'Brex'), @('mixpanel', 'Mixpanel'), @('pagerduty', 'PagerDuty'), @('newrelic', 'New Relic'), @('jfrog', 'JFrog'),
    @('payoneer', 'Payoneer'), @('thunes', 'Thunes'), @('reddit', 'Reddit'), @('pinterest', 'Pinterest')
  )) {
    $sources[$board[0]] = @{ uri = "https://boards-api.greenhouse.io/v1/boards/$($board[0])/jobs?content=true"; ttl = 60; name = $board[1] }
  }
  foreach ($slug in @('palantir', 'gohighlevel', 'crypto', 'nium', 'mindtickle', 'jumpcloud')) {
    $sources["lever-$slug"] = @{ uri = "https://api.lever.co/v0/postings/${slug}?mode=json"; ttl = 60; name = "$slug"; kind = 'lever' }
  }
  foreach ($slug in @('notion', 'ramp', 'openai', 'vanta', 'snowflake', 'supabase', 'cohere', 'airwallex', 'clickhouse', 'lovable', 'hex', 'sentry', 'astronomer', 'modal', 'replit', 'temporal', '1password', 'linear', 'sierra')) {
    $sources["ashby-$slug"] = @{ uri = "https://api.ashbyhq.com/posting-api/job-board/$slug"; ttl = 60; name = "$slug"; kind = 'ashby' }
  }
  $sources['jobicydata'] = @{ uri = 'https://jobicy.com/api/v2/remote-jobs?count=100&industry=data-science'; ttl = 60; name = 'Jobicy' }
  if ($AllowQuery -and $Source -like 'himalayas-q:*') {
    $query = $Source.Substring(12).Trim()
    if ($query.Length -lt 2 -or $query.Length -gt 40) { throw 'Invalid job search phrase.' }
    $sources[$Source] = @{ uri = 'https://himalayas.app/jobs/api/search?q=' + [uri]::EscapeDataString($query) + '&page={0}'; ttl = 60; name = 'Himalayas'; pages = 5 }
    $kind = 'himalayas'
  } elseif ($Source -eq 'jobicydata') { $kind = 'jobicy' }
  elseif ($sources.ContainsKey($Source) -and $sources[$Source].kind) { $kind = $sources[$Source].kind }
  if (-not $sources.ContainsKey($Source)) { throw 'Unknown job source.' }
  $config = $sources[$Source]
  # A separate lock per source avoids duplicate in-flight requests while allowing sources to run in parallel.
  [System.Threading.Monitor]::Enter($script:Locks.Jobs)
  try {
    if (-not $script:Locks.ContainsKey("jobs:$Source")) { $script:Locks["jobs:$Source"] = New-Object object }
    $lock = $script:Locks["jobs:$Source"]
  } finally { [System.Threading.Monitor]::Exit($script:Locks.Jobs) }
  [System.Threading.Monitor]::Enter($lock)
  try {
    return Get-CachedValue "jobs:$Source" $config.ttl {
      if ($config.pages) {
        $items = @()
        for ($page = 1; $page -le $config.pages; $page++) {
          $pageResult = Invoke-RestMethod -Method Get -Uri ($config.uri -f $page) -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
          if ($null -eq $pageResult.jobs -or $pageResult.jobs -isnot [array]) { throw "$($config.name) returned an invalid jobs response." }
          if (-not $pageResult.jobs.Count) { break }
          $items += @($pageResult.jobs)
        }
        $result = [pscustomobject]@{ jobs = $items }
      } else {
        $result = Invoke-RestMethod -Method Get -Uri $config.uri -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
      }
      if ($Source -eq 'remoteok') { $items = @($result | Where-Object { $_.position -and $_.url }) }
      elseif ($kind -eq 'lever') {
        if ($result -isnot [array]) { throw "$($config.name) returned an invalid jobs response." }
        $items = @($result)
      }
      elseif ($Source -eq 'workingnomads') {
        if ($result -isnot [array]) { throw "$($config.name) returned an invalid jobs response." }
        $items = @($result)
      }
      else {
        if ($null -eq $result.jobs -or $result.jobs -isnot [array]) { throw "$($config.name) returned an invalid jobs response." }
        $items = @($result.jobs)
      }
      foreach ($item in $items) {
        $title = ''; $company = ''; $url = ''; $published = ''; $location = ''; $category = ''; $tags = @(); $description = ''; $expiry = 0; $restrictions = @(); $timezones = @(); $eligibilityKnown = $false
        switch ($kind) {
          'remotive' {
            $title = $item.title; $company = $item.company_name; $url = $item.url; $published = $item.publication_date
            $location = $item.candidate_required_location; $category = $item.category; $tags = @($item.tags); $description = $item.description
          }
          'remoteok' {
            $title = $item.position; $company = $item.company; $url = $item.url; $published = $item.date
            $location = $item.location; $tags = @($item.tags); $description = $item.description
          }
          'himalayas' {
            $title = $item.title; $company = $item.companyName; $url = $item.applicationLink
            $eligibilityKnown = $item.locationRestrictions -is [array] -and $item.timezoneRestrictions -is [array]
            $location = (@($item.locationRestrictions) -join ', '); $restrictions = @($item.locationRestrictions); $timezones = @($item.timezoneRestrictions)
            $tags = @($item.categories); $description = $item.description; $expiry = [long]$item.expiryDate
            if ($item.pubDate) { $published = [DateTimeOffset]::FromUnixTimeSeconds([long]$item.pubDate).ToString('o') }
          }
          'jobicy' {
            $title = $item.jobTitle; $company = $item.companyName; $url = $item.url; $published = $item.pubDate
            $location = $item.jobGeo; $category = (@($item.jobIndustry) -join ', '); $description = $item.jobDescription
          }
          'lever' {
            $title = $item.text; $company = $config.name; $url = $item.hostedUrl
            if ($item.createdAt) { $published = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$item.createdAt).ToString('o') }
            $location = (@($item.categories.allLocations) + @($item.categories.location) | Where-Object { $_ } | Select-Object -Unique) -join '; '
            $category = $item.categories.team; $description = $item.descriptionPlain + "
" + $item.additionalPlain
          }
          'ashby' {
            $title = $item.title; $company = $config.name; $url = $item.jobUrl; $published = $item.publishedAt
            $location = (@($item.location) + @($item.secondaryLocations | ForEach-Object { $_.location }) | Where-Object { $_ }) -join '; '
            $category = $item.department; $description = $item.descriptionHtml
          }
          'workingnomads' {
            $title = $item.title; $company = $item.company_name; $url = $item.url; $published = $item.pub_date
            $location = $item.location; $category = $item.category_name
            $tags = @(([string]$item.tags) -split ',' | ForEach-Object { $_.Trim() }); $description = $item.description
          }
          default {
            $title = $item.title; $company = $config.name; $url = $item.absolute_url
            $location = $item.location.name; $published = $item.updated_at; $description = $item.content
          }
        }
        if ($expiry -gt 0 -and $expiry -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { continue }
        if (-not $title -or ([string]$url) -notmatch '^https://') { continue }
        $description = [Net.WebUtility]::HtmlDecode([Net.WebUtility]::HtmlDecode([string]$description))
        $description = [regex]::Replace($description, '(?i)<\s*(?:br\s*/?|/p|/div|/li|/h[1-6]|/tr)\s*>', "`n")
        $description = [regex]::Replace($description, '<[^>]*>', ' ')
        $description = [regex]::Replace($description, '[^\S\r\n]+', ' ').Trim()
        [pscustomobject]@{
          title = [string]$title; company = [string]$company; url = [string]$url; published = [string]$published
          location = [string]$location; category = [string]$category; tags = @($tags | Where-Object { $_ } | ForEach-Object { [string]$_ })
          description = $description.Substring(0, [Math]::Min(100000, $description.Length))
          descriptionTruncated = $description.Length -gt 100000
          source = $config.name; restrictions = @($restrictions | Where-Object { $_ }); timezones = @($timezones | Where-Object { $null -ne $_ }); eligibilityKnown = $eligibilityKnown; expiry = $expiry
        }
      }
    }
  } finally { [System.Threading.Monitor]::Exit($lock) }
}

function Get-CareerEmbeddings {
  param([object[]]$Texts)
  if ($Texts.Count -lt 1 -or $Texts.Count -gt 8) { throw 'Send between 1 and 8 text segments.' }
  foreach ($text in $Texts) {
    if ($text -isnot [string] -or -not $text.Trim() -or $text.Length -gt 1400) { throw 'A text segment is empty or too long.' }
  }
  $payload = ConvertTo-Json -InputObject @{ model = 'embeddinggemma:300m-qat-q8_0'; input = @($Texts); truncate = $false; keep_alive = '5m' } -Depth 5 -Compress
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.UseProxy = $false
  $handler.AllowAutoRedirect = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(180)
  $content = New-Object System.Net.Http.StringContent($payload, [Text.Encoding]::UTF8, 'application/json')
  try {
    try { $response = $client.PostAsync('http://127.0.0.1:11434/api/embed', $content).GetAwaiter().GetResult() }
    catch { throw 'Local AI is unavailable. Start Ollama and ensure embeddinggemma:300m-qat-q8_0 is installed.' }
    try {
      if (-not $response.IsSuccessStatusCode) { throw 'Local AI could not process a segment. Check that embeddinggemma:300m-qat-q8_0 is installed and running.' }
      $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
      try { $data = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Local AI returned an unreadable response.' }
      if ($data.embeddings -isnot [array] -or $data.embeddings.Count -ne $Texts.Count) { throw 'Local AI returned an invalid response.' }
      return ,@($data.embeddings)
    } finally { $response.Dispose() }
  } finally { $content.Dispose(); $client.Dispose(); $handler.Dispose() }
}

function Get-CareerTextChunks {
  param([string]$Text)
  $remaining = [regex]::Replace($Text, '\s+', ' ').Trim()
  $chunks = New-Object System.Collections.ArrayList
  while ($remaining.Length -gt 0) {
    $end = [Math]::Min(800, $remaining.Length)
    if ($end -lt $remaining.Length) {
      $boundary = $remaining.LastIndexOf(' ', $end)
      if ($boundary -gt 400) { $end = $boundary }
      if ([char]::IsHighSurrogate($remaining[$end - 1])) { $end-- }
    }
    [void]$chunks.Add($remaining.Substring(0, $end).Trim())
    $remaining = $remaining.Substring($end).Trim()
  }
  return ,$chunks.ToArray()
}

function Test-CareerGeneration {
  param([string]$Generation)
  return $script:CareerState.Generation -ceq $Generation
}

function Get-CareerVectors {
  param([string[]]$Texts, [string]$Generation)
  $vectors = New-Object System.Collections.ArrayList
  for ($i = 0; $i -lt $Texts.Count; $i += 8) {
    if (-not (Test-CareerGeneration $Generation)) { throw 'Career scan was superseded.' }
    $end = [Math]::Min($i + 7, $Texts.Count - 1)
    $batch = @($Texts[$i..$end])
    $response = Get-CareerEmbeddings $batch
    foreach ($vector in $response) { [void]$vectors.Add([double[]]$vector) }
  }
  return ,$vectors.ToArray()
}

function Get-CareerJobSegments {
  param($Job)
  $title = [string]$Job.title
  if ($title.Length -gt 200) { $title = $title.Substring(0, 200) }
  $description = [regex]::Replace([string]$Job.description, '\s+', ' ').Trim()
  # Titles, intros and requirements carry the fit signal; benefits and legal text only add noise and embedding time.
  $text = $description.Substring(0, [Math]::Min(1000, $description.Length))
  if ($description.Length -gt 1000) {
    $found = [regex]::Match($description.Substring(1000), '(?i)\b(?:requirements|qualifications|what you(?:''ll| will) need|what we(?:''re| are) looking for|who you are|must[- ]have|you have|about you)\b')
    if ($found.Success) {
      $start = 1000 + $found.Index
      $text += ' ' + $description.Substring($start, [Math]::Min(1000, $description.Length - $start))
    }
  }
  $sections = Get-CareerTextChunks $text
  if (-not $sections.Count) { $sections = @($title) }
  return ,@($sections | ForEach-Object { "title: $title | text: $_" })
}

function Test-CareerJobFresh {
  param($Job, [int]$MaxAgeDays)
  $published = [DateTimeOffset]::MinValue
  # Unparseable or missing dates are kept; sources like Greenhouse only expose a last-updated time.
  if (-not [DateTimeOffset]::TryParse([string]$Job.published, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$published)) { return $true }
  return $published -ge [DateTimeOffset]::UtcNow.AddDays(-$MaxAgeDays)
}

function Get-CareerEmbeddingCache {
  [Threading.Monitor]::Enter($script:CareerState.Lock)
  try {
    if ($null -eq $script:CareerState.EmbedCache) {
      $cache = @{}
      $path = [string]$script:CareerState.EmbedCachePath
      if ($path -and (Test-Path -LiteralPath $path)) {
        try {
          foreach ($line in [IO.File]::ReadAllLines($path)) {
            $parts = $line.Split("`t")
            if ($parts.Count -ne 2) { continue }
            $bytes = [Convert]::FromBase64String($parts[1])
            $vector = New-Object 'single[]' ($bytes.Length / 4)
            [Buffer]::BlockCopy($bytes, 0, $vector, 0, $bytes.Length)
            $cache[$parts[0]] = $vector
          }
        } catch { $cache = @{} }
      }
      $script:CareerState.EmbedCache = $cache
    }
    return $script:CareerState.EmbedCache
  } finally { [Threading.Monitor]::Exit($script:CareerState.Lock) }
}

function Save-CareerEmbeddingCache {
  param([hashtable]$Keep)
  $path = [string]$script:CareerState.EmbedCachePath
  if (-not $path) { return }
  $cache = Get-CareerEmbeddingCache
  $builder = New-Object Text.StringBuilder
  foreach ($key in @($cache.Keys)) {
    if ($Keep -and -not $Keep.ContainsKey($key)) { [void]$cache.Remove($key); continue }
    $vector = [single[]]$cache[$key]
    $bytes = New-Object byte[] ($vector.Length * 4)
    [Buffer]::BlockCopy($vector, 0, $bytes, 0, $bytes.Length)
    [void]$builder.Append($key).Append("`t").Append([Convert]::ToBase64String($bytes)).Append("`n")
  }
  try {
    $folder = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    Write-FileAtomic $path ([Text.Encoding]::UTF8.GetBytes($builder.ToString()))
  } catch { }
}

function Get-CareerSegmentKeys {
  param([string[]]$Texts)
  $hash = [Security.Cryptography.SHA256]::Create()
  try {
    return ,@($Texts | ForEach-Object { [Convert]::ToBase64String($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes("embeddinggemma:300m-qat-q8_0`n$_"))) })
  } finally { $hash.Dispose() }
}

# Only public posting text is cached on disk; CV and preference text never reaches this cache.
function Get-CareerDocumentVectors {
  param([string[]]$Texts, [string]$Generation, [hashtable]$Used)
  $cache = Get-CareerEmbeddingCache
  $keys = Get-CareerSegmentKeys $Texts
  $missing = @(0..($Texts.Count - 1) | Where-Object { -not $cache.ContainsKey($keys[$_]) })
  if ($missing.Count) {
    $vectors = Get-CareerVectors @($missing | ForEach-Object { $Texts[$_] }) $Generation
    for ($i = 0; $i -lt $missing.Count; $i++) { $cache[$keys[$missing[$i]]] = [single[]]$vectors[$i] }
  }
  if ($Used) { foreach ($key in $keys) { $Used[$key] = $true } }
  $result = New-Object System.Collections.ArrayList
  foreach ($key in $keys) { [void]$result.Add([double[]]$cache[$key]) }
  return ,$result.ToArray()
}

function Get-CareerSimilarity {
  param([object[]]$Queries, [object[]]$Documents)
  if (-not $Queries.Count -or -not $Documents.Count) { throw 'Local AI returned no vectors.' }
  $bests = New-Object 'System.Collections.Generic.List[double]'
  foreach ($query in $Queries) {
    $best = -2.0
    foreach ($doc in $Documents) {
      if (-not $query.Count -or $query.Count -ne $doc.Count) { throw 'Local AI returned incompatible vectors.' }
      $dot = 0.0; $aa = 0.0; $bb = 0.0
      for ($i = 0; $i -lt $query.Count; $i++) {
        $a = [double]$query[$i]; $b = [double]$doc[$i]
        if ([double]::IsNaN($a) -or [double]::IsInfinity($a) -or [double]::IsNaN($b) -or [double]::IsInfinity($b)) { throw 'Local AI returned invalid vectors.' }
        $dot += $a * $b; $aa += $a * $a; $bb += $b * $b
      }
      if ($aa -eq 0 -or $bb -eq 0) { throw 'Local AI returned an empty vector.' }
      $best = [Math]::Max($best, $dot / [Math]::Sqrt($aa * $bb))
    }
    $bests.Add($best)
  }
  # Sections such as education match few postings, so only the strongest half of CV sections counts.
  $bests.Sort(); $bests.Reverse()
  $take = [Math]::Max(1, [int][Math]::Ceiling($bests.Count / 2))
  $sum = 0.0
  for ($i = 0; $i -lt $take; $i++) { $sum += $bests[$i] }
  return $sum / $take
}

function Get-CareerJobRegions {
  param($Job)
  $location = [string]$Job.location
  $regions = New-Object System.Collections.ArrayList
  if ($location -match '(?i)\b(jordan|amman|aqaba|irbid|zarqa)\b') { [void]$regions.Add('jordan') }
  if ($location -match '(?i)\b(southeast asia|south east asia|singapore|malaysia|indonesia|thailand|vietnam|viet nam|philippines|cambodia|laos|lao pdr|myanmar|burma|brunei|timor-leste|east timor|jakarta|bangkok|manila|kuala lumpur|ho chi minh|hanoi|phnom penh)\b') { [void]$regions.Add('sea') }
  $description = [regex]::Replace([string]$Job.description, '\s+', ' ')
  $restricted = $description -match '(?i)\b(?:must|only|restricted|eligible|authorized|authorised|required)\b.{0,70}\b(?:located|based|residen|country|countries|timezone|time zone|work permit|visa)\b|\b(?:located|based|residen)\b.{0,60}\b(?:only|must|required)\b'
  if (-not $restricted -and $Job.source -eq 'Himalayas' -and $Job.eligibilityKnown -eq $true -and @($Job.restrictions).Count -eq 0) {
    $timezones = @($Job.timezones)
    $allOffsets = @(-11, -10, -9.5, -9, -8, -7, -6, -5, -4, -3.5, -3, -2, -1, 0, 1, 2, 3, 3.5, 4, 4.5, 5, 5.5, 5.75, 6, 6.5, 7, 8, 8.75, 9, 9.5, 10, 10.5, 11, 12, 12.75, 13, 14)
    $missing = @($allOffsets | Where-Object { $timezones -notcontains $_ })
    if ($timezones.Count -eq 0 -or $missing.Count -eq 0) { [void]$regions.Add('worldwide') }
  } elseif (-not $restricted -and $Job.source -in @('Remotive', 'Remote OK', 'Jobicy', 'Working Nomads') -and $location -match '^(?i:worldwide|anywhere|anywhere in the world|worldwide remote|remote worldwide)$') {
    [void]$regions.Add('worldwide')
  }
  return ,$regions.ToArray()
}

function Get-WorkdaySites {
  $path = Join-Path $script:Root 'workday-sites.csv'
  if (-not (Test-Path -LiteralPath $path)) { throw 'The Workday site list is missing.' }
  $sites = New-Object System.Collections.ArrayList
  foreach ($row in @(Import-Csv -LiteralPath $path)) {
    if ($row.url -match '^https://([a-z0-9-]+)\.(wd\d+)\.myworkdayjobs\.com/([A-Za-z0-9_-]+)$') {
      [void]$sites.Add([pscustomobject]@{ Tenant = $Matches[1]; Host = "$($Matches[1]).$($Matches[2]).myworkdayjobs.com"; Site = $Matches[3] })
    }
  }
  return $sites.ToArray()
}

function Get-WorkdayPostedAge {
  param([string]$PostedOn)
  if ($PostedOn -match '(?i)today') { return 0 }
  if ($PostedOn -match '(?i)yesterday') { return 1 }
  if ($PostedOn -match '(?i)(\d+)\+?\s+days?') { if ($PostedOn -match '\+') { return 99 }; return [int]$Matches[1] }
  return 99
}

function Invoke-WorkdayBatch {
  # Runs requests concurrently in batches; failed requests yield $null so one broken site never stops a scan.
  param($Client, [object[]]$Requests, [int]$BatchSize = 100)
  $results = New-Object 'object[]' $Requests.Count
  for ($start = 0; $start -lt $Requests.Count; $start += $BatchSize) {
    $end = [Math]::Min($start + $BatchSize, $Requests.Count)
    $tasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
    for ($i = $start; $i -lt $end; $i++) {
      $request = $Requests[$i]
      if ($request.Body) {
        $content = New-Object System.Net.Http.StringContent($request.Body, [Text.Encoding]::UTF8, 'application/json')
        $tasks.Add($Client.PostAsync($request.Uri, $content))
      } else { $tasks.Add($Client.GetAsync($request.Uri)) }
    }
    try { [void][System.Threading.Tasks.Task]::WaitAll($tasks.ToArray(), 90000) } catch { }
    for ($i = $start; $i -lt $end; $i++) {
      $task = $tasks[$i - $start]
      if ($task.Status -ne 'RanToCompletion') { continue }
      $response = $task.Result
      try {
        if ($response.IsSuccessStatusCode) { $results[$i] = $response.Content.ReadAsStringAsync().Result | ConvertFrom-Json }
      } catch { } finally { $response.Dispose() }
    }
  }
  return ,$results
}

function Search-WorkdayJobs {
  param([string]$Phrase, [int]$MaxAgeDays = 14, [int]$MaxDetails = 120)
  $Phrase = $Phrase.Trim()
  if ($Phrase.Length -lt 2 -or $Phrase.Length -gt 40) { throw 'Invalid job search phrase.' }
  return Get-CachedValue "jobs:workday:$Phrase" 60 {
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(12)
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'DaybookLocal/1.0')
    try {
      $sites = @(Get-WorkdaySites)
      $body = @{ appliedFacets = @{}; limit = 20; offset = 0; searchText = $Phrase } | ConvertTo-Json -Compress
      $requests = @($sites | ForEach-Object { @{ Uri = "https://$($_.Host)/wday/cxs/$($_.Tenant)/$($_.Site)/jobs"; Body = $body } })
      $responses = Invoke-WorkdayBatch $client $requests
      $answered = 0; $candidates = New-Object System.Collections.ArrayList
      for ($i = 0; $i -lt $sites.Count; $i++) {
        $response = $responses[$i]
        if ($null -eq $response -or $null -eq $response.jobPostings) { continue }
        $answered++
        foreach ($posting in @($response.jobPostings)) {
          if (-not $posting.externalPath -or (Get-WorkdayPostedAge ([string]$posting.postedOn)) -gt $MaxAgeDays) { continue }
          $locationText = [string]$posting.locationsText
          $regions = Get-CareerJobRegions @{ location = $locationText; description = ''; source = 'Workday' }
          # Multi-location postings hide their places, so the detail page decides.
          if (-not @($regions).Count -and $locationText -notmatch '(?i)^\d+\s+locations?$') { continue }
          [void]$candidates.Add([pscustomobject]@{ Site = $sites[$i]; Posting = $posting; Known = [bool]@($regions).Count })
        }
      }
      if (-not $answered) { throw 'No Workday site answered.' }
      $picked = @($candidates | Sort-Object { -not $_.Known } | Select-Object -First $MaxDetails)
      $detailRequests = @($picked | ForEach-Object { @{ Uri = "https://$($_.Site.Host)/wday/cxs/$($_.Site.Tenant)/$($_.Site.Site)$($_.Posting.externalPath)"; Body = $null } })
      $details = if ($detailRequests.Count) { Invoke-WorkdayBatch $client $detailRequests } else { @() }
      $jobs = New-Object System.Collections.ArrayList
      for ($i = 0; $i -lt $picked.Count; $i++) {
        $info = $details[$i].jobPostingInfo
        if ($null -eq $info -or -not $info.title -or ([string]$info.externalUrl) -notmatch '^https://') { continue }
        $location = (@($info.location) + @($info.additionalLocations) | Where-Object { $_ }) -join '; '
        $detailRegions = Get-CareerJobRegions @{ location = $location; description = ''; source = 'Workday' }
        if (-not @($detailRegions).Count) { continue }
        $detailRegions = Get-CareerJobRegions @{ location = $location; description = ''; source = 'Workday' }
        if (-not @($detailRegions).Count) { continue }
        $description = [Net.WebUtility]::HtmlDecode([Net.WebUtility]::HtmlDecode([string]$info.jobDescription))
        $description = [regex]::Replace($description, '(?i)<\s*(?:br\s*/?|/p|/div|/li|/h[1-6]|/tr)\s*>', "`n")
        $description = [regex]::Replace($description, '<[^>]*>', ' ')
        $description = [regex]::Replace($description, '[^\S\r\n]+', ' ').Trim()
        [void]$jobs.Add([pscustomobject]@{
          title = [string]$info.title; company = [string]$picked[$i].Site.Tenant; url = [string]$info.externalUrl; published = [string]$info.startDate
          location = $location; category = ''; tags = @()
          description = $description.Substring(0, [Math]::Min(100000, $description.Length))
          descriptionTruncated = $description.Length -gt 100000
          source = 'Workday'; restrictions = @(); timezones = @(); eligibilityKnown = $false; expiry = 0
        })
      }
      return $jobs.ToArray()
    } finally { $client.Dispose() }
  }
}

function ConvertFrom-HtmlText {
  param([string]$Html)
  $text = [Net.WebUtility]::HtmlDecode([Net.WebUtility]::HtmlDecode($Html))
  $text = [regex]::Replace($text, '(?is)<(script|style)\b.*?</\1>', ' ')
  $text = [regex]::Replace($text, '(?i)<\s*(?:br\s*/?|/p|/div|/li|/h[1-6]|/tr)\s*>', "`n")
  $text = [regex]::Replace($text, '<[^>]*>', ' ')
  $text = [regex]::Replace($text, '[^\S\r\n]+', ' ')
  return ([regex]::Replace($text, '\s*\n\s*', "`n")).Trim()
}

function Get-CareerTitleTokens {
  param([string]$Title)
  $stop = @('and', 'the', 'for', 'of', 'a', 'an', 'in', 'at', 'to', 'remote', 'hybrid', 'senior', 'sr', 'jr', 'junior')
  $tokens = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($m in [regex]::Matches($Title.ToLowerInvariant(), '[\p{L}\p{N}+#]+')) { if ($m.Value -notin $stop) { [void]$tokens.Add($m.Value) } }
  return ,$tokens
}

function Test-CareerTitleSimilar {
  param([string]$A, [string]$B)
  $x = Get-CareerTitleTokens $A; $y = Get-CareerTitleTokens $B
  if (-not $x.Count -or -not $y.Count) { return $false }
  $common = 0
  foreach ($t in $x) { if ($y.Contains($t)) { $common++ } }
  return ($common / [Math]::Max($x.Count, $y.Count)) -ge 0.7
}

function Get-LinkedInAlertRoles {
  param([string]$Html, [string]$Received)
  $anchors = [regex]::Matches($Html, '<a\b[^>]*href="([^"]+)"[^>]*>(.*?)</a>', 'Singleline')
  $roles = New-Object System.Collections.ArrayList
  $starts = New-Object System.Collections.ArrayList
  for ($i = 0; $i -lt $anchors.Count; $i++) {
    $href = [Net.WebUtility]::HtmlDecode($anchors[$i].Groups[1].Value)
    if ($href -match '[?&]url=([^&]+)') { $href = [Uri]::UnescapeDataString($Matches[1]) }
    if ($href -notmatch '(?i)linkedin\.com/comm/jobs/view/(\d+)|linkedin\.com/jobs/view/(\d+)') { continue }
    $id = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    $title = ([regex]::Replace((ConvertFrom-HtmlText $anchors[$i].Groups[2].Value), '\s+', ' ')).Trim()
    if (-not $title -or $title.Length -gt 140 -or $title -match '(?i)\bis hiring\b|^Hi\b|^View ') { continue }
    [void]$starts.Add(@{ Id = $id; Title = $title; End = $anchors[$i].Index + $anchors[$i].Length })
  }
  $seenIds = @{}
  for ($i = 0; $i -lt $starts.Count; $i++) {
    $entry = $starts[$i]
    if ($seenIds.ContainsKey($entry.Id)) { continue }
    $limit = if ($i + 1 -lt $starts.Count) { $starts[$i + 1].End } else { $Html.Length }
    $segment = $Html.Substring($entry.End, [Math]::Min(4000, [Math]::Max(0, $limit - $entry.End)))
    $company = ''; $location = ''
    foreach ($line in ((ConvertFrom-HtmlText $segment) -split "`n")) {
      if ($line.Length -lt 150 -and $line -match '^(.+?)\s\u00B7\s(.+)$') { $company = $Matches[1].Trim(); $location = $Matches[2].Trim(); break }
    }
    if (-not $company) { continue }
    $seenIds[$entry.Id] = $true
    [void]$roles.Add([pscustomobject]@{ id = $entry.Id; title = $entry.Title; company = $company; location = $location; published = $Received })
  }
  return $roles.ToArray()
}

function Invoke-CareerSearchResults {
  param([string]$Query)
  $request = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::Get), ('https://html.duckduckgo.com/html/?q=' + [Uri]::EscapeDataString($Query))
  $request.Headers.TryAddWithoutValidation('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Daybook/1.0') | Out-Null
  $response = $script:Http.SendAsync($request).GetAwaiter().GetResult()
  try {
    if ([int]$response.StatusCode -ne 200) { throw "Search returned $([int]$response.StatusCode)." }
    $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  } finally { $response.Dispose() }
  $urls = New-Object System.Collections.ArrayList
  foreach ($m in [regex]::Matches($content, 'class="result__a" href="([^"]+)"')) {
    $raw = [Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
    if ($raw -match 'uddg=([^&]+)') { $raw = [Uri]::UnescapeDataString($Matches[1]) }
    if ($raw -match '^https://') { [void]$urls.Add($raw) }
  }
  return $urls.ToArray()
}

function Get-CareerPostingFromUrl {
  # Returns @{ Title; Description; Url } for a trusted careers page, or $null.
  param([string]$Url, [string]$Title, [string]$CompanySlug)
  $uri = [Uri]$Url
  $hostName = $uri.Host.ToLowerInvariant()
  $headers = @{ 'User-Agent' = 'DaybookLocal/1.0'; Accept = 'application/json' }
  if ($hostName -match '^([a-z0-9-]+)\.wd\d+\.myworkdayjobs\.com$') {
    $tenant = $Matches[1]
    if ($uri.AbsolutePath -notmatch '^/(?:[a-z]{2}-[A-Z]{2}/)?([A-Za-z0-9_-]+)(/job/.+)$') { return $null }
    $site = $Matches[1]; $path = $Matches[2]
    $detail = Invoke-RestMethod -Uri "https://$hostName/wday/cxs/$tenant/$site$path" -Headers $headers -TimeoutSec 20
    $info = $detail.jobPostingInfo
    if (-not $info.jobDescription) { return $null }
    return @{ Title = [string]$info.title; Description = (ConvertFrom-HtmlText ([string]$info.jobDescription)); Url = [string]$info.externalUrl }
  }
  if ($hostName -in @('boards.greenhouse.io', 'job-boards.greenhouse.io') -and $uri.AbsolutePath -match '^/([A-Za-z0-9_-]+)/jobs/(\d+)') {
    $job = Invoke-RestMethod -Uri "https://boards-api.greenhouse.io/v1/boards/$($Matches[1])/jobs/$($Matches[2])" -Headers $headers -TimeoutSec 20
    return @{ Title = [string]$job.title; Description = (ConvertFrom-HtmlText ([string]$job.content)); Url = [string]$job.absolute_url }
  }
  if ($hostName -eq 'jobs.lever.co' -and $uri.AbsolutePath -match '^/([A-Za-z0-9_-]+)/([0-9a-f-]{36})') {
    $job = Invoke-RestMethod -Uri "https://api.lever.co/v0/postings/$($Matches[1])/$($Matches[2])" -Headers $headers -TimeoutSec 20
    return @{ Title = [string]$job.text; Description = ([string]$job.descriptionPlain + "`n" + [string]$job.additionalPlain); Url = [string]$job.hostedUrl }
  }
  $knownBoards = '(^|\.)(linkedin|indeed|glassdoor|builtin|simplyhired|ziprecruiter|jooble|monster|talent|adzuna|jobrapido|learn4good|careerjet|bayt|naukri|facebook|reddit|youtube)\.'
  $own = $hostName -match '(^|\.)(ashbyhq|workable|smartrecruiters|icims|taleo|oraclecloud|successfactors|bamboohr|recruitee|breezy|jobvite)\.' -or ($CompanySlug.Length -ge 4 -and $hostName.Replace('-', '').Contains($CompanySlug))
  if ($hostName -match $knownBoards -or -not $own) { return $null }
  $page = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 20 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
  $html = [string]$page.Content
  foreach ($m in [regex]::Matches($html, '(?is)<script[^>]+application/ld\+json[^>]*>(.*?)</script>')) {
    try { $data = $m.Groups[1].Value | ConvertFrom-Json } catch { continue }
    foreach ($item in @($data) + @($data.'@graph')) {
      if ($item -and $item.'@type' -eq 'JobPosting' -and $item.description) {
        return @{ Title = [string]$item.title; Description = (ConvertFrom-HtmlText ([string]$item.description)); Url = $Url }
      }
    }
  }
  $text = ConvertFrom-HtmlText $html
  if ($text.Length -gt 800 -and $text.IndexOf($Title, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return @{ Title = $Title; Description = $text; Url = $Url } }
  return $null
}

function Get-CareerAtsJson {
  param([string]$Key, [string]$Uri, [string]$Method = 'Get', [string]$Body = '')
  return Get-CachedValue "ats:$Key" 30 {
    try {
      if ($Method -eq 'Post') { Invoke-RestMethod -Method Post -Uri $Uri -ContentType 'application/json' -Body $Body -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' } -TimeoutSec 20 }
      else { Invoke-RestMethod -Uri $Uri -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' } -TimeoutSec 20 }
    } catch { $null }
  }
}

function Get-CareerCompanySlugs {
  param([string]$Company)
  $clean = [regex]::Replace($Company.ToLowerInvariant(), '\b(inc|llc|ltd|limited|corp|corporation|gmbh|plc|co|sdn|bhd|pte|pty|group|holdings|the|enterprises|solutions|consulting)\b\.?', ' ')
  $words = @([regex]::Matches($clean, '[a-z0-9]+') | ForEach-Object { $_.Value })
  $slugs = New-Object System.Collections.ArrayList
  if ($words.Count) {
    foreach ($s in @(($words -join ''), ($words -join '-'), $words[0])) { if ($s.Length -ge 3 -and -not $slugs.Contains($s)) { [void]$slugs.Add($s) } }
  }
  return $slugs.ToArray()
}

function Find-CareerPostingOnAts {
  param([string]$Title, [string]$Company)
  foreach ($slug in @(Get-CareerCompanySlugs $Company)) {
    $gh = Get-CareerAtsJson "gh:$slug" "https://boards-api.greenhouse.io/v1/boards/$slug/jobs"
    foreach ($job in @($gh.jobs)) {
      if ($job.title -and (Test-CareerTitleSimilar ([string]$job.title) $Title)) {
        $detail = Get-CareerAtsJson "ghd:$($job.id)" "https://boards-api.greenhouse.io/v1/boards/$slug/jobs/$($job.id)"
        if ($detail.content) { return @{ Title = [string]$job.title; Description = (ConvertFrom-HtmlText ([string]$detail.content)); Url = [string]$job.absolute_url } }
      }
    }
    $lv = Get-CareerAtsJson "lv:$slug" "https://api.lever.co/v0/postings/${slug}?mode=json"
    foreach ($job in @($lv)) {
      if ($job.text -and (Test-CareerTitleSimilar ([string]$job.text) $Title)) {
        return @{ Title = [string]$job.text; Description = ([string]$job.descriptionPlain + "`n" + [string]$job.additionalPlain); Url = [string]$job.hostedUrl }
      }
    }
    $ab = Get-CareerAtsJson "ab:$slug" "https://api.ashbyhq.com/posting-api/job-board/$slug"
    foreach ($job in @($ab.jobs)) {
      if ($job.title -and (Test-CareerTitleSimilar ([string]$job.title) $Title)) {
        $text = if ($job.descriptionPlain) { [string]$job.descriptionPlain } else { ConvertFrom-HtmlText ([string]$job.descriptionHtml) }
        return @{ Title = [string]$job.title; Description = $text; Url = [string]$job.jobUrl }
      }
    }
    $wk = Get-CareerAtsJson "wk:$slug" "https://apply.workable.com/api/v1/widget/accounts/${slug}?details=true"
    foreach ($job in @($wk.jobs)) {
      if ($job.title -and (Test-CareerTitleSimilar ([string]$job.title) $Title)) {
        return @{ Title = [string]$job.title; Description = (ConvertFrom-HtmlText ([string]$job.description)); Url = [string]$job.url }
      }
    }
    $sr = Get-CareerAtsJson "sr:$slug" "https://api.smartrecruiters.com/v1/companies/$slug/postings?limit=100&q=$([Uri]::EscapeDataString($Title))"
    foreach ($job in @($sr.content)) {
      if ($job.name -and (Test-CareerTitleSimilar ([string]$job.name) $Title)) {
        $detail = Get-CareerAtsJson "srd:$($job.id)" "https://api.smartrecruiters.com/v1/companies/$slug/postings/$($job.id)"
        $sections = $detail.jobAd.sections
        $html = (@($sections.companyDescription.text, $sections.jobDescription.text, $sections.qualifications.text, $sections.additionalInformation.text) | Where-Object { $_ }) -join "`n"
        if ($html) { return @{ Title = [string]$job.name; Description = (ConvertFrom-HtmlText $html); Url = [string]$detail.postingUrl } }
      }
    }
    foreach ($site in @(Get-WorkdaySites | Where-Object { $_.Tenant -eq $slug -or ($slug.Length -ge 5 -and ($_.Tenant.Contains($slug) -or ($_.Tenant.Length -ge 5 -and $slug.Contains($_.Tenant)))) } | Select-Object -First 3)) {
      $body = @{ appliedFacets = @{}; limit = 20; offset = 0; searchText = $Title } | ConvertTo-Json -Compress
      $wd = Get-CareerAtsJson "wd:$($site.Host):$($site.Site):$Title" "https://$($site.Host)/wday/cxs/$($site.Tenant)/$($site.Site)/jobs" 'Post' $body
      foreach ($job in @($wd.jobPostings)) {
        if ($job.title -and $job.externalPath -and (Test-CareerTitleSimilar ([string]$job.title) $Title)) {
          $detail = Get-CareerAtsJson "wdd:$($site.Host):$($job.externalPath)" "https://$($site.Host)/wday/cxs/$($site.Tenant)/$($site.Site)$($job.externalPath)"
          $info = $detail.jobPostingInfo
          if ($info.jobDescription) { return @{ Title = [string]$info.title; Description = (ConvertFrom-HtmlText ([string]$info.jobDescription)); Url = [string]$info.externalUrl } }
        }
      }
    }
  }
  return $null
}

function Find-CareerPostingOnline {
  param([string]$Title, [string]$Company, $SearchState)
  $onAts = Find-CareerPostingOnAts $Title $Company
  if ($onAts -and ([string]$onAts.Description).Length -ge 200) { return $onAts }
  if ($SearchState.Blocked) { return $null }
  $slug = ([regex]::Replace($Company.ToLowerInvariant(), '[^a-z0-9]', ''))
  try { $urls = @(Invoke-CareerSearchResults "`"$Title`" $Company careers") }
  catch { $SearchState.Blocked = $true; return $null }
  $tried = 0
  foreach ($url in $urls) {
    if ($tried -ge 4) { break }
    try {
      $found = Get-CareerPostingFromUrl $url $Title $slug
      if ($null -eq $found) { continue }
      $tried++
      if ((Test-CareerTitleSimilar $found.Title $Title) -and ([string]$found.Description).Length -ge 200) { return $found }
    } catch { $tried++ }
  }
  return $null
}
function Get-LinkedInAlertJobs {
  param([int]$MaxAgeDays = 14, [int]$MaxLookups = 40)
  if (-not $script:TokenStore.ContainsKey('microsoft')) { return @() }
  $accessToken = Get-AccessToken 'microsoft'
  $headers = @{ Authorization = "Bearer $accessToken" }
  $since = [DateTime]::UtcNow.AddDays(-$MaxAgeDays).ToString('yyyy-MM-ddTHH:mm:ssZ')
  $uri = 'https://graph.microsoft.com/v1.0/me/messages?$top=40&$select=receivedDateTime,body&$filter=' + [Uri]::EscapeDataString("receivedDateTime ge $since and from/emailAddress/address eq 'jobalerts-noreply@linkedin.com'")
  $messages = @((Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 45).value)
  $roles = @{}
  foreach ($message in $messages) {
    if ($message.body.contentType -ne 'html') { continue }
    foreach ($role in @(Get-LinkedInAlertRoles ([string]$message.body.content) ([string]$message.receivedDateTime))) {
      if (-not $roles.ContainsKey($role.id)) { $roles[$role.id] = $role }
    }
  }
  $jobs = New-Object System.Collections.ArrayList
  $lookups = @{ n = 0 }; $searchState = @{ Blocked = $false }
  foreach ($role in ($roles.Values | Sort-Object published -Descending)) {
    $regions = Get-CareerJobRegions @{ location = $role.location; description = ''; source = 'LinkedIn alert' }
    if (-not @($regions).Count) { continue }
    $found = $null
    if ($lookups.n -lt $MaxLookups) {
      try {
        $found = Get-CachedValue "alert-posting:$($role.id)" 720 {
          $lookups.n++
          $result = Find-CareerPostingOnline $role.title $role.company $searchState
          if ($null -eq $result) { [pscustomobject]@{ None = $true } } else { $result }
        }
        if ($found -is [pscustomobject] -and $found.None) { $found = $null }
      } catch { }
    }
    $description = if ($found) { [string]$found.Description } else { '' }
    $finalUrl = if ($found -and $found.Url) { [string]$found.Url } else { "https://www.linkedin.com/jobs/view/$($role.id)" }
    [void]$jobs.Add([pscustomobject]@{
      title = $role.title; company = $role.company
      url = $finalUrl
      published = $role.published; location = $role.location; category = ''; tags = @()
      description = $description.Substring(0, [Math]::Min(100000, $description.Length)); descriptionTruncated = $description.Length -gt 100000
      source = 'LinkedIn alert'; descriptionFrom = if ($found) { ([Uri]$finalUrl).Host } else { '' }
      restrictions = @(); timezones = @(); eligibilityKnown = $false; expiry = 0
    })
  }
  return $jobs.ToArray()
}

function Get-CareerSourceResults {
  param([string[]]$Sources)
  $pending = New-Object System.Collections.ArrayList
  try {
    foreach ($source in $Sources) {
      $shell = [powershell]::Create()
      try {
        $shell.RunspacePool = $script:CareerState.SourcePool
        [void]$shell.AddScript({
          param($source)
          try { [pscustomobject]@{ Source = $source; Jobs = @(if ($source -like 'workday-q:*') { Search-WorkdayJobs $source.Substring(10) } elseif ($source -eq 'linkedin-alerts') { Get-LinkedInAlertJobs } else { Search-Jobs $source -AllowQuery }); Failed = $false } }
          catch { [pscustomobject]@{ Source = $source; Jobs = @(); Failed = $true } }
        }).AddArgument($source)
        [void]$pending.Add(@{ Shell = $shell; Handle = $shell.BeginInvoke() })
      } catch {
        $shell.Dispose()
        throw
      }
    }
    foreach ($item in $pending) {
      $item.Shell.EndInvoke($item.Handle)
    }
  } finally {
    foreach ($item in $pending) { $item.Shell.Dispose() }
  }
}

function Get-CareerPriorityTerms {
  param([string]$Text)
  $stop = @('the', 'and', 'for', 'with', 'from', 'this', 'that', 'your', 'you', 'our', 'their', 'have', 'has', 'are', 'was', 'were', 'will', 'can', 'job', 'role', 'roles', 'experience', 'work', 'working', 'skills', 'team', 'manager', 'management', 'lead', 'senior', 'years', 'including', 'support', 'responsible', 'company', 'professional', 'linkedin', 'www', 'com')
  $terms = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($match in [regex]::Matches($Text, '[\p{L}\p{N}][\p{L}\p{N}+#.-]{2,}')) {
    $word = $match.Value.TrimEnd('.', '-')
    if ($word.Length -ge 3 -and $word.Length -le 40 -and $word -notin $stop -and $word -notmatch '^\d+$') { [void]$terms.Add($word) }
  }
  return ,$terms
}

function Get-CareerJobPriority {
  param($Job, $Terms)
  $score = 0
  $titleTerms = Get-CareerPriorityTerms ([string]$Job.title)
  $description = [string]$Job.description
  $descriptionTerms = Get-CareerPriorityTerms ($description.Substring(0, [Math]::Min(3000, $description.Length)))
  foreach ($word in $titleTerms) { if ($Terms.Contains($word)) { $score += 4 } }
  foreach ($word in $descriptionTerms) { if ($Terms.Contains($word)) { $score++ } }
  return $score
}

function Get-CareerJobFingerprint {
  param($Job)
  $title = [string]$Job.title
  $content = "$($title.Length):$title$([string]$Job.description)"
  $hash = [Security.Cryptography.SHA256]::Create()
  try { return [Convert]::ToBase64String($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($content))) }
  finally { $hash.Dispose() }
}

function Set-CareerScanState {
  param([string]$Generation, [hashtable]$Values)
  [Threading.Monitor]::Enter($script:CareerState.Lock)
  try {
    if ($script:CareerState.Generation -cne $Generation) { return }
    foreach ($key in $Values.Keys) { $script:CareerState[$key] = $Values[$key] }
  } finally { [Threading.Monitor]::Exit($script:CareerState.Lock) }
}

function Get-CareerPreferencePhrases {
  param([string]$Preferences)
  $phrases = New-Object System.Collections.ArrayList
  foreach ($part in [regex]::Split($Preferences, '[,;\r\n]+')) {
    $phrase = [regex]::Replace($part.Trim().ToLowerInvariant(), '\s+(?:roles?|jobs?|positions?)$', '')
    if ($phrase.Length -ge 3 -and $phrase.Length -le 40) { [void]$phrases.Add($phrase) }
  }
  return ,$phrases.ToArray()
}

function Test-CareerPreferenceInTitle {
  param($Job, [string[]]$Phrases)
  $haystack = ("$($Job.title) $(@($Job.tags) -join ' ')").ToLowerInvariant()
  foreach ($phrase in $Phrases) { if ($haystack.Contains($phrase)) { return $true } }
  return $false
}

function New-CareerResult {
  param($Job, $Candidate, [double]$Score, [bool]$NearMiss)
  $posting = [string]$Job.description
  if ($posting.Length -gt 20000) { $posting = $posting.Substring(0, 20000) }
  if ($posting.Trim() -and $script:CareerState.Postings) { $script:CareerState.Postings[[string]$Job.url] = @{ title = [string]$Job.title; company = [string]$Job.company; description = $posting } }
  [pscustomobject]@{
    id = ([BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$Job.url))).Replace('-', '').Substring(0, 12).ToLowerInvariant()); title = $Job.title; company = $Job.company; url = $Job.url; location = $Job.location; source = $Job.source
    published = $Job.published; expiry = $Job.expiry; regions = @($Candidate.Regions); aiScore = $Score; nearMiss = $NearMiss
    hasDescription = [bool]([string]$Job.description).Trim(); descriptionTruncated = $Job.descriptionTruncated; descriptionFrom = [string]$Job.descriptionFrom; sourceKey = $Candidate.Source
  }
}

function Get-CareerResultList {
  param($Found, $Near)
  $hits = @($Found.Values | Where-Object { -not $_.nearMiss } | Sort-Object aiScore -Descending | Select-Object -First 100)
  $misses = @($Near.Values | Sort-Object aiScore -Descending)
  return @($hits) + @($misses)
}

function Test-CareerPreferenceInBody {
  param($Job, [string[]]$Phrases)
  $body = ([string]$Job.description).ToLowerInvariant()
  foreach ($phrase in $Phrases) {
    $count = 0; $at = 0
    while ($count -lt 3 -and ($at = $body.IndexOf($phrase, $at, [StringComparison]::Ordinal)) -ge 0) { $count++; $at += $phrase.Length }
    if ($count -ge 3) { return $true }
  }
  return $false
}

function Invoke-CareerScan {
  param([string]$Generation, [string]$Cv, [string]$Preferences, [string]$Region = 'all')
  $sources = @('careem', 'agoda', 'stripe', 'cloudflare', 'airbnb', 'himalayas', 'remotive', 'remoteok', 'jobicy', 'workingnomads',
    'linkedin-alerts', 'jobicydata', 'affirm', 'brex', 'mixpanel', 'pagerduty', 'newrelic', 'jfrog', 'payoneer', 'thunes', 'reddit', 'pinterest', 'lever-palantir', 'lever-gohighlevel', 'lever-crypto', 'lever-nium', 'lever-mindtickle', 'lever-jumpcloud', 'ashby-notion', 'ashby-ramp', 'ashby-openai', 'ashby-vanta', 'ashby-snowflake', 'ashby-supabase', 'ashby-cohere', 'ashby-airwallex', 'ashby-clickhouse', 'ashby-lovable', 'ashby-hex', 'ashby-sentry', 'ashby-astronomer', 'ashby-modal', 'ashby-replit', 'ashby-temporal', 'ashby-1password', 'ashby-linear', 'ashby-sierra', 'gitlab', 'databricks', 'datadog', 'elastic', 'mongodb', 'canonical', 'okta', 'fivetran', 'sigmacomputing', 'xendit', 'wise', 'figma', 'coinbase', 'binance', 'okx', 'twilio')
  $maxAgeDays = 14
  $matchThreshold = 0.42
  $nearThreshold = 0.34
  $nearLimit = 12
  $preferencePhrases = Get-CareerPreferencePhrases $Preferences
  $sources += @($preferencePhrases | Select-Object -First 5 | ForEach-Object { "himalayas-q:$_"; "workday-q:$_" })
  try {
    $cleanCv = [regex]::Replace($Cv, '(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b|\b(?:https?://|www\.)\S+|\b(?:linkedin\.com|github\.com)/\S*', ' ')
    $cvChunks = Get-CareerTextChunks $cleanCv
    $queries = @($cvChunks | ForEach-Object { "task: search result | query: Find a job for this candidate: $_" })
    if (-not $queries.Count) { throw 'Add CV experience before starting a scan.' }
    $cvVectors = Get-CareerVectors $queries $Generation
    $preferenceVectors = @()
    if ($Preferences.Trim()) {
      $preferenceChunks = Get-CareerTextChunks $Preferences
      $preferenceQueries = @($preferenceChunks | ForEach-Object { "task: search result | query: Find a job matching these preferences: $_" })
      if ($preferenceQueries.Count) { $preferenceVectors = Get-CareerVectors $preferenceQueries $Generation }
    }
    $priorityTerms = Get-CareerPriorityTerms "$cleanCv $Preferences"
    $screenCache = @{}
    $sinceSave = 0
    while (Test-CareerGeneration $Generation) {
      $found = @{}; $warnings = New-Object System.Collections.ArrayList; $seen = @{}; $successes = 0
      $nextCache = @{}; $candidates = New-Object System.Collections.ArrayList; $usedVectors = @{}; $near = @{}
      Set-CareerScanState $Generation @{ Status = 'scanning'; Message = 'Checking job sources in parallel.'; Error = ''; Warnings = @() }
      $sourceResults = @(Get-CareerSourceResults $sources)
      if (-not (Test-CareerGeneration $Generation)) { return }
      foreach ($result in $sourceResults) {
        $source = [string]$result.Source
        if ($result.Failed) { [void]$warnings.Add($source); continue }
        $successes++
        foreach ($job in @($result.Jobs)) {
          if (-not (Test-CareerGeneration $Generation)) { return }
          if (-not $job.url) { continue }
          $regions = Get-CareerJobRegions $job
          if (-not $regions.Count -or ($job.expiry -gt 0 -and $job.expiry -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) { continue }
          if ($Region -ne 'all' -and $regions -notcontains $Region) { continue }
          if (-not (Test-CareerJobFresh $job $maxAgeDays)) { continue }
          $key = "$source`n$($job.url)"
          $fingerprint = Get-CareerJobFingerprint $job
          $cached = $screenCache[$key]
          $reusable = $null -ne $cached -and $cached.Fingerprint -ceq $fingerprint
          [void]$candidates.Add([pscustomobject]@{
            Job = $job; Source = $source; Regions = $regions; Key = $key; Fingerprint = $fingerprint
            Cached = $reusable; Priority = Get-CareerJobPriority $job $priorityTerms
          })
        }
      }
      if (-not $successes) { throw 'All job sources failed. Try again later.' }
      foreach ($key in $screenCache.Keys) {
        if ($warnings.Contains($screenCache[$key].Source)) { $nextCache[$key] = $screenCache[$key] }
      }
      foreach ($old in @($script:CareerState.Results)) {
        if ($old.url -and -not $old.nearMiss -and $warnings.Contains($old.sourceKey) -and (-not $old.expiry -or $old.expiry -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) {
          $found[[string]$old.url] = $old
        }
      }
      Set-CareerScanState $Generation @{ Message = 'Screening jobs in the background.'; Warnings = @($warnings.ToArray()); Results = @(Get-CareerResultList $found $near) }
      $ordered = @($candidates | Sort-Object @{ Expression = 'Cached'; Descending = $true }, @{ Expression = 'Priority'; Descending = $true })
      foreach ($candidate in $ordered) {
        if (-not (Test-CareerGeneration $Generation)) { return }
        $job = $candidate.Job
        if ($seen.ContainsKey([string]$job.url)) { continue }
        if ($candidate.Cached) {
          $cached = $screenCache[$candidate.Key]
          $cvScore = $cached.CvScore; $score = $cached.Score
          foreach ($vectorKey in (Get-CareerSegmentKeys (Get-CareerJobSegments $job))) { $usedVectors[$vectorKey] = $true }
        } else {
          $texts = Get-CareerJobSegments $job
          $documents = Get-CareerDocumentVectors $texts $Generation $usedVectors
          $cvScore = Get-CareerSimilarity $cvVectors $documents
          $prefScore = if ($preferenceVectors.Count) { Get-CareerSimilarity $preferenceVectors $documents } else { $cvScore }
          $score = 0.85 * $cvScore + 0.15 * $prefScore
          if (++$sinceSave -ge 25) { Save-CareerEmbeddingCache $null; $sinceSave = 0 }
        }
        $nextCache[$candidate.Key] = @{ Fingerprint = $candidate.Fingerprint; CvScore = $cvScore; Score = $score; Source = $candidate.Source }
        $onTopic = $true
        if ($preferencePhrases.Count) {
          $titleHit = Test-CareerPreferenceInTitle $job $preferencePhrases
          $onTopic = $titleHit -or $job.source -eq 'LinkedIn alert' -or (Test-CareerPreferenceInBody $job $preferencePhrases)
          if ($titleHit) { $cvScore += 0.08; $score += 0.08 }
        }
        $isMatch = $onTopic -and $score -ge $matchThreshold -and $cvScore -ge $matchThreshold
        if (-not $isMatch) {
          if ($score -lt $nearThreshold) { continue }
          $near[[string]$job.url] = New-CareerResult $job $candidate $score $true
          if ($near.Count -gt $nearLimit) {
            $worst = @($near.GetEnumerator() | Sort-Object { $_.Value.aiScore } | Select-Object -First 1)[0].Key
            $near.Remove($worst)
          }
          Set-CareerScanState $Generation @{ Results = @(Get-CareerResultList $found $near) }
          continue
        }
        $seen[[string]$job.url] = $true
        $found[[string]$job.url] = New-CareerResult $job $candidate $score $false
        Set-CareerScanState $Generation @{ Results = @(Get-CareerResultList $found $near) }
      }
      $screenCache = $nextCache
      Save-CareerEmbeddingCache $(if ($warnings.Count -or $Region -ne 'all') { $null } else { $usedVectors })
      Set-CareerScanState $Generation @{ Status = 'waiting'; Message = 'Background scan finished. The next scan starts in one hour.'; Warnings = @($warnings.ToArray()); Results = @(Get-CareerResultList $found $near) }
      for ($i = 0; $i -lt 720; $i++) {
        if (-not (Test-CareerGeneration $Generation)) { return }
        Start-Sleep -Seconds 5
      }
    }
  } catch {
    if (Test-CareerGeneration $Generation) {
      Set-CareerScanState $Generation @{ Status = 'failed'; Message = ''; Error = $_.Exception.Message }
    }
  }
}

function Start-CareerScan {
  param([string]$Cv, [string]$Preferences, [string]$Region = 'all')
  if ($Region -notin @('all', 'worldwide', 'jordan', 'sea')) { throw 'Unknown job region.' }
  if ($Cv.Length -gt 50000 -or $Preferences.Length -gt 1000) { throw 'CV or preferences exceed the size limit.' }
  [Threading.Monitor]::Enter($script:CareerState.Lock)
  try {
    if (-not $Cv.Trim()) {
      $script:CareerState.Generation = ''; $script:CareerState.Cv = ''; $script:CareerState.Preferences = ''
      $script:CareerState.Status = 'idle'; $script:CareerState.Results = @(); $script:CareerState.Error = ''; $script:CareerState.Warnings = @()
      return ''
    }
    if ($script:CareerState.Cv -ceq $Cv -and $script:CareerState.Preferences -ceq $Preferences -and $script:CareerState.Region -ceq $Region -and $script:CareerState.Status -in @('scanning', 'waiting')) {
      return $script:CareerState.Generation
    }
    $generation = [guid]::NewGuid().ToString('N')
    $script:CareerState.Generation = $generation; $script:CareerState.Cv = $Cv; $script:CareerState.Preferences = $Preferences; $script:CareerState.Region = $Region
    $script:CareerState.Status = 'scanning'; $script:CareerState.Message = 'Starting background job search.'
    $script:CareerState.Error = ''; $script:CareerState.Warnings = @(); $script:CareerState.Results = @(); $script:CareerState.Postings = [hashtable]::Synchronized(@{})
    $shell = $null
    try {
      $shell = [powershell]::Create()
      $shell.RunspacePool = $script:CareerState.Pool
      [void]$shell.AddScript('param($id, $cv, $prefs, $region) Invoke-CareerScan $id $cv $prefs $region').AddArgument($generation).AddArgument($Cv).AddArgument($Preferences).AddArgument($Region)
      $handle = $shell.BeginInvoke()
      [void]$script:CareerState.Workers.Add(@{ Shell = $shell; Handle = $handle; Generation = $generation })
    } catch {
      if ($shell) { $shell.Dispose() }
      $script:CareerState.Status = 'failed'; $script:CareerState.Error = 'Could not start the background search.'
      throw $script:CareerState.Error
    }
    return $generation
  } finally { [Threading.Monitor]::Exit($script:CareerState.Lock) }
}

function Remove-FinishedCareerWorkers {
  [Threading.Monitor]::Enter($script:CareerState.Lock)
  try {
    for ($i = $script:CareerState.Workers.Count - 1; $i -ge 0; $i--) {
      $worker = $script:CareerState.Workers[$i]
      if (-not $worker.Handle.IsCompleted) { continue }
      try { $worker.Shell.EndInvoke($worker.Handle) | Out-Null }
      catch {
        if ($script:CareerState.Generation -ceq $worker.Generation) {
          $script:CareerState.Status = 'failed'; $script:CareerState.Message = ''
          $script:CareerState.Error = 'The background search stopped unexpectedly.'
        }
      } finally { $worker.Shell.Dispose(); $script:CareerState.Workers.RemoveAt($i) }
    }
  } finally { [Threading.Monitor]::Exit($script:CareerState.Lock) }
}

function Get-CareerScanStatus {
  param([string]$Generation)
  [Threading.Monitor]::Enter($script:CareerState.Lock)
  try {
    if (-not $Generation -or $script:CareerState.Generation -cne $Generation) { throw 'This career profile was replaced. Start the scan again.' }
    return @{
      status = $script:CareerState.Status; message = $script:CareerState.Message; error = $script:CareerState.Error
      warnings = @($script:CareerState.Warnings); jobs = @($script:CareerState.Results)
    }
  } finally { [Threading.Monitor]::Exit($script:CareerState.Lock) }
}

function Get-CareerPostingKeywords {
  param([string]$Title, [string]$Text, [int]$Limit = 30)
  $stop = @{}
  foreach ($w in ('a an and are as at be been being by can could do does for from has have having if in into is it its of on or our out over per so such than that the their them then there these they this those through to up us we were what when where which while who will with within without would you your about across after all also any around both each etc other more most new not only own same some should very well work working role roles team teams job company candidate candidates experience years year strong ability skills skill knowledge required requirements preferred plus including include includes must need needs able looking join make help use using used based high good great excellent responsible responsibilities opportunity benefits apply application position full time part day days one two three many like get ensure related relevant across both within across including etc'.Split(' '))) { $stop[$w] = $true }
  $source = ("$Title $Text").ToLowerInvariant()
  $tokens = @([regex]::Matches($source, '[a-z0-9][a-z0-9+#./\-]*') | ForEach-Object { $_.Value.TrimEnd('.', '/', '-') } | Where-Object { $_.Length -ge 2 })
  $counts = @{}
  $titleLower = $Title.ToLowerInvariant()
  for ($i = 0; $i -lt $tokens.Count; $i++) {
    $a = $tokens[$i]
    if (-not $stop.ContainsKey($a) -and $a -notmatch '^\d+$') { $counts[$a] = 1 + [int]$counts[$a] }
    if ($i + 1 -lt $tokens.Count) {
      $b = $tokens[$i + 1]
      if (-not $stop.ContainsKey($a) -and -not $stop.ContainsKey($b) -and $a -notmatch '^\d+$' -and $b -notmatch '^\d+$') { $counts["$a $b"] = 1 + [int]$counts["$a $b"] }
    }
  }
  $known = '(?i)\b(power bi|microsoft fabric|fabric|dax|power query|sql|python|azure|synapse|databricks|snowflake|tableau|etl|elt|data model(?:l)?ing|data warehouse|lakehouse|spark|pyspark|dbt|airflow|excel|vba|power apps|power automate|sharepoint|ssas|ssis|ssrs|kpi|dashboards?|stakeholders?|agile|scrum|machine learning|llm|ai|git|ci/cd|api|rest|javascript|typescript|react|node\.?js|aws|gcp|kubernetes|docker|terraform|oracle|sap|erp|crm|salesforce)\b'
  $knownHits = @{}
  foreach ($m in [regex]::Matches($source, $known)) { $knownHits[$m.Value.ToLowerInvariant()] = 1 + [int]$knownHits[$m.Value.ToLowerInvariant()] }
  $scored = New-Object System.Collections.ArrayList
  foreach ($term in @($counts.Keys)) {
    $count = [int]$counts[$term]
    $inTitle = $titleLower.Contains($term)
    $isKnown = $knownHits.ContainsKey($term)
    $technical = $term -match '[0-9+#]' -and $term.Length -le 12
    if ($count -ge 2 -or $inTitle -or $isKnown -or $technical) {
      $score = $count + $(if ($inTitle) { 4 } else { 0 }) + $(if ($isKnown) { 3 } else { 0 }) + $(if ($term.Contains(' ')) { 1.5 } else { 0 })
      [void]$scored.Add([pscustomobject]@{ Term = $term; Score = $score; Count = $count })
    }
  }
  $ordered = @($scored | Sort-Object @{ Expression = 'Score'; Descending = $true }, Term)
  $picked = New-Object System.Collections.ArrayList
  foreach ($item in $ordered) {
    if ($picked.Count -ge $Limit) { break }
    $covered = $false
    foreach ($other in $picked) {
      if ($other.Term.Contains(' ') -and -not $item.Term.Contains(' ') -and $other.Term.Split(' ') -contains $item.Term -and $other.Count -ge $item.Count) { $covered = $true; break }
    }
    if (-not $covered) { [void]$picked.Add($item) }
  }
  return @($picked | ForEach-Object { $_.Term })
}

function Test-CareerTermInText {
  param([string]$Term, [string]$Text)
  return [regex]::IsMatch($Text.ToLowerInvariant(), '(?<![a-z0-9])' + [regex]::Escape($Term.ToLowerInvariant()) + '(?![a-z0-9])')
}

function Invoke-OllamaJson {
  param([string]$Path, $Body = $null, [int]$TimeoutSeconds = 30)
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.UseProxy = $false
  $handler.AllowAutoRedirect = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
  $content = $null
  try {
    try {
      if ($null -eq $Body) { $response = $client.GetAsync("http://127.0.0.1:11434$Path").GetAwaiter().GetResult() }
      else {
        $content = New-Object System.Net.Http.StringContent((ConvertTo-Json -InputObject $Body -Depth 6 -Compress), [Text.Encoding]::UTF8, 'application/json')
        $response = $client.PostAsync("http://127.0.0.1:11434$Path", $content).GetAwaiter().GetResult()
      }
    } catch { throw 'Local AI is unavailable. Start Ollama.' }
    try {
      if (-not $response.IsSuccessStatusCode) { throw 'Local AI could not process the request.' }
      return ($response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop)
    } finally { $response.Dispose() }
  } finally { if ($content) { $content.Dispose() }; $client.Dispose(); $handler.Dispose() }
}

function Get-CareerChatModels {
  try { $tags = Invoke-OllamaJson '/api/tags' } catch { return @() }
  return @($tags.models | ForEach-Object { [string]$_.name } | Where-Object { $_ -and $_ -notmatch 'embed' })
}

function Invoke-CareerChat {
  param([string]$Model, [string]$System, [string]$User)
  $reply = Invoke-OllamaJson '/api/chat' @{ model = $Model; stream = $false; keep_alive = '5m'; options = @{ temperature = 0.2; num_ctx = 8192 }; messages = @(@{ role = 'system'; content = $System }, @{ role = 'user'; content = $User }) } 900
  $text = [regex]::Replace(([string]$reply.message.content), '(?s)<think>.*?</think>', '').Trim()
  if (-not $text) { throw 'The local model returned nothing.' }
  return $text
}

function Invoke-CareerTailor {
  param([string]$Url, [string]$Mode, [string[]]$Confirmed, [string]$Model, [string]$Kind = '', [string]$Question = '')
  $cv = [string]$script:CareerState.Cv
  if (-not $cv.Trim()) { throw 'Save your CV first.' }
  $posting = $script:CareerState.Postings[$Url]
  if (-not $posting) { throw 'No posting text is available for this role, so the CV cannot be matched to it.' }
  $keywords = @(Get-CareerPostingKeywords $posting.title $posting.description)
  $present = @($keywords | Where-Object { Test-CareerTermInText $_ $cv })
  $missing = @($keywords | Where-Object { $present -notcontains $_ })
  $models = @(Get-CareerChatModels)
  $result = @{ keywords = $keywords; present = $present; missing = $missing; models = $models; title = $posting.title; company = $posting.company; description = $posting.description }
  if ($Mode -ne 'rewrite' -and $Mode -ne 'draft') { return $result }
  if (-not $models.Count) { throw 'No local chat model is installed. Run: ollama pull qwen2.5:7b-instruct (or another instruct model), then try again.' }
  if (-not $Model) { $Model = $models[0] }
  if ($models -notcontains $Model) { throw 'That local model is not installed.' }
  $allowed = @($Confirmed | Where-Object { $missing -contains $_ })
  $allowedText = if ($allowed.Count) { ($allowed -join ', ') } else { '(none)' }
  $facts = "Use ONLY facts already in the CV. Never invent employers, titles, dates, degrees, certifications, tools, skills or numbers. You may mention these missing skills only because the candidate confirmed them: $allowedText. Do not claim any other skill that is missing from the CV. Where the answer needs information the CV does not contain (salary, notice period, visa status, personal details), write [fill in] instead of guessing."
  $jobText = $posting.description
  if ($jobText.Length -gt 6000) { $jobText = $jobText.Substring(0, 6000) }
  $jobBlock = "JOB POSTING`nTitle: $($posting.title)`nCompany: $($posting.company)`nKeywords to match where truthful: $($present -join ', ')`n$jobText`n`nCV`n$cv"
  if ($Mode -eq 'rewrite') {
    $system = "You tailor a CV to a job posting. $facts Reword and reorder existing experience and use the posting's exact terminology where the CV already shows the same skill. Keep every employer, job title and date unchanged. Keep a plain-text CV with the same sections. Output only the complete CV text, with no commentary."
    $user = $jobBlock
  } else {
    switch ($Kind) {
      'cover' { $system = "You write a concise cover note (180 to 260 words, first person, no placeholders other than [fill in]) for a job application. $facts Output only the note."; $user = $jobBlock }
      'answers' { $system = "You draft short answers (2 to 4 sentences each) to common application questions: 1) Why are you interested in this role? 2) What relevant experience do you have? 3) What is your strongest relevant skill? 4) What is your expected salary? 5) What is your notice period or availability? $facts Number the answers. Output only the answers."; $user = $jobBlock }
      'interview' { $system = "You prepare the candidate for an interview. List 8 likely interview questions for this role. Under each, give 2 or 3 talking points drawn only from the CV. If the CV has no relevant experience for a question, write 'Gap: be honest and show how you would learn it'. $facts Output only the list."; $user = $jobBlock }
      'custom' {
        if (-not $Question.Trim() -or $Question.Length -gt 600) { throw 'Enter a question of up to 600 characters.' }
        $system = "You answer one application question for the candidate in first person, in 3 to 6 sentences. $facts Output only the answer."
        $user = "$jobBlock`n`nQUESTION`n$Question"
      }
      default { throw 'Unknown draft type.' }
    }
  }
  $text = Invoke-CareerChat $Model $system $user
  $warnings = New-Object System.Collections.ArrayList
  $newNumbers = @([regex]::Matches($text, '\d[\d,.%]*') | ForEach-Object { $_.Value.TrimEnd('.', ',') } | Where-Object { -not $cv.Contains($_) } | Select-Object -Unique)
  if ($newNumbers.Count -and $Kind -ne 'interview') { [void]$warnings.Add("Numbers not in your original CV: $($newNumbers -join ', '). Remove them unless true.") }
  $added = @($missing | Where-Object { Test-CareerTermInText $_ $text })
  $unconfirmed = @($added | Where-Object { $allowed -notcontains $_ })
  if ($unconfirmed.Count) { [void]$warnings.Add("Keywords added that you did not confirm: $($unconfirmed -join ', '). Check they are true or remove them.") }
  if ($Mode -eq 'rewrite') { $result.tailored = $text } else { $result.text = $text }
  $result.added = $added; $result.warnings = @($warnings.ToArray()); $result.model = $Model
  return $result
}
function Write-JsonResponse {
  param($Context, [int]$StatusCode, $Value)
  $json = ConvertTo-Json -InputObject $Value -Depth 10 -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($json)
  $Context.Response.StatusCode = $StatusCode
  $Context.Response.ContentType = 'application/json; charset=utf-8'
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.Headers['Cache-Control'] = 'no-store'
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Write-TextResponse {
  param($Context, [int]$StatusCode, [string]$ContentType, [string]$Text)
  $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
  $Context.Response.StatusCode = $StatusCode
  $Context.Response.ContentType = $ContentType
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-RouteError {
  param($Context, [string]$Message)
  $code = Get-HttpStatusForError $Message
  if ($Message -eq 'not_connected') {
    $Message = 'Connect this mailbox in Settings first.'
  } elseif ($Message -eq 'reauthorization_required') {
    $Message = 'The mailbox authorization expired. Reconnect it in Settings.'
  }
  Write-JsonResponse $Context $code @{ error = $Message }
}

function Get-StaticFile {
  param($Context, [string]$Path)
  $files = @{
    '/' = @{ File = 'index.html'; Type = 'text/html; charset=utf-8' }
    '/index.html' = @{ File = 'index.html'; Type = 'text/html; charset=utf-8' }
    '/styles.css' = @{ File = 'styles.css'; Type = 'text/css; charset=utf-8' }
    '/app.js' = @{ File = 'app.js'; Type = 'text/javascript; charset=utf-8' }
    '/pdfjs/pdf.mjs' = @{ File = 'node_modules\pdfjs-dist\build\pdf.mjs'; Type = 'text/javascript; charset=utf-8' }
    '/pdfjs/pdf.worker.mjs' = @{ File = 'node_modules\pdfjs-dist\build\pdf.worker.mjs'; Type = 'text/javascript; charset=utf-8' }
  }
  if ($Path -match '^/js/([a-z0-9-]+)\.js$') {
    $files[$Path] = @{ File = "js\$($Matches[1]).js"; Type = 'text/javascript; charset=utf-8' }
  }
  if ($Path -cmatch '^/pdfjs/(cmaps|standard_fonts|wasm)/([A-Za-z0-9_-]+)\.(bcmap|pfb|ttf|wasm|js)$') {
    $folder = $Matches[1]; $name = $Matches[2]; $extension = $Matches[3]
    if (($folder -eq 'cmaps' -and $extension -eq 'bcmap') -or
        ($folder -eq 'standard_fonts' -and $extension -in @('pfb', 'ttf')) -or
        ($folder -eq 'wasm' -and $extension -in @('wasm', 'js'))) {
      $type = if ($extension -eq 'wasm') { 'application/wasm' } elseif ($extension -eq 'js') { 'text/javascript; charset=utf-8' } else { 'application/octet-stream' }
      $files[$Path] = @{ File = "node_modules\pdfjs-dist\$folder\$name.$extension"; Type = $type }
    }
  }
  if (-not $files.ContainsKey($Path) -or -not (Test-Path -LiteralPath (Join-Path $script:Root $files[$Path].File))) {
    Write-TextResponse $Context 404 'text/plain; charset=utf-8' 'Not found'
    return
  }
  $filePath = Join-Path $script:Root $files[$Path].File
  $bytes = [IO.File]::ReadAllBytes($filePath)
  $Context.Response.StatusCode = 200
  $Context.Response.ContentType = $files[$Path].Type
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.Headers['Cache-Control'] = 'no-store'
  $Context.Response.Headers['X-Content-Type-Options'] = 'nosniff'
  $Context.Response.Headers['Referrer-Policy'] = 'no-referrer'
  $Context.Response.Headers['Content-Security-Policy'] = "default-src 'self'; connect-src 'self'; img-src 'self' data: https:; style-src 'self'; script-src 'self'; base-uri 'self'; frame-ancestors 'none'"
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Invoke-Request {
  param($Context)
  $request = $Context.Request
  $response = $Context.Response
  $isLocalAppRequest = $request.Url.Host -eq 'localhost' -and $request.Url.Port -eq $script:Port
  $isGoogleCallbackRequest = $request.Url.Host -eq '127.0.0.1' -and $request.Url.Port -eq $script:GoogleCallbackPort
  if (-not ($isLocalAppRequest -or $isGoogleCallbackRequest)) {
    Write-TextResponse $Context 403 'text/plain; charset=utf-8' 'Local access only'
    return
  }
  $path = $request.Url.AbsolutePath
  if ($isGoogleCallbackRequest -and -not ($path -eq '/' -and ($request.QueryString['code'] -or $request.QueryString['error']))) {
    Write-TextResponse $Context 404 'text/plain; charset=utf-8' 'Not found'
    return
  }
  if ($path -in @('/api/hasdata/settings', '/api/hasdata/scan')) {
    Write-JsonResponse $Context 410 @{ error = 'HasData is disabled.' }
    return
  }
  if ($path -eq '/api/career-tailor') {
    if ($request.HttpMethod -ne 'POST' -or $request.Headers['Origin'] -ne $script:BaseUrl -or $request.ContentType -notlike 'application/json*') {
      Write-JsonResponse $Context 403 @{ error = 'CV tailoring requests must come from this local app.' }
      return
    }
    try {
      if ($request.ContentLength64 -lt 0 -or $request.ContentLength64 -gt 20000) { throw 'Request is too large.' }
      $reader = New-Object IO.StreamReader($request.InputStream, $request.ContentEncoding)
      try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
      try { $data = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Request was not valid JSON.' }
      if ($data.url -isnot [string] -or $data.url.Length -gt 2000) { throw 'Invalid role.' }
      $mode = if ($data.mode -in @('rewrite', 'draft')) { [string]$data.mode } else { 'gaps' }
      $confirmed = @($data.confirmed | Where-Object { $_ -is [string] -and $_.Length -le 80 } | Select-Object -First 40)
      Write-JsonResponse $Context 200 (Invoke-CareerTailor $data.url $mode $confirmed ([string]$data.model) ([string]$data.kind) ([string]$data.question))
    } catch { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
    return
  }
  if ($path -in @('/api/career-scan', '/api/career-scan/status')) {
    if ($request.HttpMethod -ne 'POST' -or $request.Headers['Origin'] -ne $script:BaseUrl -or $request.ContentType -notlike 'application/json*') {
      Write-JsonResponse $Context 403 @{ error = 'Career scan requests must come from this local app.' }
      return
    }
    try {
      if ($request.ContentLength64 -lt 0 -or $request.ContentLength64 -gt 300000) { throw 'Career scan request is too large.' }
      $reader = New-Object IO.StreamReader($request.InputStream, $request.ContentEncoding)
      try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
      try { $data = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Career scan request was not valid JSON.' }
      if ($path -eq '/api/career-scan') {
        if ($data.cv -isnot [string] -or $data.preferences -isnot [string]) { throw 'Send CV and preferences as text.' }
        $region = if ($data.region -is [string] -and $data.region) { $data.region } else { 'all' }
        Write-JsonResponse $Context 200 @{ scanId = (Start-CareerScan $data.cv $data.preferences $region) }
      } else {
        if ($data.scanId -isnot [string] -or $data.scanId -notmatch '^[a-f0-9]{32}$') { throw 'Invalid career scan ID.' }
        Write-JsonResponse $Context 200 (Get-CareerScanStatus $data.scanId)
      }
    } catch { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
    return
  }
  if ($request.HttpMethod -eq 'POST' -and $path -in @('/api/perigon/settings', '/api/perigon/scan', '/api/perigon/context')) {
    if ($request.Headers['Origin'] -ne $script:BaseUrl -or $request.ContentType -notlike 'application/json*') {
      Write-JsonResponse $Context 403 @{ error = 'Instagram requests must come from this local app.' }
      return
    }
    try {
      if ($path -eq '/api/perigon/settings') {
        Set-PerigonSettings $Context
        Write-JsonResponse $Context 200 @{ ok = $true }
      } elseif ($path -eq '/api/perigon/context') {
        if ($request.ContentLength64 -gt 4096 -or $request.ContentLength64 -lt 0) { throw 'Instagram request is too large.' }
        $reader = New-Object IO.StreamReader($request.InputStream, $request.ContentEncoding)
        try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
        if ($body.Length -gt 4096) { throw 'Instagram request is too large.' }
        try { $data = $body | ConvertFrom-Json -ErrorAction Stop } catch { throw 'Instagram request was not valid JSON.' }
        Write-JsonResponse $Context 200 (Get-PerigonEntryContext ([string]$data.url))
      } else {
        Write-JsonResponse $Context 200 (Get-PerigonLeads)
      }
    } catch { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
    return
  }
  if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/config') {
    if ($request.Headers['Origin'] -ne $script:BaseUrl) {
      Write-JsonResponse $Context 403 @{ error = 'Settings can only be saved from this local app.' }
      return
    }
    try {
      Set-ClientIds $Context
      Write-JsonResponse $Context 200 @{ ok = $true }
    } catch {
      Write-JsonResponse $Context 400 @{ error = $_.Exception.Message }
    }
    return
  }
  if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/google-credentials') {
    if ($request.Headers['Origin'] -ne $script:BaseUrl) {
      Write-JsonResponse $Context 403 @{ error = 'Google credentials can only be saved from this local app.' }
      return
    }
    try {
      Set-GoogleCredentials $Context
      Write-JsonResponse $Context 200 @{ ok = $true }
    } catch {
      Write-JsonResponse $Context 400 @{ error = $_.Exception.Message }
    }
    return
  }
  if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/disconnect') {
    if ($request.Headers['Origin'] -ne $script:BaseUrl) {
      Write-JsonResponse $Context 403 @{ error = 'Mailboxes can only be disconnected from this local app.' }
      return
    }
    $provider = [string]$request.QueryString['provider']
    if ($provider -notin @('google', 'google2', 'microsoft')) {
      Write-JsonResponse $Context 400 @{ error = 'Choose Gmail or Outlook to disconnect.' }
      return
    }
    $hadToken = $script:TokenStore.ContainsKey($provider)
    if ($hadToken) {
      $token = $script:TokenStore[$provider]
      $script:TokenStore.Remove($provider) | Out-Null
      try {
        Save-TokenStore
      } catch {
        $script:TokenStore[$provider] = $token
        throw
      }
    }
    Write-JsonResponse $Context 200 @{ ok = $true; provider = $provider }
    return
  }
  if ($request.HttpMethod -ne 'GET') {
    Write-TextResponse $Context 405 'text/plain; charset=utf-8' 'Method not allowed'
    return
  }
  if ($path -eq '/' -and ($request.QueryString['code'] -or $request.QueryString['error'])) {
    try {
      Complete-ProviderAuthorization $Context | Out-Null
      $response.Redirect("$($script:BaseUrl)/?connected=1")
    } catch {
      $safeMessage = [Net.WebUtility]::HtmlEncode($_.Exception.Message)
      Write-TextResponse $Context 400 'text/html; charset=utf-8' "<!doctype html><meta charset=utf-8><title>Sign-in problem</title><p>Sign-in could not be completed: $safeMessage</p><p><a href='$($script:BaseUrl)/'>Return to Daybook</a></p>"
    }
    return
  }
  if ($path -eq '/api/auth/google') {
    try { Start-ProviderAuthorization $Context 'google' } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/auth/google2') {
    try { Start-ProviderAuthorization $Context 'google2' } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/auth/microsoft') {
    try { Start-ProviderAuthorization $Context 'microsoft' } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/status') {
    Write-JsonResponse $Context 200 @{
      googleConnected = $script:TokenStore.ContainsKey('google')
      google2Connected = $script:TokenStore.ContainsKey('google2')
      googleEmail = if ($script:TokenStore.ContainsKey('google')) { [string]$script:TokenStore['google'].email } else { '' }
      google2Email = if ($script:TokenStore.ContainsKey('google2')) { [string]$script:TokenStore['google2'].email } else { '' }
      microsoftConnected = $script:TokenStore.ContainsKey('microsoft')
      googleConfigured = -not [string]::IsNullOrWhiteSpace($script:ClientIds.google)
      googleClientSecretConfigured = -not [string]::IsNullOrWhiteSpace($script:ClientIds.googleSecret)
      microsoftConfigured = -not [string]::IsNullOrWhiteSpace($script:ClientIds.microsoft)
      googleClientIdSuffix = Get-LastFourDigits $script:ClientIds.google
      microsoftClientIdSuffix = Get-LastFourDigits $script:ClientIds.microsoft
      localOnly = $true
    }
    return
  }
  if ($path -eq '/api/perigon/settings') {
    try { Write-JsonResponse $Context 200 (Get-PerigonSettings) } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/messages') {
    $provider = $request.QueryString['provider']
    if ($provider -notin @('google', 'google2', 'microsoft')) {
      Write-JsonResponse $Context 400 @{ error = 'Choose Gmail or Outlook.' }
      return
    }
    try {
      $limit = 10
      $limitText = [string]$request.QueryString['limit']
      if ($limitText -and -not [int]::TryParse($limitText, [ref]$limit)) { $limit = 10 }
      $messages = Get-MailMessages $provider $limit
      $unreadIds = $null
      $unreadCountError = $null
      try {
        $unreadIds = @(Get-UnreadMessageIds $provider)
      } catch {
        Write-Warning "Could not retrieve $provider unread count: $($_.Exception.Message)"
        $unreadCountError = 'Unread count unavailable. Refresh to try again.'
      }
      Write-JsonResponse $Context 200 @{ messages = @($messages); unreadIds = $unreadIds; unreadCountError = $unreadCountError; provider = $provider; limit = [math]::Min([math]::Max($limit, 1), 30) }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/briefing') {
    $topic = $request.QueryString['topic']
    try {
      $feed = [string]$request.QueryString['feed']
      if ($feed) {
        $articles = @(Get-NewsFeed -Feed $feed -Force:($request.QueryString['refresh'] -eq '1'))
        Write-JsonResponse $Context 200 @{ articles = $articles; feed = $feed }
        return
      }
      $articles = Get-Briefing $topic
      $source = 'France 24'
      if ($topic -eq 'jordan') { $source = 'Jordan News' }
      Write-JsonResponse $Context 200 @{ articles = @($articles); topic = $topic; source = $source }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/events') {
    try {
      $result = Get-JordanEvents -Force ($request.QueryString['refresh'] -eq '1') -Source ([string]$request.QueryString['source'])
      Write-JsonResponse $Context 200 @{ events = @($result.events); unavailable = @($result.unavailable) }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/weather') {
    try {
      $latText = [string]$request.QueryString['lat']
      $lonText = [string]$request.QueryString['lon']
      if ($latText -or $lonText) {
        $lat = ConvertTo-Coordinate $latText -90 90
        $lon = ConvertTo-Coordinate $lonText -180 180
        if ($null -eq $lat -or $null -eq $lon) {
          Write-JsonResponse $Context 400 @{ error = 'Latitude or longitude is not valid.' }
          return
        }
        $weather = Get-Weather $lat $lon
      } else {
        $weather = Get-Weather
      }
      Write-JsonResponse $Context 200 @{ weather = $weather; source = 'Open-Meteo' }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/geocode') {
    try {
      Write-JsonResponse $Context 200 @{ results = @(Search-Locations ([string]$request.QueryString['q'])); source = 'Open-Meteo' }
    } catch {
      if ($_.Exception.Message -like 'Enter between*') { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
      else { Send-RouteError $Context $_.Exception.Message }
    }
    return
  }
  if ($path -eq '/api/jobs') {
    try {
      Write-JsonResponse $Context 200 @{ jobs = @(Search-Jobs ([string]$request.QueryString['source'])) }
    } catch {
      if ($_.Exception.Message -eq 'Unknown job source.') { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
      else { Send-RouteError $Context $_.Exception.Message }
    }
    return
  }
  Get-StaticFile $Context $path
}

function Process-HttpContext {
  param($Context)
  try {
    Invoke-Request $Context
  } catch {
    try {
      if ($Context.Response.OutputStream.CanWrite) {
        Send-RouteError $Context $_.Exception.Message
      }
    } catch { }
  } finally {
    try { $Context.Response.Close() } catch { }
  }
}

function Start-RequestPool {
  $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
  $names = 'Root', 'Port', 'BaseUrl', 'GoogleRedirect', 'GoogleCallbackPort', 'MicrosoftRedirect', 'TokenPath', 'ClientIdPath', 'GoogleClientSecretPath', 'HasDataPath', 'PerigonPath', 'ClientIds', 'TokenStore', 'AuthTransactions', 'BriefingCache', 'ApiCache', 'Locks', 'Http', 'CareerState'
  foreach ($name in $names) {
    $value = (Get-Variable -Scope Script -Name $name).Value
    $state.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($name, $value, '')))
  }
  $state.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry('ErrorActionPreference', 'Stop', '')))
  foreach ($function in (Get-Command -CommandType Function | Where-Object { $_.ScriptBlock.File -eq $PSCommandPath })) {
    $state.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($function.Name, $function.Definition)))
  }
  $pool = [runspacefactory]::CreateRunspacePool(1, 8, $state, $Host)
  $pool.Open()
  return $pool
}

function Start-RequestJob {
  param($Pool, $Context, [System.Collections.ArrayList]$Jobs)
  $shell = [powershell]::Create()
  $shell.RunspacePool = $Pool
  $shell.AddScript('param($Context) Add-Type -AssemblyName System.Security; Process-HttpContext $Context').AddArgument($Context) | Out-Null
  $Jobs.Add(@{ Shell = $shell; Handle = $shell.BeginInvoke() }) | Out-Null
}

function Remove-FinishedJobs {
  param([System.Collections.ArrayList]$Jobs)
  for ($i = $Jobs.Count - 1; $i -ge 0; $i--) {
    if ($Jobs[$i].Handle.IsCompleted) {
      try { $Jobs[$i].Shell.EndInvoke($Jobs[$i].Handle) | Out-Null } catch { Write-Warning "Request failed: $($_.Exception.Message)" }
      foreach ($err in $Jobs[$i].Shell.Streams.Error) { Write-Warning "Request error: $err" }
      $Jobs[$i].Shell.Dispose()
      $Jobs.RemoveAt($i)
    }
  }
}

try {
  foreach ($loader in @('Load-ClientIds', 'Load-GoogleClientSecret', 'Load-TokenStore')) {
    try { & $loader } catch {
      Write-Warning "$loader failed; continuing without saved data: $($_.Exception.Message)"
    }
  }
  Start-GoogleCallbackListener
  $script:Listener = New-Object Net.HttpListener
  $script:Listener.Prefixes.Add("$($script:BaseUrl)/")
  $script:Listener.Start()
  Write-Host "Personal is running at $($script:BaseUrl)"
  Write-Host "Google loopback callback is listening at $($script:GoogleRedirect)"
  Write-Host 'Only this Windows user can decrypt saved mailbox tokens.'
  Write-Host 'Press Ctrl+C to stop.'
  $pool = Start-RequestPool
  $careerPool = Start-RequestPool
  $careerPool.SetMaxRunspaces(1) | Out-Null
  $script:CareerState.Pool = $careerPool
  $sourcePool = Start-RequestPool
  $script:CareerState.SourcePool = $sourcePool
  $jobs = New-Object System.Collections.ArrayList
  if (-not $env:DAYBOOK_NO_BROWSER) { Start-Process $script:BaseUrl }
  $appRequest = $script:Listener.BeginGetContext($null, $null)
  $googleCallback = $script:GoogleCallbackListener.BeginGetContext($null, $null)
  while ($script:Listener.IsListening) {
    $waitHandles = [System.Threading.WaitHandle[]]@($appRequest.AsyncWaitHandle, $googleCallback.AsyncWaitHandle)
    $ready = [System.Threading.WaitHandle]::WaitAny($waitHandles, 2000)
    Remove-FinishedJobs $jobs
    Remove-FinishedCareerWorkers
    if ($ready -eq 0) {
      $context = $script:Listener.EndGetContext($appRequest)
      Start-RequestJob $pool $context $jobs
      $appRequest = $script:Listener.BeginGetContext($null, $null)
    } elseif ($ready -eq 1) {
      $context = $script:GoogleCallbackListener.EndGetContext($googleCallback)
      Start-RequestJob $pool $context $jobs
      $googleCallback = $script:GoogleCallbackListener.BeginGetContext($null, $null)
    }
  }
} finally {
  $script:CareerState.Generation = ''
  $script:CareerState.Cv = ''
  $script:CareerState.Preferences = ''
  if ($careerPool) { $careerPool.Close() }
  if ($sourcePool) { $sourcePool.Close() }
  if ($pool) { $pool.Close() }
  if ($script:Http) { $script:Http.Dispose() }
  if ($script:Listener -and $script:Listener.IsListening) {
    $script:Listener.Stop()
    $script:Listener.Close()
  }
  if ($script:GoogleCallbackListener -and $script:GoogleCallbackListener.IsListening) {
    $script:GoogleCallbackListener.Stop()
    $script:GoogleCallbackListener.Close()
  }
}
