param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
$script:Port = 8787
$script:BaseUrl = "http://localhost:$($script:Port)"
$script:GoogleRedirect = ''
$script:GoogleCallbackPort = 0
$script:MicrosoftRedirect = "$($script:BaseUrl)/"
$script:TokenPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\tokens.bin'
$script:ClientIdPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\client-ids.json'
$script:GoogleClientSecretPath = Join-Path $env:LOCALAPPDATA 'PersonalAide\google-client-secret.bin'
$script:ClientIds = @{
  google = [string]$env:GOOGLE_CLIENT_ID
  microsoft = [string]$env:MICROSOFT_CLIENT_ID
}
$script:GoogleClientSecret = ''
$script:TokenStore = @{}
$script:AuthTransactions = @{}
$script:BriefingCache = @{}
$script:Listener = $null
$script:GoogleCallbackListener = $null

if ($CheckOnly) { return }

Add-Type -AssemblyName System.Security
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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
  [IO.File]::WriteAllBytes($script:TokenPath, $encrypted)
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
  [IO.File]::WriteAllText($script:ClientIdPath, $json)
}

function Get-LastFourDigits {
  param([string]$Value)
  if ([string]::IsNullOrEmpty($Value)) { return '' }
  $digits = $Value -replace '\D', ''
  $start = [Math]::Max(0, $digits.Length - 4)
  return $digits.Substring($start)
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
  $script:GoogleClientSecret = [Text.Encoding]::UTF8.GetString($bytes)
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
  [IO.File]::WriteAllBytes($script:GoogleClientSecretPath, $encrypted)
  $script:GoogleClientSecret = $Secret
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
  if ($Provider -eq 'google') {
    if ([string]::IsNullOrWhiteSpace($script:ClientIds.google)) {
      throw 'Google sign-in is not configured. Enter the Google client ID and secret in Connections & settings.'
    }
    if ([string]::IsNullOrWhiteSpace($script:GoogleClientSecret)) {
      throw 'Google sign-in is not configured. Enter the Google client ID and secret in Connections & settings.'
    }
    return @{
      ClientId = $script:ClientIds.google
      ClientSecret = $script:GoogleClientSecret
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
  if ($Provider -eq 'google') {
    $parameters += 'access_type=offline'
    $parameters += 'prompt=consent'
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
  if ($provider -eq 'google') { $form.client_secret = $config.ClientSecret }
  $token = Invoke-ProviderTokenRequest $provider $config.TokenUrl $form
  if (-not $token.access_token) { throw 'The provider did not return an access token.' }
  $expiresIn = 3600
  if ($token.expires_in) { $expiresIn = [int]$token.expires_in }
  $script:TokenStore[$provider] = [pscustomobject]@{
    access_token = [string]$token.access_token
    refresh_token = [string]$token.refresh_token
    expires_at = [DateTimeOffset]::UtcNow.AddSeconds($expiresIn).ToUnixTimeSeconds()
    scope = [string]$token.scope
  }
  Save-TokenStore
  return $provider
}

function Get-AccessToken {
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
  if ($Provider -eq 'google') { $form.client_secret = $config.ClientSecret }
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

function Get-MailMessages {
  param([string]$Provider)
  $accessToken = Get-AccessToken $Provider
  $headers = @{ Authorization = "Bearer $accessToken" }
  if ($Provider -eq 'google') {
    $list = Invoke-GmailApiRequest 'https://gmail.googleapis.com/gmail/v1/users/me/messages?maxResults=10&labelIds=INBOX' $headers
    $messages = @()
    foreach ($item in $list.messages) {
      $uri = 'https://gmail.googleapis.com/gmail/v1/users/me/messages/' + (Encode-QueryValue $item.id) + '?format=metadata&metadataHeaders=From&metadataHeaders=Subject&metadataHeaders=Date'
      $detail = Invoke-GmailApiRequest $uri $headers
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
        provider = 'Gmail'
        from = $from
        subject = $subject
        preview = [string]$detail.snippet
        received = $date
        isRead = -not ($detail.labelIds -contains 'UNREAD')
        url = 'https://mail.google.com/mail/u/0/#inbox/' + [string]$detail.id
      }
    }
    return $messages
  }
  $uri = 'https://graph.microsoft.com/v1.0/me/messages?$top=10&$select=id,subject,from,receivedDateTime,bodyPreview,isRead,webLink&$orderby=receivedDateTime%20desc'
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

function Get-Briefing {
  param([string]$Topic)
  $feeds = @{
    world = @{ Url = 'https://feeds.bbci.co.uk/news/world/rss.xml'; Source = 'BBC News' }
    'middle-east' = @{ Url = 'https://feeds.bbci.co.uk/news/world/middle_east/rss.xml'; Source = 'BBC News' }
    jordan = @{ Url = 'https://www.jordannews.jo/rss'; Source = 'Jordan News' }
  }
  if (-not $feeds.ContainsKey($Topic)) { throw 'Choose a supported briefing topic.' }
  $now = [DateTime]::UtcNow
  if ($script:BriefingCache.ContainsKey($Topic) -and $script:BriefingCache[$Topic].Expires -gt $now) {
    return $script:BriefingCache[$Topic].Articles
  }
  $feedConfig = $feeds[$Topic]
  $response = Invoke-WebRequest -Method Get -Uri $feedConfig.Url -UseBasicParsing -TimeoutSec 30 -Headers @{ 'User-Agent' = 'DaybookLocal/1.0' }
  [xml]$feed = $response.Content
  $articles = @()
  foreach ($item in @($feed.SelectNodes('/rss/channel/item') | Select-Object -First 10)) {
    $titleNode = $item.SelectSingleNode('title')
    $linkNode = $item.SelectSingleNode('link')
    $dateNode = $item.SelectSingleNode('pubDate')
    $descriptionNode = $item.SelectSingleNode('description')
    if (-not $titleNode -or -not $linkNode) { continue }
    $summary = ''
    if ($descriptionNode) {
      $summary = [Net.WebUtility]::HtmlDecode([string]$descriptionNode.InnerText)
      $summary = [regex]::Replace($summary, '<[^>]*>', ' ')
      $summary = [regex]::Replace($summary, '\s+', ' ').Trim()
    }
    $articles += [pscustomobject]@{
      title = [string]$titleNode.InnerText
      url = [string]$linkNode.InnerText
      source = $feedConfig.Source
      published = if ($dateNode) { [string]$dateNode.InnerText } else { '' }
      summary = $summary
      topic = $Topic
    }
  }
  $script:BriefingCache[$Topic] = @{
    Articles = $articles
    Expires = [DateTime]::UtcNow.AddMinutes(10)
  }
  return $articles
}

function Get-AmmanWeather {
  $uri = 'https://api.open-meteo.com/v1/forecast?latitude=31.9539&longitude=35.9106&current=temperature_2m,relative_humidity_2m,apparent_temperature,precipitation,weather_code,wind_speed_10m&daily=weather_code,temperature_2m_max,temperature_2m_min&timezone=Asia%2FAmman&forecast_days=3'
  return Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 30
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
  $code = 502
  if ($Message -eq 'not_connected') {
    $code = 401
    $Message = 'Connect this mailbox in Settings first.'
  } elseif ($Message -eq 'reauthorization_required') {
    $code = 401
    $Message = 'The mailbox authorization expired. Reconnect it in Settings.'
  } elseif ($Message -like '*not configured*') {
    $code = 503
  } elseif ($Message -like '*(429)*' -or $Message -like '*Too Many Requests*') {
    $code = 429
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
  if (-not $files.ContainsKey($Path)) {
    Write-TextResponse $Context 404 'text/plain; charset=utf-8' 'Not found'
    return
  }
  $filePath = Join-Path $PSScriptRoot $files[$Path].File
  $bytes = [IO.File]::ReadAllBytes($filePath)
  $Context.Response.StatusCode = 200
  $Context.Response.ContentType = $files[$Path].Type
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.Headers['Cache-Control'] = 'no-store'
  $Context.Response.Headers['X-Content-Type-Options'] = 'nosniff'
  $Context.Response.Headers['Referrer-Policy'] = 'no-referrer'
  $Context.Response.Headers['Content-Security-Policy'] = "default-src 'self'; connect-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; base-uri 'self'; frame-ancestors 'none'"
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
    if ($provider -notin @('google', 'microsoft')) {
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
  if ($path -eq '/api/auth/microsoft') {
    try { Start-ProviderAuthorization $Context 'microsoft' } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/status') {
    Write-JsonResponse $Context 200 @{
      googleConnected = $script:TokenStore.ContainsKey('google')
      microsoftConnected = $script:TokenStore.ContainsKey('microsoft')
      googleConfigured = -not [string]::IsNullOrWhiteSpace($script:ClientIds.google)
      googleClientSecretConfigured = -not [string]::IsNullOrWhiteSpace($script:GoogleClientSecret)
      microsoftConfigured = -not [string]::IsNullOrWhiteSpace($script:ClientIds.microsoft)
      googleClientIdSuffix = Get-LastFourDigits $script:ClientIds.google
      microsoftClientIdSuffix = Get-LastFourDigits $script:ClientIds.microsoft
      localOnly = $true
    }
    return
  }
  if ($path -eq '/api/messages') {
    $provider = $request.QueryString['provider']
    if ($provider -notin @('google', 'microsoft')) {
      Write-JsonResponse $Context 400 @{ error = 'Choose Gmail or Outlook.' }
      return
    }
    try {
      $messages = Get-MailMessages $provider
      Write-JsonResponse $Context 200 @{ messages = @($messages); provider = $provider }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/briefing') {
    $topic = $request.QueryString['topic']
    try {
      $articles = Get-Briefing $topic
      $source = 'BBC News'
      if ($topic -eq 'jordan') { $source = 'Jordan News' }
      Write-JsonResponse $Context 200 @{ articles = @($articles); topic = $topic; source = $source }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  if ($path -eq '/api/weather') {
    try {
      $weather = Get-AmmanWeather
      Write-JsonResponse $Context 200 @{ weather = $weather; source = 'Open-Meteo' }
    } catch { Send-RouteError $Context $_.Exception.Message }
    return
  }
  Get-StaticFile $Context $path
}

function Process-HttpContext {
  param($Context)
  try {
    Invoke-Request $Context
  } catch {
    if ($Context.Response.OutputStream.CanWrite) {
      Send-RouteError $Context $_.Exception.Message
    }
  } finally {
    $Context.Response.Close()
  }
}

try {
  Load-ClientIds
  Load-GoogleClientSecret
  Load-TokenStore
  Start-GoogleCallbackListener
  $script:Listener = New-Object Net.HttpListener
  $script:Listener.Prefixes.Add("$($script:BaseUrl)/")
  $script:Listener.Start()
  Write-Host "Personal is running at $($script:BaseUrl)"
  Write-Host "Google loopback callback is listening at $($script:GoogleRedirect)"
  Write-Host 'Only this Windows user can decrypt saved mailbox tokens.'
  Write-Host 'Press Ctrl+C to stop.'
  Start-Process $script:BaseUrl
  $appRequest = $script:Listener.BeginGetContext($null, $null)
  $googleCallback = $script:GoogleCallbackListener.BeginGetContext($null, $null)
  while ($script:Listener.IsListening) {
    $waitHandles = [System.Threading.WaitHandle[]]@($appRequest.AsyncWaitHandle, $googleCallback.AsyncWaitHandle)
    $ready = [System.Threading.WaitHandle]::WaitAny($waitHandles)
    if ($ready -eq 0) {
      $context = $script:Listener.EndGetContext($appRequest)
      Process-HttpContext $context
      $appRequest = $script:Listener.BeginGetContext($null, $null)
    } else {
      $context = $script:GoogleCallbackListener.EndGetContext($googleCallback)
      Process-HttpContext $context
      $googleCallback = $script:GoogleCallbackListener.BeginGetContext($null, $null)
    }
  }
} finally {
  if ($script:Listener -and $script:Listener.IsListening) {
    $script:Listener.Stop()
    $script:Listener.Close()
  }
  if ($script:GoogleCallbackListener -and $script:GoogleCallbackListener.IsListening) {
    $script:GoogleCallbackListener.Stop()
    $script:GoogleCallbackListener.Close()
  }
}
