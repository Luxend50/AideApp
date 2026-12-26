$ErrorActionPreference = 'Stop'
$serverPath = Join-Path $PSScriptRoot '..\server.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $serverPath), [ref]$null, [ref]$null)
$wanted = 'Get-LastFourDigits', 'Get-HttpStatusForError', 'ConvertTo-FeedImageUrl', 'Get-RssImage', 'ConvertFrom-RssFeed', 'Get-Briefing', 'Get-NewsFeed', 'Remove-ExpiredAuthTransactions', 'ConvertTo-Coordinate', 'Write-FileAtomic', 'Get-CachedValue', 'Get-UnreadCount', 'Get-UnreadMessageIds', 'Encode-QueryValue', 'Get-EventAttribute', 'ConvertTo-EventDate', 'ConvertFrom-EtathkaraEvents', 'Get-PlatinumlistEventUrls', 'ConvertFrom-PlatinumlistEventDetail', 'ConvertFrom-WherepicksEvents', 'ConvertFrom-PlanJordanEvents', 'ConvertFrom-JoVibeEvents', 'Get-JoVibeEventUrls', 'ConvertFrom-JoVibeEventDetail', 'Get-JFAEventUrls', 'ConvertFrom-JFAEventDetail', 'Get-MissingConcertUrls', 'ConvertFrom-WherepicksEventDetail', 'Get-JordanEvents', 'Invoke-WithHasDataLock', 'Read-HasDataState', 'Write-HasDataState', 'Get-HasDataKeywords', 'ConvertFrom-HasDataReels', 'Get-HasDataSettings', 'Get-HasDataFailureReason', 'Get-HasDataLeads', 'Invoke-WithPerigonLock', 'Read-PerigonState', 'Write-PerigonState', 'Get-PerigonKeywords', 'ConvertFrom-PerigonPosts', 'Get-PerigonSettings', 'Get-PerigonLeads'
$wanted += 'Get-ProviderConfig', 'Start-ProviderAuthorization', 'Complete-ProviderAuthorization', 'Get-AccessTokenCore', 'Get-MailMessages', 'New-RandomToken', 'ConvertTo-Base64Url'
$wanted += 'ConvertFrom-InstagramEmbed', 'Get-InstagramEmbed', 'Get-PerigonEntryContext'
$wanted += 'ConvertTo-PerigonTimestamp', 'Test-RecentPerigonTimestamp'
$wanted += 'ConvertFrom-TzkrtiEvents', 'ConvertFrom-EventbriteEvents', 'Get-BookatEventUrls', 'ConvertFrom-BookatEventDetail', 'ConvertFrom-RoyaJordanNews'
$wanted += 'Repair-PerigonCaptionEncoding', 'Get-PerigonResponse'
$wanted += 'ConvertFrom-GoogleNewsFeed'
$wanted += 'Get-EventDetails'
$wanted += 'Search-Jobs'
$wanted += 'Get-CareerTextChunks', 'Get-CareerVectors', 'Get-CareerSimilarity', 'Get-CareerJobRegions', 'Test-CareerGeneration', 'Set-CareerScanState', 'Invoke-CareerScan', 'Get-CareerSourceResults', 'Get-CareerPriorityTerms', 'Get-CareerJobPriority', 'Get-CareerJobFingerprint'
$wanted += 'Get-CareerJobSegments', 'Test-CareerJobFresh', 'Get-CareerEmbeddingCache', 'Save-CareerEmbeddingCache', 'Get-CareerSegmentKeys', 'Get-CareerDocumentVectors', 'Get-CareerPreferencePhrases', 'Test-CareerPreferenceInTitle', 'Test-CareerPreferenceInBody', 'Get-WorkdayPostedAge', 'Get-WorkdaySites', 'Get-CareerPostingKeywords', 'Test-CareerTermInText', 'New-CareerResult', 'Get-CareerResultList'
foreach ($fn in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $n.Name }, $true)) {
  . ([scriptblock]::Create($fn.Extent.Text))
}

$failures = 0
function Assert-Equal($Name, $Expected, $Actual) {
  if ("$Expected" -ceq "$Actual") { Write-Host "PASS $Name" }
  else { Write-Host "FAIL $Name (expected '$Expected', got '$Actual')"; $script:failures++ }
}

Assert-Equal 'last four of long id' 'wxyz' (Get-LastFourDigits 'abcdwxyz')
Assert-Equal 'last four ignores google suffix' '1234' (Get-LastFourDigits '99991234.apps.googleusercontent.com')
Assert-Equal 'last four of empty' '' (Get-LastFourDigits '')
Assert-Equal 'last four of short' 'ab' (Get-LastFourDigits 'ab')

Assert-Equal 'status not_connected' 401 (Get-HttpStatusForError 'not_connected')
Assert-Equal 'status not configured' 503 (Get-HttpStatusForError 'Google is not configured')
Assert-Equal 'status 429' 429 (Get-HttpStatusForError 'The remote server returned an error: (429) Too Many')
Assert-Equal 'status default' 502 (Get-HttpStatusForError 'boom')

& {
  function Get-CachedValue($Key, $Minutes, $Fetch) { & $Fetch }
  $script:Locks = @{ Jobs = New-Object object }
  function Invoke-RestMethod {
    param($Method, $Uri, $TimeoutSec, $Headers)
    $script:lastJobUri = $Uri
    if ($Uri -like '*remotive*') { return @{ jobs = @(@{ title = 'Analyst'; url = 'https://example.test/role'; company_name = 'Example'; tags = @('SQL'); description = '<p>Data &amp; analytics</p>' }) } }
    if ($Uri -like '*greenhouse*') { return @{ jobs = @(@{ title = 'Analyst'; absolute_url = 'https://example.test/role'; location = @{name='Amman, Jordan'}; content = ('&lt;p&gt;Data &amp;amp; analytics&lt;/p&gt;' + ('x' * 12001) + '&lt;p&gt;Tail&lt;/p&gt;') }, @{ title='Long'; absolute_url='https://example.test/long'; content=('x' * 100001) }) } }
    if ($Uri -like '*himalayas*') { return @{ jobs = @(@{ title='Expired'; applicationLink='https://example.test/expired'; expiryDate=1 }, @{ title='Open'; applicationLink='https://example.test/open'; expiryDate=4102444800; locationRestrictions=@(); timezoneRestrictions=@() }) } }
    return @(@{legal='terms'}, @{position='Developer'; url='https://remoteok.com/remote-jobs/123'; location='Worldwide'; tags=@('code')})
  }
  $job = @(Search-Jobs 'remotive')[0]
  Assert-Equal 'job descriptions are decoded as text' 'Data & analytics' $job.description
  Assert-Equal 'job tags are available for matching' 'SQL' $job.tags[0]
  Assert-Equal 'Remotive fetch is fixed and contains no search terms' 'https://remotive.com/api/remote-jobs?limit=100' $script:lastJobUri
  $employerJobs = @(Search-Jobs 'careem')
  $job = $employerJobs[0]
  Assert-Equal 'employer location normalized' 'Amman, Jordan' $job.location
  Assert-Equal 'employer HTML decoded' $true ($job.description.StartsWith('Data & analytics'))
  Assert-Equal 'long employer descriptions are not cut at 12000' $true ($job.description.EndsWith('Tail'))
  Assert-Equal 'paragraph breaks retained' $true ($job.description -match "analytics\s*\nx")
  Assert-Equal 'complete description not marked truncated' $false $job.descriptionTruncated
  Assert-Equal 'oversized description marked truncated' $true $employerJobs[1].descriptionTruncated
  Assert-Equal 'oversized description bounded' 100000 $employerJobs[1].description.Length
  $jobs = @(Search-Jobs 'himalayas')
  Assert-Equal 'expired Himalayas jobs removed' 1 $jobs.Count
  Assert-Equal 'Himalayas application URL preserved' 'https://example.test/open' $jobs[0].url
  Assert-Equal 'Himalayas eligibility fields retained' $true $jobs[0].eligibilityKnown
  Assert-Equal 'Remote OK legal notice skipped' 1 @(Search-Jobs 'remoteok').Count
  $rejected = $false
  try { Search-Jobs 'https://example.test/' } catch { $rejected = $true }
  Assert-Equal 'job sources are allowlisted' $true $rejected
}

& {
  $script:CareerState = [hashtable]::Synchronized(@{
    Lock = New-Object object; Generation = 'test'; Results = @(); Status = 'scanning'; Message = ''; Error = ''; Warnings = @()
  })
  function Get-CareerEmbeddings($Texts) {
    $vectors = New-Object System.Collections.ArrayList
    foreach ($text in $Texts) { [void]$vectors.Add([double[]]@($text.Length, 1)) }
    return ,$vectors.ToArray()
  }
  $chunks = Get-CareerTextChunks ('word ' * 500)
  Assert-Equal 'long CV split into multiple segments' $true ($chunks.Count -gt 1)
  $vectors = Get-CareerVectors @('first', 'second', 'third') 'test'
  Assert-Equal 'embedding batches preserve vector count' 3 $vectors.Count
  Assert-Equal 'embedding batches preserve order' 6 $vectors[1][0]
  $queryVector = ,([double[]]@(1, 0))
  Assert-Equal 'cosine similarity compares vectors' 1 ([Math]::Round((Get-CareerSimilarity $queryVector $queryVector), 5))
  Assert-Equal 'worldwide remote source accepted' 'worldwide' ((Get-CareerJobRegions @{ source='Remote OK'; location='Worldwide'; description='' }) -join ',')
  Assert-Equal 'worldwide with timezone restriction rejected' 0 (Get-CareerJobRegions @{ source='Remote OK'; location='Worldwide'; description='Must be located in the US' }).Count
  Assert-Equal 'Jordan region recognized' 'jordan' ((Get-CareerJobRegions @{ location='Amman, Jordan'; description='' }) -join ',')
  Assert-Equal 'Southeast Asia region recognized' 'sea' ((Get-CareerJobRegions @{ location='Singapore'; description='' }) -join ',')
  Assert-Equal 'limited Himalayas timezone rejected' 0 (Get-CareerJobRegions @{ source='Himalayas'; eligibilityKnown=$true; restrictions=@(); timezones=@(8); description='' }).Count
  Assert-Equal 'unrestricted Himalayas accepted' 'worldwide' ((Get-CareerJobRegions @{ source='Himalayas'; eligibilityKnown=$true; restrictions=@(); timezones=@(); description='' }) -join ',')
}

