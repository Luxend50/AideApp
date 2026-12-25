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
$script:Locks = @{ Token = New-Object object }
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
  param([string]$Query)
  $q = $Query.Trim()
  if ($q.Length -lt 2 -or $q.Length -gt 100) { throw 'Enter between 2 and 100 characters of keywords.' }
  return Get-CachedValue "jobs:$($q.ToLowerInvariant())" 60 {
    $uri = 'https://remotive.com/api/remote-jobs?limit=15&search=' + (Encode-QueryValue $q)
    $result = Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
    @($result.jobs | Where-Object { ([string]$_.url).StartsWith('https://') } | ForEach-Object {
      [pscustomobject]@{
        title = [string]$_.title
        company = [string]$_.company_name
        url = [string]$_.url
        published = [string]$_.publication_date
        location = [string]$_.candidate_required_location
        category = [string]$_.category
      }
    })
  }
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
  }
  if ($Path -match '^/js/([a-z0-9-]+)\.js$') {
    $files[$Path] = @{ File = "js\$($Matches[1]).js"; Type = 'text/javascript; charset=utf-8' }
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
      Write-JsonResponse $Context 200 @{ jobs = @(Search-Jobs ([string]$request.QueryString['q'])); source = 'Remotive' }
    } catch {
      if ($_.Exception.Message -like 'Enter between*') { Write-JsonResponse $Context 400 @{ error = $_.Exception.Message } }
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
  $names = 'Root', 'Port', 'BaseUrl', 'GoogleRedirect', 'GoogleCallbackPort', 'MicrosoftRedirect', 'TokenPath', 'ClientIdPath', 'GoogleClientSecretPath', 'HasDataPath', 'PerigonPath', 'ClientIds', 'TokenStore', 'AuthTransactions', 'BriefingCache', 'ApiCache', 'Locks', 'Http'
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
  $jobs = New-Object System.Collections.ArrayList
  if (-not $env:DAYBOOK_NO_BROWSER) { Start-Process $script:BaseUrl }
  $appRequest = $script:Listener.BeginGetContext($null, $null)
  $googleCallback = $script:GoogleCallbackListener.BeginGetContext($null, $null)
  while ($script:Listener.IsListening) {
    $waitHandles = [System.Threading.WaitHandle[]]@($appRequest.AsyncWaitHandle, $googleCallback.AsyncWaitHandle)
    $ready = [System.Threading.WaitHandle]::WaitAny($waitHandles, 2000)
    Remove-FinishedJobs $jobs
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
