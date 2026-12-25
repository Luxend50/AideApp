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

- The news brief mixes headlines from France 24, Al Jazeera, The Wall Street Journal, NPR, RT, BBC News, Reuters, Financial Times, Jordan News, Roya News, Jordan Times, Al Ghad, 7iber, Petra, Al Mamlaka, Al Rai, Ad-Dustour, Khaberni, Jordan Zad, Ammon News, Al Wakaai, Nabaa Jordan, Saraya News, and the Iranian agencies Tehran Times, IRNA and Mehr (Iran topic) across Iran, the Middle East, US politics, Russia–Ukraine, Jordan, world news and a business/technology discovery feed. Reuters, Jordan Times, Petra and the nine added Jordanian publishers are searched through Google News; links pass through Google and its results are incomplete. The added Jordanian sources publish in Arabic and may include international stories. RT is Russian state-funded; Petra is Jordan's official news agency. Some articles require a subscription. Al Ghad's Jordan section and keyword-filtered 7iber headlines are in Arabic; the filtering can miss relevant reports. Topic matches use keywords and can be incomplete. The mix balances topics and publishers, not importance.
- Headlines from the last 24 hours are shown, with up to one hour of future clock skew allowed; older, undated and later-dated headlines are dropped. This uses the publication dates supplied by each source, so a quiet news day can leave a topic empty.
- After the featured headlines, stories with successfully loaded images appear before text-only stories, retaining their original order within each group.
- The brief filters exact and closely matching headlines across For you and all topic tabs. For you takes priority, followed by topics in their displayed order; headlines beyond a topic's display limit can still appear in a later topic. Similarity is heuristic and may miss duplicates or hide distinct stories. All topics share the same snapshot until the brief is refreshed.
- Images supplied in news feeds are displayed with available photo credits for personal RSS reading. Images load directly from their hosts, which receive the viewer's IP address; feeds without usable images show text instead. Use of these feeds is for personal, non-commercial reading.
- Jordan events has a monthly calendar and links to direct eTathkara, Platinumlist, Jo Vibe, Jordan Football Association, Tzkrti, Eventbrite and BOOK@ listings, Wherepicks (including its Amman concert page), and the official Jordan Calendar via Plan Jordan. Tzkrti uses its home-page carousels, Eventbrite uses its Jordan search page, and BOOK@ details are checked for a Jordan location and matching dates; not all listings will be included. Platinumlist may restrict access or omit the date details needed for an event; inaccessible listings are reported, not bypassed. The app attempts to exclude parties using source categories and keywords; this filter and source coverage are incomplete. Multi-day ranges do not guarantee an event occurs daily. Check the original listing for the schedule, tickets and changes.
- The events page also links to Jordan government archaeological-site ticketing, PetraPass, Prime Cinemas and Ticketmaster. These are links only, not calendar imports; Ticketmaster coverage of events in Jordan is unconfirmed.
- Perigon entries can be added to the Jordan calendar using the date picker beside each entry, and removed from the calendar later. These entries are stored in this browser, remain separate from discarded leads, and are not included in profile backups. The chosen date is not verified.
- Optional [Perigon Instagram search](https://perigon.io/docs/api/social-instagram-posts-api) is configured in **Connections & settings** with a Perigon API key; no Instagram password or organizer handles are needed. One query combines English and Arabic Jordan event terms with Perigon's Jordan location filter and returns the first page of public posts and Reels published in the last seven days; posts without a Jordan location tag may be missed. Cached entries without a publication timestamp are hidden until a new search can verify their age. Caption, transcript and on-screen text are checked for event leads when available; short excerpts provide context, and categories are keyword-based. For cached entries without context, **Get missing context from Instagram** requests public captions directly from Instagram without Perigon credits; unavailable or restricted captions remain unavailable. Discard hides an entry in the current browser, including on later searches. Daybook attempts at most one query per rolling 24 hours when events are opened or **Refresh Perigon events** is clicked, including after failures; **Refresh events** only refreshes the other event sources. There is no background schedule. Perigon charges 3 credits per successful request. Its starter credits are one-time. Results are unverified, incomplete and may include past or unrelated events; confirm details in Instagram.
- Perigon JSON is decoded as UTF-8. Saved captions with recognizable Arabic encoding corruption are repaired when loaded, without another Perigon request; text cut off before it was saved may not be fully recoverable.
- Weather location can be changed in Settings (Open-Meteo place search); news and weather refresh automatically every 10 minutes. **Refresh full brief** bypasses the news cache for all feeds. The topic refresh button bypasses the cache only for feeds used by the selected topic; **For you** uses feeds across all topics. Shared feeds can also update headlines in other topics. Mail and unread inbox counts (combined and per mailbox) are fetched once per session unless you press Refresh or load more messages.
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

- The local PowerShell server listens on localhost. Mail requests go directly to Google or Microsoft. News headlines come from the sources listed above; Google News receives requests for the publishers noted above and handles their article links. Event listings are fetched from eTathkara, Platinumlist, Wherepicks, Jo Vibe, the Jordan Football Association, Tzkrti, Eventbrite, BOOK@ and Plan Jordan; Amman weather comes from Open-Meteo.
- News feeds and individual event sources are cached locally for 10 minutes. Event sources and their detail pages load concurrently; results appear as sources finish. Previously loaded events remain visible during refresh, and unavailable sources are reported. Headlines and short publisher summaries link to the original reports; Daybook does not generate or verify them. Jordan government alerts and legal notices are not integrated yet.
- HasData is disabled and no requests are made to it. An existing encrypted HasData state file at `%LOCALAPPDATA%\PersonalAide\hasdata.bin` is left in place.
- Perigon requests send Jordan event search terms and the API key to Perigon. Fetching missing context sends the saved public post URLs directly to Instagram, which receives the viewer's IP address. Its key, last request timestamp and saved leads (including excerpts up to 320 characters) are protected by Windows DPAPI for the current Windows user at `%LOCALAPPDATA%\PersonalAide\perigon.bin`; the key is never returned to the browser. Discarded entry URLs are stored separately in this browser. Disconnect removes the key and cached leads while retaining the timestamp to enforce the limit. Review [Perigon's privacy policy](https://perigon.io/privacy) for provider-side handling.
- Mail previews are read-only. Daybook does not read or store full message bodies, and it cannot send or modify messages.
- OAuth tokens are encrypted with Windows DPAPI for the current Windows user and stored at `%LOCALAPPDATA%\PersonalAide\tokens.bin`.
- Google and Microsoft client IDs are stored locally at `%LOCALAPPDATA%\PersonalAide\client-ids.json`; only the last four digits are returned to the browser. The full IDs are required for OAuth and are not secrets.
- Google’s client secret is encrypted with Windows DPAPI at `%LOCALAPPDATA%\PersonalAide\google-client-secret.bin`. It is never returned to the browser after saving. Google access and refresh tokens remain encrypted with Windows DPAPI in `tokens.bin`.
- Career notes, goals, study tasks, and notes are stored in browser local storage. CV file ingestion, job-board search, scheduled searches, course integrations, and remote AI are not implemented. Profile and study data are not uploaded.
- The **Disconnect** button removes that provider’s saved token from this device. To revoke Daybook’s authorization too, remove it from the Google or Microsoft account’s app permissions.

Do not expose the local server to the network. This is a local personal app, not a hardened multi-user deployment.