& {
  $script:CareerState = [hashtable]::Synchronized(@{
    Lock = New-Object object; Generation = 'test'; Results = @(); Status = 'scanning'; Message = ''; Error = ''; Warnings = @()
  })
  function Get-CareerSourceResults($Sources) {
    foreach ($source in $Sources) {
      $jobs = @()
      if ($source -eq 'careem') {
        $jobs = @(
          @{ title='Product manager'; description='product analytics'; location='Amman, Jordan'; url='https://example.test/match'; source='Careem' },
          @{ title='Nurse'; description='medical nursing'; location='Amman, Jordan'; url='https://example.test/unrelated'; source='Careem' }
        )
      }
      [pscustomobject]@{ Source=$source; Jobs=$jobs; Failed=($source -eq 'agoda') }
    }
  }
  function Get-CareerVectors($Texts, $Generation) {
    $vectors = New-Object System.Collections.ArrayList
    foreach ($text in $Texts) {
      if ($text -match 'nurs') { [void]$vectors.Add([double[]]@(0, 1)) }
      else { [void]$vectors.Add([double[]]@(1, 0)) }
    }
    return ,$vectors.ToArray()
  }
  function Start-Sleep($Seconds) { $script:CareerState.Generation = '' }
  Invoke-CareerScan 'test' 'Synthetic product management CV' ''
  Assert-Equal 'background scan finishes after mocked pass' 'waiting' $script:CareerState.Status
  Assert-Equal 'only passing role is published' 1 $script:CareerState.Results.Count
  Assert-Equal 'matching role is published' 'Product manager' $script:CareerState.Results[0].title
  Assert-Equal 'source failures stay visible' 'agoda' ($script:CareerState.Warnings -join ',')
  Assert-Equal 'response does not expose CV' $false (($script:CareerState.Results | ConvertTo-Json -Depth 10) -match 'Synthetic product management CV')
  Set-CareerScanState 'test' @{ Results = @() }
  Assert-Equal 'superseded scan cannot overwrite results' 1 $script:CareerState.Results.Count
}

& {
  $shared = [hashtable]::Synchronized(@{ Lock=New-Object object; Started=0 })
  $state = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
  $state.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('Shared', $shared, '')))
  $mock = @'
param($Source)
if ($Source -eq 'bad') { throw 'source offline' }
[Threading.Monitor]::Enter($script:Shared.Lock)
try { $script:Shared.Started++ } finally { [Threading.Monitor]::Exit($script:Shared.Lock) }
$limit = [DateTime]::UtcNow.AddSeconds(5)
while ($script:Shared.Started -lt 2 -and [DateTime]::UtcNow -lt $limit) { [Threading.Thread]::Sleep(10) }
if ($script:Shared.Started -lt 2) { throw 'sources did not overlap' }
return @{ title="Product $Source"; description='product analytics'; location='Amman, Jordan'; url="https://example.test/$Source"; source='Careem' }
'@
  $state.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry('Search-Jobs', $mock)))
  $pool = [runspacefactory]::CreateRunspacePool(1, 3, $state, $Host)
  try {
    $pool.Open()
    $script:CareerState = @{ SourcePool=$pool }
    $results = @(Get-CareerSourceResults @('first', 'second', 'bad'))
    Assert-Equal 'job sources overlap rather than run serially' 2 @($results | Where-Object { -not $_.Failed }).Count
    Assert-Equal 'source failure does not hide successful sources' 'bad' @($results | Where-Object { $_.Failed })[0].Source
    $script:CareerState = [hashtable]::Synchronized(@{
      SourcePool=$pool; Lock=New-Object object; Generation='test'; Results=@(); Status='scanning'; Message=''; Error=''; Warnings=@()
    })
    function Get-CareerVectors($Texts, $Generation) {
      $vectors = New-Object System.Collections.ArrayList
      foreach ($text in $Texts) { [void]$vectors.Add([double[]]@(1, 0)) }
      return ,$vectors.ToArray()
    }
    function Start-Sleep($Seconds) { $script:CareerState.Generation = '' }
    Invoke-CareerScan 'test' 'Synthetic product analytics CV' ''
    Assert-Equal 'concurrent source results reach the screening pipeline' 62 $script:CareerState.Results.Count
  } finally { $pool.Close(); $pool.Dispose() }
}

& {
  $script:CareerState = [hashtable]::Synchronized(@{
    Lock = New-Object object; Generation = 'test'; Results = @(); Status = 'scanning'; Message = ''; Error = ''; Warnings = @()
  })
  $script:careerPass = 0
  $script:screenedTexts = New-Object System.Collections.ArrayList
  function Get-CareerSourceResults($Sources) {
    $script:careerPass++
    $nurseDescription = if ($script:careerPass -ge 3) { 'product analytics' } else { 'medical nursing' }
    [pscustomobject]@{ Source='careem'; Failed=$false; Jobs=@(
      @{ title='Nurse'; description=$nurseDescription; location='Amman, Jordan'; url='https://example.test/other'; source='Careem' },
      @{ title='Product manager'; description='product analytics'; location='Amman, Jordan'; url='https://example.test/match'; source='Careem' }
    ) }
  }
  function Get-CareerVectors($Texts, $Generation) {
    $vectors = New-Object System.Collections.ArrayList
    foreach ($text in $Texts) {
      if ($text -like 'title:*') { [void]$script:screenedTexts.Add($text) }
      if ($text -match 'medical nursing') { [void]$vectors.Add([double[]]@(0, 1)) }
      else { [void]$vectors.Add([double[]]@(1, 0)) }
    }
    return ,$vectors.ToArray()
  }
  function Start-Sleep($Seconds) { if ($script:careerPass -ge 3) { $script:CareerState.Generation = '' } }
  Invoke-CareerScan 'test' 'Synthetic product analytics experience' ''
  Assert-Equal 'likely jobs are screened before lower-priority jobs' $true ($script:screenedTexts[0] -like 'title: Product manager*')
  Assert-Equal 'unchanged passing and failing jobs are reused' 3 $script:screenedTexts.Count
  Assert-Equal 'changed posting is screened again' $true ($script:screenedTexts[2] -like '*product analytics*')
  Assert-Equal 'revised posting can become a match' 2 $script:CareerState.Results.Count
  $script:CareerState.Generation = 'new-profile'
  Invoke-CareerScan 'new-profile' 'Another synthetic CV' ''
  Assert-Equal 'a changed profile reuses cached posting embeddings' 3 $script:screenedTexts.Count
}

