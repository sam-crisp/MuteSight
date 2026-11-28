# SmartThings setup

The local `samsung` controller is faster and simpler. Use SmartThings if the
local API doesn't work with your TV, or if you want explicit mute/unmute with
no toggle drift.

## Quick test (24-hour token)

1. Create a personal access token at <https://account.smartthings.com/tokens> with device read and execute scopes.
   Tokens created after December 2024 expire after 24 hours.
2. Find your TV's device ID:
   ```
   curl -H "Authorization: Bearer $SMARTTHINGS_TOKEN" https://api.smartthings.com/v1/devices
   ```
3. Configure:
   ```yaml
   controller:
     type: smartthings
     smartthings:
       device_id: "<tv device id>"
       token_env: SMARTTHINGS_TOKEN
   ```
4. `set SMARTTHINGS_TOKEN=...` (PowerShell: `$env:SMARTTHINGS_TOKEN="..."`), then `mutesight test-tv`.

## Always-on (OAuth with refresh tokens)

Access tokens from OAuth also last about 24 hours, but MuteSight refreshes
them automatically using the refresh token.

1. Install the [SmartThings CLI](https://github.com/SmartThingsCommunity/smartthings-cli) and run
   `smartthings apps:create`. Choose an **OAuth-In** app, scopes `r:devices:*` and `x:devices:*`,
   and a redirect URI you control (e.g. `https://httpbin.org/get`). Note the client ID and secret.
2. In a browser, open
   `https://api.smartthings.com/oauth/authorize?client_id=<id>&response_type=code&redirect_uri=<uri>&scope=r:devices:*+x:devices:*`,
   approve, and copy the `code` from the redirect.
3. Exchange it:
   ```
   curl -u "<id>:<secret>" https://api.smartthings.com/oauth/token \
     -d "grant_type=authorization_code&client_id=<id>&code=<code>&redirect_uri=<uri>"
   ```
4. Save `smartthings-oauth.json`:
   ```json
   {"client_id": "<id>", "client_secret": "<secret>",
    "access_token": "<access_token>", "refresh_token": "<refresh_token>", "expires_at": 0}
   ```
5. Configure `oauth: {token_file: smartthings-oauth.json}`. MuteSight rewrites this file on every refresh. **Keep it out of git.**

SmartThings changes its developer flow from time to time; if a step above
doesn't match, check the current SmartThings developer docs.
