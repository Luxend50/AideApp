$ErrorActionPreference = 'Stop'
$serverPath = Join-Path $PSScriptRoot '..\server.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $serverPath), [ref]$null, [ref]$null)
$wanted = 'Get-LastFourDigits', 'Get-HttpStatusForError', 'ConvertFrom-RssFeed', 'Remove-ExpiredAuthTransactions', 'ConvertTo-Coordinate', 'Write-FileAtomic', 'Get-CachedValue', 'Get-UnreadCount', 'Get-UnreadMessageIds', 'Encode-QueryValue'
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

$rss = '<rss><channel><item><title>One</title><link>https://a.test/1</link><description>&lt;b&gt;Hi&lt;/b&gt; there</description></item><item><title>No link</title></item><item><title>Two</title><link>https://a.test/2</link></item></channel></rss>'
$items = @(ConvertFrom-RssFeed -Content $rss -Topic 'world' -Source 'Test')
Assert-Equal 'rss skips item without link' 2 $items.Count
Assert-Equal 'rss strips html' 'Hi there' $items[0].summary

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

if ($failures -gt 0) { Write-Host "$failures test(s) failed"; exit 1 }
Write-Host 'All server tests passed'