& {
  $longText = ('Intro about the role. ' * 60) + ('Benefits and perks. ' * 200) + 'Requirements: ten years of Kubernetes operations.' + (' Legal boilerplate.' * 300)
  $segments = Get-CareerJobSegments @{ title='Engineer'; description=$longText }
  Assert-Equal 'posting text is capped to a few segments' $true ($segments.Count -le 4)
  Assert-Equal 'requirements section is included' $true (($segments -join ' ') -match 'Kubernetes')
  Assert-Equal 'recent posting is fresh' $true (Test-CareerJobFresh @{ published=[DateTimeOffset]::UtcNow.AddDays(-2).ToString('o') } 7)
  Assert-Equal 'old posting is stale' $false (Test-CareerJobFresh @{ published=[DateTimeOffset]::UtcNow.AddDays(-20).ToString('o') } 7)
  Assert-Equal 'undated posting is kept' $true (Test-CareerJobFresh @{ published='' } 7)
  Assert-Equal 'unparseable date is kept' $true (Test-CareerJobFresh @{ published='sometime' } 7)
  $phrases = Get-CareerPreferencePhrases 'Power BI roles, Microsoft Fabric'
  Assert-Equal 'preference phrases are trimmed' 'power bi|microsoft fabric' ($phrases -join '|')
  Assert-Equal 'title phrase is detected' $true (Test-CareerPreferenceInTitle @{ title='Senior Power BI Developer'; tags=@() } $phrases)
  Assert-Equal 'body needs repeated mentions' $false (Test-CareerPreferenceInBody @{ description='We use power bi once.' } $phrases)
  Assert-Equal 'workday relative dates' '0,3,99' ((@('Posted Today','Posted 3 Days Ago','Posted 30+ Days Ago') | ForEach-Object { Get-WorkdayPostedAge $_ }) -join ',')
  $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Assert-Equal 'workday site list parses' $true (@(Get-WorkdaySites).Count -gt 500)
  Assert-Equal 'repeated body mentions pass' $true (Test-CareerPreferenceInBody @{ description='Power BI, power bi dashboards and POWER BI.' } $phrases)
  Assert-Equal 'unrelated title is not boosted' $false (Test-CareerPreferenceInTitle @{ title='Account Executive'; tags=@('sales') } $phrases)

  $path = Join-Path ([IO.Path]::GetTempPath()) "career-cache-$([guid]::NewGuid().ToString('N')).tsv"
  try {
    $script:CareerState = [hashtable]::Synchronized(@{ Lock = New-Object object; EmbedCache = $null; EmbedCachePath = $path })
    $script:embedCalls = 0
    function Get-CareerVectors($Texts, $Generation) {
      $script:embedCalls += $Texts.Count
      $vectors = New-Object System.Collections.ArrayList
      foreach ($text in $Texts) { [void]$vectors.Add([double[]]@(0.5, 0.25)) }
      return ,$vectors.ToArray()
    }
    $first = Get-CareerDocumentVectors @('alpha', 'beta') 'test' @{}
    Save-CareerEmbeddingCache $null
    $script:CareerState.EmbedCache = $null
    $again = Get-CareerDocumentVectors @('alpha', 'beta', 'gamma') 'test' @{}
    Assert-Equal 'saved posting embeddings are reloaded without re-embedding' 3 $script:embedCalls
    Assert-Equal 'reloaded vector keeps values' 0.25 $again[1][1]
  } finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

$wherepicks = @'
<script type="application/ld+json">{"@type":"ItemList","numberOfItems":3}</script>
<article class="card" data-th="party" data-k="concerts theatre"><span data-start="2027-01-10T19:00:00+03:00"></span><div class="meta">Sun 10 Jan · 19:00 · Concert hall</div><button class="save" data-t="Piano &amp; strings" data-u="/en/e/pl1/piano" data-v="Concert hall" data-c="amman"></button></article>
<article class="card" data-k="nightlife"><span data-start="2027-01-10T21:00:00+03:00"></span><button class="save" data-t="Dancing" data-u="/en/e/pl2/dancing"></button></article>
<article class="card" data-k="workshops"><span data-start="2027-02-29T10:00:00+03:00"></span><button class="save" data-t="Invalid date" data-u="/en/e/pl3/invalid"></button></article>
'@
$eventItems = @(ConvertFrom-WherepicksEvents $wherepicks)
Assert-Equal 'event category uses category not visual theme' 1 $eventItems.Count
Assert-Equal 'event title decoded' 'Piano & strings' $eventItems[0].title
Assert-Equal 'event date retained in Jordan' '2027-01-10' $eventItems[0].startDate
Assert-Equal 'event time retained when displayed' '19:00' $eventItems[0].time
Assert-Equal 'event link constrained to source' 'https://wherepicks.com/en/e/pl1/piano' $eventItems[0].url
$planEvents = '<script type="application/ld+json">{"@type":"Event","name":"Art show","startDate":"2027-01-01","endDate":"2027-01-03","url":"https://calendar.jo/Events/View/123","location":{"address":{"addressLocality":"Amman"}}}</script><script type="application/ld+json">{"@type":"Event","name":"DJ party","startDate":"2027-01-01","url":"https://calendar.jo/Events/View/124"}</script>'
$officialItems = @(ConvertFrom-PlanJordanEvents $planEvents)
Assert-Equal 'official party excluded' 1 $officialItems.Count
Assert-Equal 'official event date range retained' '2027-01-03' $officialItems[0].endDate
$concertList = '<script type="application/ld+json">{"@type":"ItemList","itemListElement":[{"name":"Piano recital","url":"https://wherepicks.com/en/e/pl10/piano"},{"name":"DJ party","url":"https://wherepicks.com/en/e/pl11/party"},{"name":"Bad","url":"https://other.example/en/e/pl12/bad"}]}</script>'
$missingConcerts = @(Get-MissingConcertUrls $concertList @())
Assert-Equal 'missing concert links constrained and parties excluded' 1 $missingConcerts.Count
$concertDetail = '<script type="application/ld+json">{"@type":"Event","name":"Piano recital","startDate":"2027-01-10T19:00:00+03:00","endDate":"2027-01-10","url":"https://wherepicks.com/en/e/pl10/piano","location":{"name":"Theatre","address":{"addressLocality":"Amman"}}}</script>'
$concert = @(ConvertFrom-WherepicksEventDetail $concertDetail $missingConcerts[0])
Assert-Equal 'future concert details keep Jordan time' '19:00' $concert[0].time
Assert-Equal 'future concert details keep venue' 'Theatre' $concert[0].venue
$badEventsRejected = $false
try { $null = @(ConvertFrom-WherepicksEvents '<html>Unavailable</html>') } catch { $badEventsRejected = $true }
Assert-Equal 'event source error is not an empty success' $true $badEventsRejected

$etathkara = @'
{"status":true,"data":[
  {"eventNameEn":"Piano recital","eventKey":"piano","eventDate":"2027-01-10T19:00:00","eventEndDate":"2027-01-11T00:00:00","eventCountry":{"scEnDesc":"Jordan"},"eventCity":{"scEnDesc":"Amman"},"eventAddressEn":"Theatre","eventType":{"scEnDesc":"Concerts"}},
  {"eventNameEn":"Art fair","eventKey":"art-fair","eventDate":"2027-01-12T10:00:00","eventEndDate":"2027-01-14T20:00:00","eventCountry":{"scEnDesc":"Jordan"}},
  {"eventNameEn":"DJ party","eventKey":"party","eventDate":"2027-01-10T21:00:00","eventCountry":{"scEnDesc":"Jordan"}},
  {"eventNameEn":"New Years Eve concert","eventKey":"nye","eventDate":"2027-01-10T21:00:00","eventCountry":{"scEnDesc":"Jordan"}},
  {"eventNameEn":"Abroad","eventKey":"abroad","eventDate":"2027-01-10T21:00:00","eventCountry":{"scEnDesc":"Qatar"}},
  {"eventNameEn":"Bad date","eventKey":"bad","eventDate":"2027-02-29T21:00:00","eventCountry":{"scEnDesc":"Jordan"}},
  {"eventNameEn":"Bad link","eventKey":"../other","eventDate":"2027-01-10T21:00:00","eventCountry":{"scEnDesc":"Jordan"}}
]}
'@
$directEvents = @(ConvertFrom-EtathkaraEvents $etathkara)
Assert-Equal 'eTathkara rejects parties, foreign events and invalid data' 2 $directEvents.Count
Assert-Equal 'eTathkara excludes curly apostrophe New Year party' 2 @(ConvertFrom-EtathkaraEvents ($etathkara.Replace('New Years Eve', "New Year$([char]0x2019)s Eve"))).Count
Assert-Equal 'eTathkara preserves event time rather than publication time' '19:00' $directEvents[0].time
Assert-Equal 'eTathkara overnight event is shown on its start date' '2027-01-10' $directEvents[0].endDate
Assert-Equal 'eTathkara keeps multi-day event range' '2027-01-14' $directEvents[1].endDate
Assert-Equal 'eTathkara uses direct ticket link' 'https://etathkara.com/piano' $directEvents[0].url
$badEtathkaraRejected = $false
try { $null = @(ConvertFrom-EtathkaraEvents '{"status":false,"data":[]}') } catch { $badEtathkaraRejected = $true }
Assert-Equal 'eTathkara rejects failed response' $true $badEtathkaraRejected

$platinumUrl = 'https://jordan.platinumlist.net/event-tickets/123/piano'
$platinumLinks = @(Get-PlatinumlistEventUrls "<html>Platinumlist <a href=`"$platinumUrl`">Piano</a><a href=`"$platinumUrl`">Again</a></html>")
Assert-Equal 'Platinumlist deduplicates event links' 1 $platinumLinks.Count
$platinumDetail = '<meta name="description" content="Buy tickets on 10 January 2027 at the theatre."><h1 class="event-item__name-title">Piano &amp; strings</h1><script>{"datetime":"2027-01-10 19:00","event_category":"Concerts"}</script>'
$platinumEvent = @(ConvertFrom-PlatinumlistEventDetail $platinumDetail $platinumUrl)
Assert-Equal 'Platinumlist verifies visible date' '2027-01-10' $platinumEvent[0].startDate
Assert-Equal 'Platinumlist does not guess local time' '' $platinumEvent[0].time
Assert-Equal 'Platinumlist retains event title' 'Piano & strings' $platinumEvent[0].title
Assert-Equal 'Platinumlist excludes nightlife' 0 @(ConvertFrom-PlatinumlistEventDetail ($platinumDetail -replace 'Concerts', 'Nightlife') $platinumUrl).Count
$gatedRejected = $false
try { $null = @(ConvertFrom-PlatinumlistEventDetail '<html>You are now in line - Queue-it</html>' $platinumUrl) } catch { $gatedRejected = $true }
Assert-Equal 'Platinumlist access gate reported as failure' $true $gatedRejected
$unverifiedRejected = $false
try { $null = @(ConvertFrom-PlatinumlistEventDetail ($platinumDetail -replace '10 January 2027', '11 January 2027') $platinumUrl) } catch { $unverifiedRejected = $true }
Assert-Equal 'Platinumlist rejects inconsistent dates' $true $unverifiedRejected

$joVibe = '<a href="/events/Disco"><span>31DEC</span><span>Concert</span>Disco Night – New Year</a><a href="/events/Party"><span>01JAN</span><span>Concert</span>DJ Party Night</a>'
$joEvents = @(ConvertFrom-JoVibeEvents $joVibe)
Assert-Equal 'Jo Vibe excludes party listings' 1 $joEvents.Count
Assert-Equal 'Jo Vibe uses direct event link' 'https://jo-vibe.com/events/Disco' $joEvents[0].url
Assert-Equal 'Jo Vibe retains source' 'Jo Vibe' $joEvents[0].source
$joUrls = @(Get-JoVibeEventUrls '<a href="/events/Disco">Piano</a><a href="/events/Disco">Again</a>')
Assert-Equal 'Jo Vibe deduplicates event links' 1 $joUrls.Count
$joDetail = '"slug":"Disco","name":"Piano night","description":"A concert","startDate":"2027-01-10","endDate":"2027-01-10","startTime":"19:30:00","status":"on_sale"'
$joEvent = @(ConvertFrom-JoVibeEventDetail $joDetail $joUrls[0])
Assert-Equal 'Jo Vibe detail keeps date' '2027-01-10' $joEvent[0].startDate
Assert-Equal 'Jo Vibe detail keeps time' '19:30' $joEvent[0].time

$jfaUrls = @(Get-JFAEventUrls '<a href="/event/al-salt-vs-dugra--jordan-pro-league-2026-2027">Match</a><a href="/event/al-salt-vs-dugra--jordan-pro-league-2026-2027">Again</a>')
Assert-Equal 'JFA deduplicates match links' 1 $jfaUrls.Count
$jfaDetail = '<h4>Al-Salt VS Dugra / Jordan PRO League 2026-2027</h4><span>Wednesday 23 December 2026, 04:00 pm - 08:00 pm</span>'
$jfaEvent = @(ConvertFrom-JFAEventDetail $jfaDetail $jfaUrls[0])
Assert-Equal 'JFA keeps match date' '2026-12-23' $jfaEvent[0].startDate
Assert-Equal 'JFA converts match time to 24-hour' '16:00' $jfaEvent[0].time
Assert-Equal 'JFA uses direct match link' 'https://www.ticket-jfa.jo/event/al-salt-vs-dugra--jordan-pro-league-2026-2027' $jfaEvent[0].url

$tzkrti = @'
[{"id":123,"name":{"en":"Piano recital"},"start_date":"Sun, Jan 10, 2027 7:30 PM","place":{"en":"Theatre"},"city_name":{"en":"Amman"},"place_obj":{"city":{"country":{"iso":"JO"}}},"is_past":0},{"id":124,"name":{"en":"Overseas concert"},"start_date":"Sun, Jan 10, 2027 7:30 PM","place_obj":{"city":{"country":{"iso":"US"}}},"is_past":0},{"id":125,"name":{"en":"DJ Party"},"start_date":"Sun, Jan 10, 2027 7:30 PM","place_obj":{"city":{"country":{"iso":"JO"}}},"is_past":0},{"id":126,"name":{"en":"Invalid date"},"start_date":"not a date","place_obj":{"city":{"country":{"iso":"JO"}}},"is_past":0}]
'@
$tzkrtiHtml = '<events-carousel :events="' + [Net.WebUtility]::HtmlEncode($tzkrti) + '"></events-carousel>'
$tzkrtiEvents = @(ConvertFrom-TzkrtiEvents ($tzkrtiHtml + $tzkrtiHtml))
Assert-Equal 'Tzkrti filters foreign, party and invalid events and deduplicates' 1 $tzkrtiEvents.Count
Assert-Equal 'Tzkrti retains Jordan local time' '19:30' $tzkrtiEvents[0].time
Assert-Equal 'Tzkrti links to the listed event' 'https://tzkrti.com/en/events/123' $tzkrtiEvents[0].url
$badTzkrti = $false
try { $null = @(ConvertFrom-TzkrtiEvents '<html>Unavailable</html>') } catch { $badTzkrti = $true }
Assert-Equal 'Tzkrti reports unrecognized response' $true $badTzkrti

$eventbrite = '<script type="application/ld+json">{"@type":"ItemList","itemListElement":[{"item":{"@type":"Event","name":"Jordan workshop","startDate":"2027-01-10","endDate":"2027-01-11","url":"https://www.eventbrite.com/e/workshop-tickets-123","location":{"name":"Hall","address":{"addressCountry":"JO","addressLocality":"Amman"}}}},{"item":{"@type":"Event","name":"Foreign event","startDate":"2027-01-10","url":"https://www.eventbrite.com/e/foreign-tickets-124","location":{"address":{"addressCountry":"US"}}}},{"item":{"@type":"Event","name":"Cancelled","startDate":"2027-01-10","url":"https://www.eventbrite.com/e/cancelled-tickets-125","eventStatus":"https://schema.org/EventCancelled","location":{"address":{"addressCountry":"JO"}}}}]}</script>'
$eventbriteEvents = @(ConvertFrom-EventbriteEvents $eventbrite)
Assert-Equal 'Eventbrite filters foreign and cancelled events' 1 $eventbriteEvents.Count
Assert-Equal 'Eventbrite retains date range' '2027-01-11' $eventbriteEvents[0].endDate
Assert-Equal 'Eventbrite does not guess time' '' $eventbriteEvents[0].time
$badEventbrite = $false
try { $null = @(ConvertFrom-EventbriteEvents '<html>Unavailable</html>') } catch { $badEventbrite = $true }
Assert-Equal 'Eventbrite reports unrecognized response' $true $badEventbrite

Assert-Equal 'BOOK@ recognizes empty listings' 0 @(Get-BookatEventUrls '<div class="listing-empty"><h3>No events found</h3></div>').Count
$unavailableBookat = $false
try { $null = @(Get-BookatEventUrls '<html>Unavailable</html>') } catch { $unavailableBookat = $true }
Assert-Equal 'BOOK@ reports unrecognized response' $true $unavailableBookat
$bookatUrl = 'https://bookat.net/event/piano/123'
$bookatDetail = '<div class="event-details-content"><h2 class="title">Piano recital</h2><li>Sun, 10th Jan 2027</li><p>Amman, Jordan</p><a href="//calendar.google.com/?dates=20270110T1930/20270110T2130&ctz=Asia/Amman">Calendar</a><footer>'
$bookatEvent = @(ConvertFrom-BookatEventDetail $bookatDetail $bookatUrl)
Assert-Equal 'BOOK@ retains verified event date' '2027-01-10' $bookatEvent[0].startDate
Assert-Equal 'BOOK@ retains Jordan event time' '19:30' $bookatEvent[0].time
Assert-Equal 'BOOK@ excludes unverified foreign location' 0 @(ConvertFrom-BookatEventDetail ($bookatDetail -replace 'Amman, Jordan', 'London, UK') $bookatUrl).Count
Assert-Equal 'BOOK@ excludes finished listings' 0 @(ConvertFrom-BookatEventDetail ($bookatDetail -replace 'Piano recital</h2>', 'Piano recital<span>Over</span></h2>') $bookatUrl).Count
$badBookat = $false
try { $null = @(ConvertFrom-BookatEventDetail ($bookatDetail -replace '10th Jan', '11th Jan') $bookatUrl) } catch { $badBookat = $true }
Assert-Equal 'BOOK@ rejects conflicting dates' $true $badBookat

$probe = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$probe.Start()
$testPort = $probe.LocalEndpoint.Port
$probe.Stop()
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$testPort/")
$listener.Start()
$detailServer = [powershell]::Create()
$null = $detailServer.AddScript({
  param($Listener)
  $contexts = @($Listener.GetContext(), $Listener.GetContext())
  foreach ($context in $contexts) {
    try {
      if ($context.Request.Url.AbsolutePath -eq '/failure') { $context.Response.StatusCode = 503 }
      else {
        $context.Response.ContentType = 'text/html; charset=utf-8'
        $bytes = [Text.Encoding]::UTF8.GetBytes('detail')
        $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
      }
      $context.Response.Close()
    } catch { }
  }
  $last = $Listener.GetContext()
  if ($last.Request.Url.AbsolutePath -eq '/failure') { $last.Response.StatusCode = 503 }
  else {
    $last.Response.ContentType = 'text/html; charset=utf-8'
    $bytes = [Text.Encoding]::UTF8.GetBytes('detail')
    $last.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  }
  $last.Response.Close()
}).AddArgument($listener)
$detailServerJob = $detailServer.BeginInvoke()
try {
  $detailResults = @(Get-EventDetails @(
    @{ Url = "http://127.0.0.1:$testPort/one"; Expected = 'one' },
    @{ Url = "http://127.0.0.1:$testPort/two"; Expected = 'two' },
    @{ Url = "http://127.0.0.1:$testPort/failure"; Expected = 'failure' }
  ))
  Assert-Equal 'event details preserve request order' 'one,two,failure' (($detailResults | ForEach-Object { $_.Expected }) -join ',')
  Assert-Equal 'event detail requests overlap' 2 @($detailResults | Where-Object { $_.Content -eq 'detail' }).Count
  Assert-Equal 'failed event detail reports an error' $true ([bool]$detailResults[2].Error)
} finally {
  $listener.Stop()
  $detailServer.Dispose()
  $listener.Close()
}

$script:ApiCache = [hashtable]::Synchronized(@{})
function Invoke-WebRequest {
  param($Method, $Uri, [switch]$UseBasicParsing, $TimeoutSec, $Headers)
  $script:eventRequests += [string]$Uri
  if ($Uri -like '*etathkara.com*') { return @{ Content = $etathkara } }
  if ($Uri -like '*platinumlist.net*') { return @{ Content = '<html>Queue-it: You are now in line</html>' } }
  if ($Uri -like '*wherepicks.com*') {
    return @{ Content = '<script type="application/ld+json">{"@type":"ItemList","numberOfItems":1}</script><article class="card" data-k="concerts"><span data-start="2027-01-10"></span><button class="save" data-t="Piano recital" data-u="/en/e/pl1/piano"></button></article>' }
  }
  if ($Uri -eq 'https://jo-vibe.com/events?listType=explore') {
    return @{ Content = '<a href="/events/Disco">Piano</a><a href="/events/Unavailable">Unavailable</a>' }
  }
  throw 'Source unavailable'
}
$script:eventRequests = @()
$aggregate = Get-JordanEvents
Assert-Equal 'direct ticketing listing wins duplicate' 'eTathkara' @($aggregate.events | Where-Object { $_.title -eq 'Piano recital' })[0].source
Assert-Equal 'duplicate listings are suppressed' 1 @($aggregate.events | Where-Object { $_.title -eq 'Piano recital' }).Count
Assert-Equal 'access gate surfaced as partial failure' $true ($aggregate.unavailable -contains 'Platinumlist')
Assert-Equal 'other source failure surfaced' $true ($aggregate.unavailable -contains 'Plan Jordan')
$script:ApiCache.Clear()
$script:eventRequests = @()
$single = Get-JordanEvents -Source 'eTathkara'
Assert-Equal 'single source returns its events' 'eTathkara' $single.events[0].source
Assert-Equal 'single source makes no unrelated requests' 1 $script:eventRequests.Count
$null = Get-JordanEvents -Source 'eTathkara'
Assert-Equal 'single source is cached' 1 $script:eventRequests.Count
$null = Get-JordanEvents -Source 'Wherepicks Amman'
$null = Get-JordanEvents -Source 'eTathkara' -Force $true
Assert-Equal 'force refreshes only the requested source' 3 $script:eventRequests.Count
$null = Get-JordanEvents -Source 'Wherepicks Amman'
Assert-Equal 'force preserves other source caches' 3 $script:eventRequests.Count
$badSource = $false
try { $null = Get-JordanEvents -Source 'unknown' } catch { $badSource = $true }
Assert-Equal 'unknown event source is rejected' $true $badSource
function Get-EventDetails {
  param([object[]]$Requests)
  foreach ($request in $Requests) {
    if ($request.Expected -eq '/events/Disco') {
      [pscustomobject]@{ Expected = $request.Expected; Content = $joDetail; Error = '' }
    } else {
      [pscustomobject]@{ Expected = $request.Expected; Content = ''; Error = 'detail unavailable' }
    }
  }
}
$partial = Get-JordanEvents -Source 'Jo Vibe' -Force $true
Assert-Equal 'source keeps successful event details' 'Piano night' $partial.events[0].title
Assert-Equal 'source reports failed event details' $true ($partial.unavailable -contains 'some Jo Vibe event details')

Add-Type -AssemblyName System.Security
$posts = [pscustomobject]@{ reels = @(
  [pscustomobject]@{ caption = 'Concert on 2027-01-10'; ownerUsername = 'organizer'; url = 'https://www.instagram.com/p/ABC_123/' },
  [pscustomobject]@{ caption = 'DJ party'; url = 'https://www.instagram.com/p/party/' },
  [pscustomobject]@{ caption = 'Workshop'; url = 'https://evil.example/p/bad/' },
  [pscustomobject]@{ caption = 'Workshop from 2027-01-10 until 2027-01-12'; url = 'https://www.instagram.com/reel/XYZ/' }
) }
$leads = @(ConvertFrom-HasDataReels $posts 'amman events')
Assert-Equal 'Instagram rejects parties and foreign URLs' 2 $leads.Count
Assert-Equal 'Instagram reads popular reel creator' 'organizer' $leads[0].account
Assert-Equal 'Instagram keeps only a possible explicit date' '2027-01-10' $leads[0].possibleDate
Assert-Equal 'Instagram does not guess among multiple dates' '' $leads[1].possibleDate
Assert-Equal 'Instagram recognizes explicit textual date' '2027-01-10' (@(ConvertFrom-HasDataReels ([pscustomobject]@{ reels = @([pscustomobject]@{ caption = 'Concert on 10 January 2027'; url = 'https://www.instagram.com/p/ABC/' }) }) 'amman events')[0].possibleDate)
Assert-Equal 'Instagram does not persist captions' $null $leads[0].PSObject.Properties['caption']
$badHasDataRejected = $false
try { $null = @(ConvertFrom-HasDataReels ([pscustomobject]@{ error = 'failure'; reels = @() }) 'amman events') } catch { $badHasDataRejected = $true }
Assert-Equal 'Instagram rejects invalid response' $true $badHasDataRejected
Assert-Equal 'Instagram identifies rejected key' 'HasData rejected the key or access (HTTP 401).' (Get-HasDataFailureReason 401 $false)
Assert-Equal 'Instagram identifies upstream failure' 'HasData reported a server error (HTTP 503).' (Get-HasDataFailureReason 503 $false)
Assert-Equal 'Instagram identifies invalid payload' 'HasData returned an error or an unexpected response.' (Get-HasDataFailureReason 0 $true)
$script:HasDataPath = Join-Path $env:TEMP "daybook-hasdata-test-$([guid]::NewGuid().ToString('N')).bin"
$script:hasDataCalls = 0
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $TimeoutSec, $MaximumRedirection)
  $script:hasDataCalls++
  if ($Uri -notmatch '/scrape/instagram/popular\?keyword=') { throw 'wrong endpoint' }
  if ($Uri -match 'keyword=jordan%20events') { throw 'request failed' }
  return $posts
}
try {
  $state = Read-HasDataState
  $state.key = 'test-secret'
  Write-HasDataState $state
  $firstScan = Get-HasDataLeads
  Assert-Equal 'Instagram attempts each keyword once' 3 $script:hasDataCalls
  Assert-Equal 'Instagram deduplicates results from multiple keywords' 2 @($firstScan.leads).Count
  Assert-Equal 'Instagram reports failed search' $true ([bool]($firstScan.warnings -match 'jordan events'))
  Assert-Equal 'Instagram explains request without response' $true ([bool]($firstScan.warnings -match 'recognizable HTTP response'))
  $secondScan = Get-HasDataLeads
  Assert-Equal 'Instagram daily limit persists through reload' 3 $script:hasDataCalls
  Assert-Equal 'Instagram failure remains visible' $true ([bool]($secondScan.warnings -match 'jordan events'))
  Assert-Equal 'Instagram settings do not expose API key' $null (Get-HasDataSettings).PSObject.Properties['key']
  $state = Read-HasDataState
  $state.attempts = @([pscustomobject]@{ account = 'old-handle'; at = [datetime]::UtcNow.ToString('o') }) + @($state.attempts | Select-Object -First 2)
  Write-HasDataState $state
  $limited = Get-HasDataLeads
  Assert-Equal 'Instagram global daily budget includes older account checks' 3 $script:hasDataCalls
  Assert-Equal 'Instagram budget exhaustion reported' $true ([bool]($limited.warnings -match 'limit reached'))
  Assert-Equal 'Instagram key not saved as plaintext' $false ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($script:HasDataPath)).Contains('test-secret'))
  $legacy = [pscustomobject]@{ key = 'old-key'; accounts = @('organizer'); attempts = @([pscustomobject]@{ account = 'organizer'; at = [datetime]::UtcNow.ToString('o') }); leads = @([pscustomobject]@{ account = 'organizer' }); failures = @('organizer') }
  Write-HasDataState $legacy
  $migrated = Read-HasDataState
  Assert-Equal 'Instagram migration preserves existing key' 'old-key' $migrated.key
  Assert-Equal 'Instagram migration preserves previous request budget' 1 @($migrated.attempts).Count
  Assert-Equal 'Instagram migration clears account-based results' 0 @($migrated.leads).Count
  Assert-Equal 'Instagram migration adds empty failure details' 0 @($migrated.failureDetails).Count
} finally {
  if (Test-Path -LiteralPath $script:HasDataPath) { Remove-Item -LiteralPath $script:HasDataPath -Force }
}

