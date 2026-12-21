# Daybook — Daily Brief

Daybook is a local personal-aide app with a source-first news brief, read-only Gmail and Outlook connections, an Amman forecast, and private career and iMSM study notes.

## Run on Windows

1. Install Windows PowerShell 5.1 or PowerShell 7.
2. From this folder, run:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\server.ps1
   ```

3. Daybook opens at `http://localhost:8787`. Keep the PowerShell window open while using it; press Ctrl+C to stop the server.

## Connect Gmail or Outlook

Each provider requires an OAuth client for this local app. Google sign-in uses Authorization Code + PKCE and a random `127.0.0.1` loopback callback. Enter the Google client ID and secret once in **Connections & settings**. Daybook stores the secret with Windows DPAPI for your Windows user and sends it only to Google’s token endpoint during authentication and refresh. The full client ID stays in the local app configuration for OAuth; the browser receives only its last four digits.

### Gmail

1. In [Google Cloud Console](https://console.cloud.google.com/), select or create a project and enable the Gmail API.
2. Configure the OAuth consent screen. Add your Google account as a test user if the app is in testing.
3. Create a standard OAuth client with application type **Desktop app**. Do not select the AI-powered-agent option. Download the client JSON file.
4. Copy `client_id` and `client_secret` from the JSON into the matching fields in Daybook’s **Connections & settings**, then select **Connect Gmail**. The fields clear and collapse after saving; the secret is protected with DPAPI.

Daybook requests the `gmail.readonly` scope to show recent inbox metadata and short previews. Google classifies this as a restricted scope; publishing this app broadly may require verification and security review.

### Outlook / Microsoft 365

1. In [Microsoft Entra](https://entra.microsoft.com/), create an app registration for the account types you want to use.
2. Add the **Mobile and desktop applications** platform with redirect URI `http://localhost:8787/`.
3. Allow public client flows and add delegated `Mail.Read` permission.
4. Paste the Application (client) ID into Daybook’s Microsoft field and save. Then select **Connect Outlook**. This public-client flow does not use a client secret.

Organization policies may require administrator consent.

## Data and limitations

- The local PowerShell server listens on localhost. Mail requests go directly to Google or Microsoft. News headlines come from BBC News RSS feeds (World and Middle East) and Jordan News RSS (Jordan). Amman weather comes from Open-Meteo.
- News feeds are cached locally for 15 minutes. Headlines and short publisher summaries link to the original reports; Daybook does not generate or verify them. Jordan government alerts, legal notices, and official event listings are not integrated yet.
- Mail previews are read-only. Daybook does not read or store full message bodies, and it cannot send or modify messages.
- OAuth tokens are encrypted with Windows DPAPI for the current Windows user and stored at `%LOCALAPPDATA%\PersonalAide\tokens.bin`.
- Google and Microsoft client IDs are stored locally at `%LOCALAPPDATA%\PersonalAide\client-ids.json`; only the last four digits are returned to the browser. The full IDs are required for OAuth and are not secrets.
- Google’s client secret is encrypted with Windows DPAPI at `%LOCALAPPDATA%\PersonalAide\google-client-secret.bin`. It is never returned to the browser after saving. Google access and refresh tokens remain encrypted with Windows DPAPI in `tokens.bin`.
- Career notes, goals, study tasks, and notes are stored in browser local storage. CV file ingestion, job-board search, scheduled searches, course integrations, and remote AI are not implemented. Profile and study data are not uploaded.
- The **Disconnect** button removes that provider’s saved token from this device. To revoke Daybook’s authorization too, remove it from the Google or Microsoft account’s app permissions.

Do not expose the local server to the network. This is a local personal app, not a hardened multi-user deployment.
