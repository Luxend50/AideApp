# Daybook — Daily Brief

Daybook is a local personal-aide app with a source-first news brief, read-only Gmail and Outlook connections, an Amman forecast, and private career and iMSM study notes.

## Run on Windows

1. Install Windows PowerShell 5.1 or PowerShell 7.
2. From this folder, run:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\server.ps1
   ```

3. Daybook opens at `http://localhost:8787`. Keep the PowerShell window open while using it; press Ctrl+C to stop the server.

   You can also double-click `start.cmd`. To use another port, run `start.cmd -Port 9000` or set `DAYBOOK_PORT`. Outlook sign-in uses the redirect URI `http://localhost:8787/`, so register the new port in Microsoft Entra if you change it. Set `DAYBOOK_NO_BROWSER=1` to skip opening the browser.

## New features

- The news brief mixes RSS headlines from France 24, Al Jazeera, The Wall Street Journal, NPR, RT and Jordan News across Iran, the Middle East, US politics, Russia–Ukraine, Jordan, world news and a business/technology discovery feed. RT is Russian state-funded; some articles require a subscription. Topic matches use keywords and can be incomplete. The mix balances topics and publishers, not importance.
- Headlines shown in For you are excluded from the topic tabs. Both news views share the same selection until the brief is refreshed.
- Images supplied in news feeds are displayed with available photo credits for personal RSS reading. Images load directly from their hosts, which receive the viewer's IP address; feeds without usable images show text instead. Use of these feeds is for personal, non-commercial reading.
- Jordan events has a monthly calendar and links to direct eTathkara and Platinumlist listings, Wherepicks (including its Amman concert page), and the official Jordan Calendar via Plan Jordan. Platinumlist may restrict access or omit the date details needed for an event; inaccessible listings are reported, not bypassed. The app attempts to exclude parties using source categories and keywords; this filter and source coverage are incomplete. Multi-day ranges do not guarantee an event occurs daily. Check the original listing for the schedule, tickets and changes.
- Perigon entries can be added to the Jordan calendar using the date picker beside each entry, and removed from the calendar later. These entries are stored in this browser, remain separate from discarded leads, and are not included in profile backups. The chosen date is not verified.
- Optional [Perigon Instagram search](https://perigon.io/docs/api/social-instagram-posts-api) is configured in **Connections & settings** with a Perigon API key; no Instagram password or organizer handles are needed. One query combines English and Arabic Jordan event terms with Perigon's Jordan location filter and returns the first page of public posts and Reels published in the last seven days; posts without a Jordan location tag may be missed. Cached entries without a publication timestamp are hidden until a new search can verify their age. Caption, transcript and on-screen text are checked for event leads when available; short excerpts provide context, and categories are keyword-based. For cached entries without context, **Get missing context from Instagram** requests public captions directly from Instagram without Perigon credits; unavailable or restricted captions remain unavailable. Discard hides an entry in the current browser, including on later searches. Daybook attempts at most one query per rolling 24 hours when events are opened or **Refresh Perigon events** is clicked, including after failures; **Refresh events** only refreshes the other event sources. There is no background schedule. Perigon charges 3 credits per successful request. Its starter credits are one-time. Results are unverified, incomplete and may include past or unrelated events; confirm details in Instagram.
- Weather location can be changed in Settings (Open-Meteo place search); news and weather refresh every 10 minutes. Mail and unread inbox counts (combined and per mailbox) are fetched once per session unless you press Refresh or load more messages.
- In the inbox, **Mark all as read here** marks the selected mailbox's currently counted unread messages as read only in this browser. Gmail and Outlook are unchanged. Daybook retrieves unread message identifiers to maintain local counts, which can take longer for large inboxes. Disconnecting a mailbox clears its local read marks.
- Select unread messages with their checkboxes, then choose **Mark selected as read** to mark only those messages locally.
- Study tasks can be added, edited and deleted. Settings can export/import notes, tasks, location and job keywords as JSON.
- Career page searches remote roles on Remotive (only your keywords are sent). Endpoints: `/api/geocode?q=`, `/api/jobs?q=`, `/api/weather?lat=&lon=`, `/api/messages?limit=`.
- The Dark mode button switches between light and dark and remembers your choice. Before a choice is made, the app follows your system setting.

## Tests

`npm test` (Node 20+) runs client tests; `npm run test:server` runs PowerShell server tests.

## Connect Gmail or Outlook

Each provider requires an OAuth client for this local app. Google sign-in uses Authorization Code + PKCE and a random `127.0.0.1` loopback callback. Enter the Google client ID and secret once in **Connections & settings**. Daybook stores the secret with Windows DPAPI for your Windows user and sends it only to Google’s token endpoint during authentication and refresh. The full client ID stays in the local app configuration for OAuth; the browser receives only its last four digits.

### Gmail

1. In [Google Cloud Console](https://console.cloud.google.com/), select or create a project and enable the Gmail API.
2. Configure the OAuth consent screen. Add your Google account as a test user if the app is in testing.
3. Create a standard OAuth client with application type **Desktop app**. Do not select the AI-powered-agent option. Download the client JSON file.
4. Copy `client_id` and `client_secret` from the JSON into the matching fields in Daybook’s **Connections & settings**, then select **Connect Gmail**. The fields clear and collapse after saving; the secret is protected with DPAPI.
5. To add another mailbox, select **Connect Gmail 2** and choose a different Google account. If the consent screen is in testing, add the second account as a test user too. Each mailbox has its own inbox, unread marks and disconnect button.

Daybook requests the `gmail.readonly` scope to show recent inbox metadata and short previews. Google classifies this as a restricted scope; publishing this app broadly may require verification and security review.

### Outlook / Microsoft 365

1. In [Microsoft Entra](https://entra.microsoft.com/), create an app registration for the account types you want to use.
2. Add the **Mobile and desktop applications** platform with redirect URI `http://localhost:8787/`.
3. Allow public client flows and add delegated `Mail.Read` permission.
4. Paste the Application (client) ID into Daybook’s Microsoft field and save. Then select **Connect Outlook**. This public-client flow does not use a client secret.

Organization policies may require administrator consent.

## Data and limitations

- The local PowerShell server listens on localhost. Mail requests go directly to Google or Microsoft. News headlines come from the RSS feeds listed above. Event listings are fetched from eTathkara, Platinumlist, Wherepicks and Plan Jordan; Amman weather comes from Open-Meteo.
- News feeds and event listings are cached locally for 10 minutes. Headlines and short publisher summaries link to the original reports; Daybook does not generate or verify them. Jordan government alerts and legal notices are not integrated yet.
- HasData is disabled and no requests are made to it. An existing encrypted HasData state file at `%LOCALAPPDATA%\PersonalAide\hasdata.bin` is left in place.
- Perigon requests send Jordan event search terms and the API key to Perigon. Fetching missing context sends the saved public post URLs directly to Instagram, which receives the viewer's IP address. Its key, last request timestamp and saved leads (including excerpts up to 320 characters) are protected by Windows DPAPI for the current Windows user at `%LOCALAPPDATA%\PersonalAide\perigon.bin`; the key is never returned to the browser. Discarded entry URLs are stored separately in this browser. Disconnect removes the key and cached leads while retaining the timestamp to enforce the limit. Review [Perigon's privacy policy](https://perigon.io/privacy) for provider-side handling.
- Mail previews are read-only. Daybook does not read or store full message bodies, and it cannot send or modify messages.
- OAuth tokens are encrypted with Windows DPAPI for the current Windows user and stored at `%LOCALAPPDATA%\PersonalAide\tokens.bin`.
- Google and Microsoft client IDs are stored locally at `%LOCALAPPDATA%\PersonalAide\client-ids.json`; only the last four digits are returned to the browser. The full IDs are required for OAuth and are not secrets.
- Google’s client secret is encrypted with Windows DPAPI at `%LOCALAPPDATA%\PersonalAide\google-client-secret.bin`. It is never returned to the browser after saving. Google access and refresh tokens remain encrypted with Windows DPAPI in `tokens.bin`.
- Career notes, goals, study tasks, and notes are stored in browser local storage. CV file ingestion, job-board search, scheduled searches, course integrations, and remote AI are not implemented. Profile and study data are not uploaded.
- The **Disconnect** button removes that provider’s saved token from this device. To revoke Daybook’s authorization too, remove it from the Google or Microsoft account’s app permissions.

Do not expose the local server to the network. This is a local personal app, not a hardened multi-user deployment.