$samplePublishedAt = [datetimeoffset]::UtcNow.AddMinutes(-2).ToString('o')
$perigonPosts = [pscustomobject]@{ status = 200; results = @(
  [pscustomobject]@{ caption = 'Join us in Amman'; onScreenText = @('Concert on 2027-01-10'); profileHandle = 'organizer'; url = 'https://www.instagram.com/p/ABC_123/'; publishedAt = $samplePublishedAt },
  [pscustomobject]@{ caption = ''; transcript = 'Workshop on 2027-01-11'; url = 'https://www.instagram.com/reel/XYZ/'; publishedAt = $samplePublishedAt },
  [pscustomobject]@{ caption = 'DJ party'; url = 'https://www.instagram.com/reel/party/' },
  [pscustomobject]@{ caption = 'Concert'; url = 'https://evil.example/p/bad/' }
) }
$perigonLeads = @(ConvertFrom-PerigonPosts $perigonPosts)
Assert-Equal 'Perigon recognizes event text from images and audio' 2 $perigonLeads.Count
Assert-Equal 'Perigon extracts possible date from image text' '2027-01-10' $perigonLeads[0].possibleDate
Assert-Equal 'Perigon retains source handle' 'organizer' $perigonLeads[0].account
Assert-Equal 'Perigon keeps context from the caption and image text' 'Join us in Amman Concert on 2027-01-10' $perigonLeads[0].context
Assert-Equal 'Perigon keeps transcript context' 'Workshop on 2027-01-11' $perigonLeads[1].context
Assert-Equal 'Perigon saves the publication timestamp' $true ([bool]$perigonLeads[0].publishedAt)
$reference = [datetimeoffset]::Parse('2026-12-22T00:00:00Z')
Assert-Equal 'Perigon includes the seven-day boundary' $true (Test-RecentPerigonTimestamp '2026-12-15T00:00:00Z' $reference)
Assert-Equal 'Perigon excludes posts older than seven days' $false (Test-RecentPerigonTimestamp '2026-12-14T23:59:59Z' $reference)
Assert-Equal 'Perigon excludes future posts' $false (Test-RecentPerigonTimestamp '2026-12-22T00:00:01Z' $reference)
Assert-Equal 'Perigon rejects undated posts' $false (Test-RecentPerigonTimestamp '' $reference)
Assert-Equal 'Perigon rejects timestamps without a timezone' $false (Test-RecentPerigonTimestamp '2026-12-21T00:00:00' $reference)
Assert-Equal 'Perigon handles timezone offsets' $true (Test-RecentPerigonTimestamp '2026-12-15T03:00:00+03:00' $reference)
Assert-Equal 'Perigon does not save full caption separately' $null $perigonLeads[0].PSObject.Properties['caption']
$longPost = [pscustomobject]@{ status = 200; results = @([pscustomobject]@{ caption = ('Concert ' + ('x' * 400)); url = 'https://www.instagram.com/reel/long/' }) }
Assert-Equal 'Perigon limits saved context length' 320 (@(ConvertFrom-PerigonPosts $longPost)[0].context.Length)
$embed = '<div class="Caption"><a class="CaptionUsername">organizer</a><br>Workshop &amp; art<br><a href="/tag">#amman</a><div class="CaptionComments">comments</div></div>'
Assert-Equal 'Instagram embed extracts caption without author or comments' 'Workshop & art #amman' (ConvertFrom-InstagramEmbed $embed)
$noCaptionRejected = $false
try { $null = ConvertFrom-InstagramEmbed '<title>Instagram</title>' } catch { $noCaptionRejected = $true }
Assert-Equal 'Instagram embed reports missing caption' $true $noCaptionRejected
$badPerigonRejected = $false
try { $null = @(ConvertFrom-PerigonPosts ([pscustomobject]@{ error = 'failure'; results = @() })) } catch { $badPerigonRejected = $true }
Assert-Equal 'Perigon rejects error response' $true $badPerigonRejected
$arabicCaption = [regex]::Unescape('\u0641\u0639\u0627\u0644\u064a\u0627\u062a \u0639\u0645\u0627\u0646')
$brokenArabic = [Text.Encoding]::GetEncoding(28591).GetString([Text.Encoding]::UTF8.GetBytes($arabicCaption))
$emoji = [char]::ConvertFromUtf32(0x1F3B5)
Assert-Equal 'Perigon repairs cached Arabic without altering emoji' ("Market $arabicCaption $emoji") (Repair-PerigonCaptionEncoding "Market $brokenArabic $emoji")
Assert-Equal 'Perigon preserves already-correct Arabic' $arabicCaption (Repair-PerigonCaptionEncoding $arabicCaption)
Assert-Equal 'Perigon preserves ordinary Latin text' ([regex]::Unescape('Caf\u00e9')) (Repair-PerigonCaptionEncoding ([regex]::Unescape('Caf\u00e9')))
$originalWebRequest = (Get-Command Invoke-WebRequest).ScriptBlock
$script:wirePayload = '{"status":200,"results":[{"caption":"' + $arabicCaption + '","url":"https://www.instagram.com/p/Arabic/"}]}'
function Invoke-WebRequest {
  param($Method, $Uri, $Headers, [switch]$UseBasicParsing, $TimeoutSec, $MaximumRedirection)
  Assert-Equal 'Perigon response request keeps redirects disabled' 0 $MaximumRedirection
  Assert-Equal 'Perigon response request sends the API key' 'perigon-secret' $Headers['x-api-key']
  $stream = New-Object IO.MemoryStream
  $bytes = [Text.Encoding]::UTF8.GetBytes($script:wirePayload)
  $stream.Write($bytes, 0, $bytes.Length)
  return @{ RawContentStream = $stream }
}
try {
  $wireResponse = Get-PerigonResponse 'https://api.perigon.io/test' 'perigon-secret'
  Assert-Equal 'Perigon decodes UTF-8 JSON without a charset' $arabicCaption $wireResponse.results[0].caption
  Assert-Equal 'Perigon recognizes Arabic-only event captions' 1 @(ConvertFrom-PerigonPosts $wireResponse).Count
} finally {
  Set-Item Function:\Invoke-WebRequest $originalWebRequest
}
$script:PerigonPath = Join-Path $env:TEMP "daybook-perigon-test-$([guid]::NewGuid().ToString('N')).bin"
$script:perigonCalls = 0
$script:perigonFail = $false
function Get-PerigonResponse {
  param($Uri, $Key)
  $script:perigonCalls++
  if ($Uri -notmatch '^https://api\.perigon\.io/v1/social/instagram/posts\?keywords=' -or $Uri -notmatch '&keywords=' -or $Uri -notmatch '&country=JO&limit=100&from=([^&]+)$') { throw 'wrong Perigon request' }
  $from = [datetimeoffset]::Parse([uri]::UnescapeDataString($Matches[1]))
  if ([math]::Abs(([datetimeoffset]::UtcNow.AddDays(-7) - $from).TotalSeconds) -gt 10) { throw 'wrong Perigon date window' }
  if ($Key -ne 'perigon-secret') { throw 'wrong Perigon key' }
  if ($script:perigonFail) { throw 'request failed' }
  return $perigonPosts
}
try {
  $state = Read-PerigonState
  $state.key = 'perigon-secret'
  Write-PerigonState $state
  $firstPerigon = Get-PerigonLeads
  Assert-Equal 'Perigon makes one combined request' 1 $script:perigonCalls
  Assert-Equal 'Perigon returns matching leads' 2 @($firstPerigon.leads).Count
  $state = Read-PerigonState
  $state.leads[0].context = "Market $brokenArabic $emoji"
  Write-PerigonState $state
  $repaired = Get-PerigonLeads
  Assert-Equal 'Perigon repairs cached captions without another search' ("Market $arabicCaption $emoji") $repaired.leads[0].context
  Assert-Equal 'Perigon cache repair does not consume another request' 1 $script:perigonCalls
  $plainCache = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($script:PerigonPath), [Text.Encoding]::UTF8.GetBytes('PersonalAide.Perigon.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
  $persistedCache = [Text.Encoding]::UTF8.GetString($plainCache) | ConvertFrom-Json
  Assert-Equal 'Perigon persists repaired captions' ("Market $arabicCaption $emoji") $persistedCache.leads[0].context
  $originalEmbed = (Get-Command Get-InstagramEmbed).ScriptBlock
  $script:embedCalls = 0
  function Get-InstagramEmbed {
    param([string]$Url)
    $script:embedCalls++
    if ($Url -ne 'https://www.instagram.com/reel/legacy/embed/captioned/') { throw 'Unexpected Instagram URL' }
    return 'An art workshop in Amman'
  }
  try {
    $state = Read-PerigonState
    $state.leads = @([pscustomobject]@{ url = 'https://www.instagram.com/reel/legacy/'; kind = 'Possible workshop' })
    Write-PerigonState $state
    Assert-Equal 'Instagram context retrieves a saved entry' 'An art workshop in Amman' (Get-PerigonEntryContext 'https://www.instagram.com/reel/legacy/').context
    Assert-Equal 'Instagram context persists in Perigon cache' 'An art workshop in Amman' (Read-PerigonState).leads[0].context
    $null = Get-PerigonEntryContext 'https://www.instagram.com/reel/legacy/'
    Assert-Equal 'Instagram context does not re-fetch saved captions' 1 $script:embedCalls
    $rejected = $false
    try { $null = Get-PerigonEntryContext 'https://www.instagram.com/reel/not-saved/' } catch { $rejected = $true }
    Assert-Equal 'Instagram context rejects unsaved links' $true $rejected
    $rejected = $false
    try { $null = Get-PerigonEntryContext 'https://evil.example/reel/legacy/' } catch { $rejected = $true }
    Assert-Equal 'Instagram context rejects foreign URLs' $true $rejected
  } finally {
    Set-Item Function:\Get-InstagramEmbed $originalEmbed
    $state = Read-PerigonState
    $state.leads = @($firstPerigon.leads)
    Write-PerigonState $state
  }
  $null = Get-PerigonLeads
  Assert-Equal 'Perigon respects the 24-hour limit' 1 $script:perigonCalls
  Assert-Equal 'Perigon keeps existing results while limited' 2 @((Get-PerigonLeads).leads).Count
  $state = Read-PerigonState
  $state.leads += @(
    [pscustomobject]@{ url = 'https://www.instagram.com/reel/undated/'; publishedAt = '' },
    [pscustomobject]@{ url = 'https://www.instagram.com/reel/old/'; publishedAt = [datetimeoffset]::UtcNow.AddDays(-8).ToString('o') },
    [pscustomobject]@{ url = 'https://www.instagram.com/reel/future/'; publishedAt = [datetimeoffset]::UtcNow.AddDays(1).ToString('o') }
  )
  Write-PerigonState $state
  $filteredPerigon = Get-PerigonLeads
  Assert-Equal 'Perigon hides undated, old and future cached entries' 2 @($filteredPerigon.leads).Count
  Assert-Equal 'Perigon explains hidden undated entries' $true ([bool]($filteredPerigon.warnings -match 'no publication date'))
  Assert-Equal 'Perigon settings do not expose API key' $null (Get-PerigonSettings).PSObject.Properties['key']
  Assert-Equal 'Perigon key is not plaintext on disk' $false ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($script:PerigonPath)).Contains('perigon-secret'))
  $state = Read-PerigonState
  $state.attempts = @([datetime]::UtcNow.AddHours(-25).ToString('o'))
  Write-PerigonState $state
  $script:perigonFail = $true
  $failedPerigon = Get-PerigonLeads
  Assert-Equal 'Perigon reports errors' $true ([bool]($failedPerigon.warnings -match 'Could not search'))
  Assert-Equal 'Perigon retains saved leads on failure' 2 @($failedPerigon.leads).Count
  $null = Get-PerigonLeads
  Assert-Equal 'Perigon respects the limit after failure' 2 $script:perigonCalls
  $legacyPerigon = [pscustomobject]@{ key = 'perigon-secret'; attempts = @([datetime]::UtcNow.ToString('o')); leads = @([pscustomobject]@{ url = 'https://www.instagram.com/reel/india/' }); failed = $false }
  Write-PerigonState $legacyPerigon
  $scopedPerigon = Get-PerigonLeads
  Assert-Equal 'Perigon drops old unscoped results' 0 @($scopedPerigon.leads).Count
  Assert-Equal 'Perigon respects a recent legacy attempt' 2 $script:perigonCalls
  Assert-Equal 'Perigon explains cleared unscoped results after failure' $true ([bool]($scopedPerigon.warnings -match 'Previous results were cleared'))
  Assert-Equal 'Perigon keeps existing key during migration' 'perigon-secret' (Read-PerigonState).key
  $state = Read-PerigonState
  $state.attempts = @([datetime]::UtcNow.AddHours(-25).ToString('o'))
  Write-PerigonState $state
  $script:perigonFail = $false
  $rescannedPerigon = Get-PerigonLeads
  Assert-Equal 'Perigon rescans after the limit expires' 3 $script:perigonCalls
  Assert-Equal 'Perigon returns new scoped results' 2 @($rescannedPerigon.leads).Count
  Assert-Equal 'Perigon clears migration warning after success' $false ([bool]($rescannedPerigon.warnings -match 'Previous results were cleared'))
  $state = Read-PerigonState
  $state.attempts = @()
  $state | Add-Member -NotePropertyName nextAttemptAt -NotePropertyValue ([datetimeoffset]::UtcNow.AddMinutes(10).ToString('o')) -Force
  Write-PerigonState $state
  $locked = Get-PerigonLeads
  Assert-Equal 'Perigon unlock time blocks an otherwise available scan' 3 $script:perigonCalls
  Assert-Equal 'Perigon displays the scheduled unlock' $true ([bool]($locked.warnings -match 'next Perigon search is available'))
  $state = Read-PerigonState
  $state.attempts = @([datetimeoffset]::UtcNow.ToString('o'))
  $state.nextAttemptAt = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')
  Write-PerigonState $state
  $null = Get-PerigonLeads
  Assert-Equal 'Perigon scans at the one-time unlock despite a recent attempt' 4 $script:perigonCalls
  Assert-Equal 'Perigon consumes the one-time unlock' $null (Read-PerigonState).nextAttemptAt
  $null = Get-PerigonLeads
  Assert-Equal 'Perigon restores the 24-hour limit after the unlocked scan' 4 $script:perigonCalls
  $state = Read-PerigonState
  $state.nextAttemptAt = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')
  Write-PerigonState $state
  $script:perigonFail = $true
  $null = Get-PerigonLeads
  $null = Get-PerigonLeads
  Assert-Equal 'Perigon restores the 24-hour limit after a failed unlocked scan' 5 $script:perigonCalls
  $state = Read-PerigonState
  $state.nextAttemptAt = 'invalid'
  Write-PerigonState $state
  $invalidUnlockRejected = $false
  try { $null = Get-PerigonLeads } catch { $invalidUnlockRejected = $true }
  Assert-Equal 'Perigon rejects invalid saved unlock times' $true $invalidUnlockRejected
} finally {
  if (Test-Path -LiteralPath $script:PerigonPath) { Remove-Item -LiteralPath $script:PerigonPath -Force }
}

$rss = '<rss><channel><item><title>One</title><link>https://a.test/1</link><description>&lt;b&gt;Hi&lt;/b&gt; there</description></item><item><title>No link</title></item><item><title>Two</title><link>https://a.test/2</link></item></channel></rss>'
$items = @(ConvertFrom-RssFeed -Content $rss -Topic 'world' -Source 'Test')
Assert-Equal 'rss skips item without link' 2 $items.Count
Assert-Equal 'rss strips html' 'Hi there' $items[0].summary

$rssMedia = '<rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>Iran update</title><link>https://example.test/1</link><description>Tehran news</description><media:thumbnail url="https://s.france24.com/media/test.jpg"/><source url="https://s.france24.com/media/test.jpg">Photo credit</source></item><item><title>Other</title><link>https://example.test/2</link><media:thumbnail url="https://other.example/test.jpg"/></item></channel></rss>'
$mediaItems = @(ConvertFrom-RssFeed -Content $rssMedia -Topic 'iran' -Source 'France 24')
Assert-Equal 'rss image kept' 'https://s.france24.com/media/test.jpg' $mediaItems[0].image
Assert-Equal 'rss image credit kept' 'Photo credit' $mediaItems[0].imageCredit
Assert-Equal 'other image hosts supported' 'https://other.example/test.jpg' $mediaItems[1].image
Assert-Equal 'images work for any source' 'https://s.france24.com/media/test.jpg' (@(ConvertFrom-RssFeed -Content $rssMedia -Topic 'jordan' -Source 'Jordan News')[0].image)
$rssImages = '<rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>Media</title><link>https://example.test/1</link><media:content medium="image" url="https://images.wsj.net/picture"><media:credit>Photographer</media:credit></media:content></item><item><title>Enclosure</title><link>https://example.test/2</link><media:content medium="video" url="https://cdn.example/video.mp4"/><enclosure type="image/jpeg" url="https://cdn.example/photo.jpg"/></item><item><title>HTML</title><link>https://example.test/3</link><description><![CDATA[<img src="https://cdn.example/other.jpg?x=1&amp;y=2">]]></description></item><item><title>None</title><link>https://example.test/4</link><enclosure type="audio/mpeg" url="https://cdn.example/audio.mp3"/></item></channel></rss>'
$imageItems = @(ConvertFrom-RssFeed -Content $rssImages -Source 'Test')
Assert-Equal 'media content image' 'https://images.wsj.net/picture' $imageItems[0].image
Assert-Equal 'media content credit' 'Photographer' $imageItems[0].imageCredit
Assert-Equal 'image enclosure skips video' 'https://cdn.example/photo.jpg' $imageItems[1].image
Assert-Equal 'description image decoded' 'https://cdn.example/other.jpg?x=1&y=2' $imageItems[2].image
Assert-Equal 'non-image enclosure omitted' '' $imageItems[3].image
Assert-Equal 'local image rejected' '' (ConvertTo-FeedImageUrl 'https://127.0.0.1/image.jpg')
Assert-Equal 'insecure image rejected' '' (ConvertTo-FeedImageUrl 'http://example.com/image.jpg')
Assert-Equal 'credentials in image URL rejected' '' (ConvertTo-FeedImageUrl 'https://user@example.com/image.jpg')
$invalidRssRejected = $false
try { $null = @(ConvertFrom-RssFeed -Content '<html/>' -Source 'Test') } catch { $invalidRssRejected = $true }
Assert-Equal 'invalid RSS rejected' $true $invalidRssRejected

$script:BriefingCache = [hashtable]::Synchronized(@{})
function Invoke-WebRequest { param($Method, $Uri, [switch]$UseBasicParsing, $TimeoutSec, $Headers) return @{ Content = $rssMedia } }
$iranItems = @(Get-Briefing 'iran')
Assert-Equal 'topic filters regional feed' 1 $iranItems.Count
Assert-Equal 'topic keeps matching article' 'Iran update' $iranItems[0].title
$worldItems = @(Get-Briefing 'world')
Assert-Equal 'world retains broad feed' 2 $worldItems.Count
$unsupportedRejected = $false
try { $null = Get-Briefing 'other' } catch { $unsupportedRejected = $true }
Assert-Equal 'unsupported topic rejected' $true $unsupportedRejected
$aljazeeraItems = @(Get-NewsFeed 'aljazeera')
Assert-Equal 'multi-source feed names publisher' 'Al Jazeera' $aljazeeraItems[0].source
$royaHtml = '<a href="/news/123"><img alt="photo"></a><a href="/news/123">Jordan &amp; neighbours</a><a href="/news/123">Duplicate</a><a href="https://other.example/news/124">Foreign link</a>'
$royaItems = @(ConvertFrom-RoyaJordanNews $royaHtml)
Assert-Equal 'Roya extracts and deduplicates Jordan headlines' 1 $royaItems.Count
Assert-Equal 'Roya decodes headline' 'Jordan & neighbours' $royaItems[0].title
Assert-Equal 'Roya uses canonical news link' 'https://en.royanews.tv/news/123' $royaItems[0].url
$badRoya = $false
try { $null = @(ConvertFrom-RoyaJordanNews '<html>Unavailable</html>') } catch { $badRoya = $true }
Assert-Equal 'Roya reports unrecognized response' $true $badRoya
function Invoke-WebRequest { param($Method, $Uri, [switch]$UseBasicParsing, $TimeoutSec, $Headers) return @{ Content = $royaHtml } }
$royaFeed = @(Get-NewsFeed 'roya-jordan')
Assert-Equal 'Roya is available as a news feed' 'Roya News' $royaFeed[0].source
$unsupportedFeedRejected = $false
try { $null = Get-NewsFeed 'unknown' } catch { $unsupportedFeedRejected = $true }
Assert-Equal 'unsupported feed rejected' $true $unsupportedFeedRejected

$googleRss = '<rss><channel><item><title>News - Reuters</title><link>https://news.google.com/rss/articles/123</link><source url="https://www.reuters.com">Reuters</source></item><item><title>Wrong source - Other</title><link>https://news.google.com/rss/articles/456</link><source url="https://other.example">Other</source></item><item><title>Wrong link - Reuters</title><link>https://other.example/789</link><source url="https://www.reuters.com">Reuters</source></item></channel></rss>'
$googleItems = @(ConvertFrom-GoogleNewsFeed $googleRss 'Reuters' 'reuters.com')
Assert-Equal 'Google News verifies publisher and link hosts' 1 $googleItems.Count
Assert-Equal 'Google News removes duplicate publisher suffix' 'News' $googleItems[0].title
Assert-Equal 'Google News attribution is explicit' 'Reuters via Google News' $googleItems[0].source
$badGoogle = $false
try { $null = @(ConvertFrom-GoogleNewsFeed '<html/>' 'Reuters' 'reuters.com') } catch { $badGoogle = $true }
Assert-Equal 'Google News rejects malformed feeds' $true $badGoogle

$jordanWord = -join @(0x0627, 0x0644, 0x0623, 0x0631, 0x062f, 0x0646 | ForEach-Object { [char]$_ })
$script:newsTestRss = "<rss><channel><item><title>$jordanWord</title><link>https://alghad.com/Section-199/story</link></item><item><title>Other</title><link>https://alghad.com/Section-180/story</link></item></channel></rss>"
function Invoke-WebRequest { param($Method, $Uri, [switch]$UseBasicParsing, $TimeoutSec, $Headers) $script:newsTestRequests++; return @{ Content = $script:newsTestRss } }
$script:BriefingCache.Clear()
$script:newsTestRequests = 0
Assert-Equal 'Al Ghad keeps Jordan section only' 1 @(Get-NewsFeed 'al-ghad').Count
Assert-Equal 'news feed cache avoids redundant requests' 1 $script:newsTestRequests
Assert-Equal 'forced news refresh bypasses the cache' 1 @(Get-NewsFeed 'al-ghad' -Force).Count
Assert-Equal 'forced news refresh requests the source again' 2 $script:newsTestRequests
Assert-Equal '7iber keeps Jordan keyword matches only' 1 @(Get-NewsFeed '7iber').Count
Assert-Equal 'BBC feed is registered' 'BBC News' @(Get-NewsFeed 'bbc-world')[0].source
Assert-Equal 'Financial Times feed is registered' 'Financial Times' @(Get-NewsFeed 'ft-business')[0].source
$script:newsTestRss = $googleRss
Assert-Equal 'Reuters feed is registered' 'Reuters via Google News' @(Get-NewsFeed 'reuters')[0].source

$jordanPublishers = @(
  @{ Id = 'al-mamlaka'; Name = 'Al Mamlaka'; HostName = 'almamlakatv.com' },
  @{ Id = 'al-rai'; Name = 'Al Rai'; HostName = 'alrai.com' },
  @{ Id = 'ad-dustour'; Name = 'Ad-Dustour'; HostName = 'addustour.com' },
  @{ Id = 'khaberni'; Name = 'Khaberni'; HostName = 'khaberni.com' },
  @{ Id = 'jordan-zad'; Name = 'Jordan Zad'; HostName = 'jordanzad.com' },
  @{ Id = 'ammon-news'; Name = 'Ammon News'; HostName = 'ammonnews.net' },
  @{ Id = 'al-wakaai'; Name = 'Al Wakaai'; HostName = 'alwakaai.com' },
  @{ Id = 'nabaa-jordan'; Name = 'Nabaa Jordan'; HostName = 'nabaajordan.com' },
  @{ Id = 'saraya-news'; Name = 'Saraya News'; HostName = 'sarayanews.com' }
)
function Invoke-WebRequest {
  param($Method, $Uri, [switch]$UseBasicParsing, $TimeoutSec, $Headers)
  $script:newsTestUri = $Uri
  return @{ Content = $script:newsTestRss }
}
foreach ($publisher in $jordanPublishers) {
  $hostName = $publisher.HostName
  $script:newsTestRss = "<rss><channel><item><title>Headline - Publisher</title><link>https://news.google.com/rss/articles/123</link><source url='https://www.$hostName'>Publisher</source></item><item><title>Other - Other</title><link>https://news.google.com/rss/articles/456</link><source url='https://other.example'>Other</source></item></channel></rss>"
  $articles = @(Get-NewsFeed $publisher.Id -Force)
  Assert-Equal "$($publisher.Id) verifies publisher" 1 $articles.Count
  Assert-Equal "$($publisher.Id) attributes source" "$($publisher.Name) via Google News" $articles[0].source
  Assert-Equal "$($publisher.Id) queries its own domain" $true ($script:newsTestUri -like "*site%3A$hostName*")
}

Assert-Equal 'coordinate valid' 40.7 (ConvertTo-Coordinate '40.7' -90 90)
Assert-Equal 'coordinate out of range' '' (ConvertTo-Coordinate '95' -90 90)
Assert-Equal 'coordinate not a number' '' (ConvertTo-Coordinate 'abc' -90 90)

$script:AuthTransactions = [hashtable]::Synchronized(@{})
$script:AuthTransactions['old'] = @{ Created = [DateTime]::UtcNow.AddMinutes(-30) }
$script:AuthTransactions['new'] = @{ Created = [DateTime]::UtcNow }
Remove-ExpiredAuthTransactions
Assert-Equal 'expired transaction removed' 1 $script:AuthTransactions.Count
Assert-Equal 'fresh transaction kept' $true $script:AuthTransactions.ContainsKey('new')

$script:ApiCache = [hashtable]::Synchronized(@{})
$script:calls = 0
$null = Get-CachedValue 'k' 5 { $script:calls++; 'v' }
$null = Get-CachedValue 'k' 5 { $script:calls++; 'v' }
Assert-Equal 'cache producer runs once' 1 $script:calls

$tmp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
  Write-FileAtomic -Path $tmp -Bytes ([Text.Encoding]::UTF8.GetBytes('one'))
  Write-FileAtomic -Path $tmp -Bytes ([Text.Encoding]::UTF8.GetBytes('two'))
  Assert-Equal 'atomic write replaces content' 'two' ([IO.File]::ReadAllText($tmp))
  Assert-Equal 'no temp files left' 0 @(Get-ChildItem "$tmp.*.tmp" -ErrorAction SilentlyContinue).Count
} finally {
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}

function Get-AccessToken($Provider) { return 'test-token' }
function Invoke-GmailApiRequest($Uri, $Headers) {
  Assert-Equal 'Gmail unread endpoint' 'https://gmail.googleapis.com/gmail/v1/users/me/labels/INBOX' $Uri
  return @{ messagesUnread = 12 }
}
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $TimeoutSec)
  Assert-Equal 'Outlook unread endpoint' 'https://graph.microsoft.com/v1.0/me/mailFolders/inbox?$select=unreadItemCount' $Uri
  return @{ unreadItemCount = 4 }
}
Assert-Equal 'Gmail unread count' 12 (Get-UnreadCount 'google')
Assert-Equal 'Outlook unread count' 4 (Get-UnreadCount 'microsoft')
function Invoke-GmailApiRequest($Uri, $Headers) { return @{} }
$invalidRejected = $false
try { $null = Get-UnreadCount 'google' } catch { $invalidRejected = $true }
Assert-Equal 'missing unread count rejected' $true $invalidRejected
function Invoke-GmailApiRequest($Uri, $Headers) {
  if ($Uri -like '*pageToken=*') { return @{ messages = @(@{ id = 'g2' }) } }
  return @{ messages = @(@{ id = 'g1' }); nextPageToken = 'next' }
}
Assert-Equal 'Gmail unread pagination' 'g1,g2' (@(Get-UnreadMessageIds 'google') -join ',')
Assert-Equal 'Second Gmail uses Gmail unread pagination' 'g1,g2' (@(Get-UnreadMessageIds 'google2') -join ',')
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $TimeoutSec)
  if ($Uri -like '*skiptoken*') { return @{ value = @(@{ id = 'm2' }) } }
  return @{ value = @(@{ id = 'm1' }); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages?$skiptoken=next' }
}
Assert-Equal 'Outlook unread pagination' 'm1,m2' (@(Get-UnreadMessageIds 'microsoft') -join ',')
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $TimeoutSec)
  return @{ value = @(); '@odata.nextLink' = 'https://evil.example/steal' }
}
$invalidLinkRejected = $false
try { $null = @(Get-UnreadMessageIds 'microsoft') } catch { $invalidLinkRejected = $true }
Assert-Equal 'untrusted pagination link rejected' $true $invalidLinkRejected

$script:ClientIds = @{ google = 'test-client'; googleSecret = 'test-secret'; microsoft = 'test-ms' }
$script:GoogleRedirect = 'http://127.0.0.1:12345'
$script:TokenStore = [hashtable]::Synchronized(@{ google = [pscustomobject]@{ access_token = 'first-token'; refresh_token = 'first-refresh'; expires_at = 9999999999; email = 'first@example.test' } })
$script:AuthTransactions = [hashtable]::Synchronized(@{})
$mockResponse = New-Object PSObject
$mockResponse | Add-Member -NotePropertyName RedirectUrl -NotePropertyValue ''
$mockResponse | Add-Member -MemberType ScriptMethod -Name Redirect -Value { param($url) $this.RedirectUrl = $url }
Start-ProviderAuthorization ([pscustomobject]@{ Response = $mockResponse }) 'google2'
Assert-Equal 'Second Gmail prompts for account selection' $true ($mockResponse.RedirectUrl -match 'prompt=consent%20select_account')
Assert-Equal 'Second Gmail authorization records the correct slot' 'google2' (@($script:AuthTransactions.Values)[0].Provider)
$script:AuthTransactions['teststate'] = @{ Provider = 'google2'; Verifier = 'test-verifier'; Created = [datetime]::UtcNow }
function Invoke-ProviderTokenRequest($Provider, $Uri, $Form) {
  Assert-Equal 'Second Gmail uses Google token endpoint' 'https://oauth2.googleapis.com/token' $Uri
  Assert-Equal 'Second Gmail includes Google client secret' 'test-secret' $Form.client_secret
  return @{ access_token = 'second-token'; refresh_token = 'second-refresh'; expires_in = 3600 }
}
function Invoke-GmailApiRequest($Uri, $Headers) {
  Assert-Equal 'Second Gmail loads identity with its own token' 'Bearer second-token' $Headers.Authorization
  if ($Uri -like '*/profile') { return @{ emailAddress = 'second@example.test' } }
  return @{ messages = @(@{ id = 'message2' }) }
}
function Save-TokenStore {}
$authContext = [pscustomobject]@{ Request = [pscustomobject]@{ QueryString = @{ state = 'teststate'; code = 'test-code' } } }
Assert-Equal 'Second Gmail authorization completes in its own slot' 'google2' (Complete-ProviderAuthorization $authContext)
Assert-Equal 'Existing Gmail token remains intact' 'first-token' $script:TokenStore.google.access_token
Assert-Equal 'Second Gmail identity is retained' 'second@example.test' $script:TokenStore.google2.email
function Get-AccessToken($Provider) { return [string]$script:TokenStore[$Provider].access_token }
function Get-GmailMessageDetails($Ids, $AccessToken) {
  Assert-Equal 'Second Gmail details use its token' 'second-token' $AccessToken
  return @([pscustomobject]@{ id = 'message2'; payload = @{ headers = @() }; snippet = 'preview'; labelIds = @('UNREAD') })
}
$secondMessage = @(Get-MailMessages 'google2' 10)[0]
Assert-Equal 'Second Gmail messages are isolated by mailbox' 'google2' $secondMessage.mailbox
Assert-Equal 'Second Gmail message links select the connected account' 'https://mail.google.com/mail/?authuser=second%40example.test#inbox/message2' $secondMessage.url
$script:TokenStore.google2.expires_at = 0
function Invoke-RestMethod {
  param($Method, $Uri, $ContentType, $Body, $TimeoutSec)
  Assert-Equal 'Second Gmail refresh uses its own refresh token' 'second-refresh' $Body.refresh_token
  Assert-Equal 'Second Gmail refresh includes Google client secret' 'test-secret' $Body.client_secret
  return @{ access_token = 'refreshed-second'; expires_in = 3600 }
}
Assert-Equal 'Second Gmail refresh succeeds' 'refreshed-second' (Get-AccessTokenCore 'google2')
Assert-Equal 'Second Gmail refresh retains identity' 'second@example.test' $script:TokenStore.google2.email
Assert-Equal 'Second Gmail refresh does not change original' 'first-token' $script:TokenStore.google.access_token

$probe = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$probe.Start()
try { $testPort = $probe.LocalEndpoint.Port } finally { $probe.Stop() }
$oldNoBrowser = $env:DAYBOOK_NO_BROWSER
$oldLocalAppData = $env:LOCALAPPDATA
$testAppData = Join-Path $env:TEMP "daybook-server-test-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testAppData | Out-Null
$env:LOCALAPPDATA = $testAppData
$env:DAYBOOK_NO_BROWSER = '1'
$testStateDir = Join-Path $testAppData 'PersonalAide'
New-Item -ItemType Directory -Path $testStateDir | Out-Null
$fixtureTokens = '{"google":{"access_token":"one"},"google2":{"access_token":"two"}}'
$tokenBytes = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($fixtureTokens), [Text.Encoding]::UTF8.GetBytes('PersonalAide.LocalTokens.v1'), [Security.Cryptography.DataProtectionScope]::CurrentUser)
[IO.File]::WriteAllBytes((Join-Path $testStateDir 'tokens.bin'), $tokenBytes)
$server = $null
try {
  $server = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$((Resolve-Path $serverPath).Path)`"", '-Port', "$testPort") -PassThru -WindowStyle Hidden
  $ready = $false
  for ($attempt = 0; $attempt -lt 40; $attempt++) {
    Start-Sleep -Milliseconds 250
    try {
      $request = [Net.HttpWebRequest]::Create("http://localhost:$testPort/api/status")
      $request.Timeout = 2000
      $response = $request.GetResponse()
      $response.Close()
      $ready = $true
      break
    } catch { if ($server.HasExited) { break } }
  }
  $responses = 0
  if ($ready) {
    for ($i = 0; $i -lt 4; $i++) {
      try {
        $request = [Net.HttpWebRequest]::Create("http://localhost:$testPort/api/status")
        $request.Timeout = 3000
        $response = $request.GetResponse()
        $response.Close()
        $responses++
      } catch { break }
    }
  }
  Assert-Equal 'listener responds to consecutive requests' 4 $responses
  if ($ready) {
    $base = "http://localhost:$testPort"
    $request = [Net.HttpWebRequest]::Create("$base/api/career-scan")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = 'http://example.test'
    $bytes = [Text.Encoding]::UTF8.GetBytes('{"cv":"test","preferences":""}')
    $request.ContentLength = $bytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($bytes, 0, $bytes.Length); $stream.Close()
    $foreignRejected = $false
    try { $response = $request.GetResponse(); $response.Close() } catch [Net.WebException] { $foreignRejected = [int]$_.Exception.Response.StatusCode -eq 403; $_.Exception.Response.Close() }
    Assert-Equal 'career scan rejects foreign origin' $true $foreignRejected
    $request = [Net.HttpWebRequest]::Create("$base/api/career-scan")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = $base
    $bytes = [Text.Encoding]::UTF8.GetBytes('{"cv":[],"preferences":""}')
    $request.ContentLength = $bytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($bytes, 0, $bytes.Length); $stream.Close()
    $invalidRejected = $false
    try { $response = $request.GetResponse(); $response.Close() } catch [Net.WebException] { $invalidRejected = [int]$_.Exception.Response.StatusCode -eq 400; $_.Exception.Response.Close() }
    Assert-Equal 'career scan rejects invalid profiles' $true $invalidRejected
    foreach ($asset in @('/pdfjs/pdf.mjs', '/pdfjs/pdf.worker.mjs', '/pdfjs/cmaps/78-H.bcmap', '/pdfjs/standard_fonts/FoxitSerif.pfb')) {
      $request = [Net.HttpWebRequest]::Create("$base$asset")
      $response = $request.GetResponse()
      try { Assert-Equal "PDF asset served: $asset" 200 ([int]$response.StatusCode) } finally { $response.Close() }
    }
    $request = [Net.HttpWebRequest]::Create("$base/api/disconnect?provider=google2")
    $request.Method = 'POST'; $request.Headers['Origin'] = $base; $request.ContentLength = 0
    $response = $request.GetResponse(); $response.Close()
    $request = [Net.HttpWebRequest]::Create("$base/api/status")
    $response = $request.GetResponse()
    $reader = New-Object IO.StreamReader($response.GetResponseStream())
    try { $mailStatus = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose(); $response.Close() }
    Assert-Equal 'Disconnecting second Gmail preserves first connection' $true $mailStatus.googleConnected
    Assert-Equal 'Disconnecting second Gmail removes only its slot' $false $mailStatus.google2Connected
    $request = [Net.HttpWebRequest]::Create("$base/api/hasdata/scan")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = $base
    $bytes = [Text.Encoding]::UTF8.GetBytes('{}')
    $request.ContentLength = $bytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($bytes, 0, $bytes.Length); $stream.Close()
    $hasDataDisabled = $false
    try { $response = $request.GetResponse(); $response.Close() } catch [Net.WebException] { $hasDataDisabled = [int]$_.Exception.Response.StatusCode -eq 410; $_.Exception.Response.Close() }
    Assert-Equal 'HasData scan is disabled' $true $hasDataDisabled
    $request = [Net.HttpWebRequest]::Create("$base/api/hasdata/settings")
    $hasDataSettingsDisabled = $false
    try { $response = $request.GetResponse(); $response.Close() } catch [Net.WebException] { $hasDataSettingsDisabled = [int]$_.Exception.Response.StatusCode -eq 410; $_.Exception.Response.Close() }
    Assert-Equal 'HasData settings are disabled' $true $hasDataSettingsDisabled
    $request = [Net.HttpWebRequest]::Create("$base/api/perigon/settings")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = $base
    $perigonBytes = [Text.Encoding]::UTF8.GetBytes('{"key":"fake-perigon-key"}')
    $request.ContentLength = $perigonBytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($perigonBytes, 0, $perigonBytes.Length); $stream.Close()
    $response = $request.GetResponse(); $response.Close()
    $request = [Net.HttpWebRequest]::Create("$base/api/perigon/settings")
    $response = $request.GetResponse()
    $reader = New-Object IO.StreamReader($response.GetResponseStream())
    try { $perigonJson = $reader.ReadToEnd(); $savedPerigon = $perigonJson | ConvertFrom-Json } finally { $reader.Dispose(); $response.Close() }
    Assert-Equal 'Perigon settings route saves configuration' $true $savedPerigon.configured
    Assert-Equal 'Perigon settings route never returns secret' $false $perigonJson.Contains('fake-perigon-key')
    $request = [Net.HttpWebRequest]::Create("$base/api/perigon/settings")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = 'http://example.test'
    $disconnectBytes = [Text.Encoding]::UTF8.GetBytes('{"disconnect":true}')
    $request.ContentLength = $disconnectBytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($disconnectBytes, 0, $disconnectBytes.Length); $stream.Close()
    $perigonForeignRejected = $false
    try { $response = $request.GetResponse(); $response.Close() } catch [Net.WebException] { $perigonForeignRejected = [int]$_.Exception.Response.StatusCode -eq 403; $_.Exception.Response.Close() }
    Assert-Equal 'Perigon settings reject foreign origin' $true $perigonForeignRejected
    $request = [Net.HttpWebRequest]::Create("$base/api/perigon/settings")
    $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Origin'] = $base
    $request.ContentLength = $disconnectBytes.Length
    $stream = $request.GetRequestStream(); $stream.Write($disconnectBytes, 0, $disconnectBytes.Length); $stream.Close()
    $response = $request.GetResponse(); $response.Close()
    $request = [Net.HttpWebRequest]::Create("$base/api/perigon/settings")
    $response = $request.GetResponse()
    $reader = New-Object IO.StreamReader($response.GetResponseStream())
    try { $disconnectedPerigon = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose(); $response.Close() }
    Assert-Equal 'Perigon disconnect removes key' $false $disconnectedPerigon.configured
  }
} finally {
  if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force }
  $env:DAYBOOK_NO_BROWSER = $oldNoBrowser
  $env:LOCALAPPDATA = $oldLocalAppData
  $testState = Join-Path $testAppData 'PersonalAide\hasdata.bin'
  if (Test-Path -LiteralPath $testState) { Remove-Item -LiteralPath $testState -Force }
  $testState = Join-Path $testAppData 'PersonalAide\perigon.bin'
  if (Test-Path -LiteralPath $testState) { Remove-Item -LiteralPath $testState -Force }
  $testState = Join-Path $testAppData 'PersonalAide\tokens.bin'
  if (Test-Path -LiteralPath $testState) { Remove-Item -LiteralPath $testState -Force }
  $testStateDir = Join-Path $testAppData 'PersonalAide'
  if (Test-Path -LiteralPath $testStateDir) { Remove-Item -LiteralPath $testStateDir -Force }
  foreach ($subdir in @('Microsoft\Windows\Caches', 'Microsoft\Windows', 'Microsoft')) {
    $testSubdir = Join-Path $testAppData $subdir
    if (Test-Path -LiteralPath $testSubdir) { Remove-Item -LiteralPath $testSubdir -Force }
  }
  Remove-Item -LiteralPath $testAppData -Force
}

$tailorKeywords = @(Get-CareerPostingKeywords 'Power BI Developer' 'Build Power BI dashboards and DAX measures on Microsoft Fabric. Strong SQL needed. Power BI certification valued.')
Assert-Equal 'tailoring keywords include the core skills' $true ([bool]($tailorKeywords -contains 'power bi' -and $tailorKeywords -contains 'dax' -and $tailorKeywords -contains 'sql'))
Assert-Equal 'keyword presence honours word boundaries' $true ([bool]((Test-CareerTermInText 'sql' 'I write SQL daily') -and -not (Test-CareerTermInText 'sql' 'nosqlish')))

if ($failures -gt 0) { Write-Host "$failures test(s) failed"; exit 1 }
Write-Host 'All server tests passed'
