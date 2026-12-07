# Account deletion and Sign in with Apple

Apple asks every app that offers account deletion and Sign in with Apple to also revoke the
app's Apple tokens when an account is deleted
([Apple: revoke tokens](https://developer.apple.com/documentation/sign_in_with_apple/revoke_tokens)).
The signing key needed to do that must never ship in the app, so revoking happens on the server
in the `delete-account` edge function (`supabase/functions/delete-account/index.ts`).

## What the app does

1. Profile → Delete Account. For an account signed in with Apple, the app asks Apple to confirm
   once more (`AppleSignIn.freshAuthorizationCode()`), which yields a single-use authorization
   code that expires after five minutes. Cancelling that sheet cancels the deletion.
2. It calls `delete-account` with the person's session and
   `{ appleAuthorizationCode, appleClientId: <bundle id> }`.
3. The function takes the caller from their session token (never from the body), exchanges the
   code with Apple for a refresh token, revokes it, then runs `delete_my_account` as the caller.
   A failed revoke is logged (no code or token) and the deletion still goes ahead.
4. **Until the function is deployed** the call answers 404 and the app runs `delete_my_account`
   itself: the account and its data are deleted, but Apple's tokens are not revoked.
5. The app then removes the session from this device and clears the account's local copy.

No service-role key is involved: `delete_my_account` (`supabase/schema.sql`) only ever deletes
`auth.uid()`.

## Owner steps (release blocker for a build that offers Sign in with Apple)

Nothing here is deployed by the app's build or by any script in this repo.

1. **Create a Sign in with Apple key.** developer.apple.com → Certificates, Identifiers &
   Profiles → Keys → +, tick *Sign in with Apple*, Configure → primary App ID
   `com.danielguzman.waypoint.mapbox` (team Q9AGJR7SC5). Download `AuthKey_<KEYID>.p8` (it can
   only be downloaded once) and note the Key ID. Keep the file out of every repo.
2. **Set the function's secrets** (Supabase project "Waypoint iOS"):
   ```sh
   supabase secrets set \
     APPLE_TEAM_ID=Q9AGJR7SC5 \
     APPLE_CLIENT_ID=com.danielguzman.waypoint.mapbox,com.danielguzman.waypoint \
     APPLE_KEY_ID=<KEYID> \
     APPLE_PRIVATE_KEY="$(cat AuthKey_<KEYID>.p8)"
   ```
   `APPLE_CLIENT_ID` lists every bundle id that signs in to the project. The Mapbox (Kova Maps)
   and MapKit apps share it, and a code can only be exchanged under the bundle id it was issued
   to. The app sends its own; an unlisted one falls back to the first entry.
3. **Deploy:** `supabase functions deploy delete-account` (JWT verification stays on).
4. **Check** with a throwaway Apple account on a TestFlight build: delete the account, then
   Settings → [your name] → Sign-In & Security → Sign in with Apple should no longer list Kova
   Maps. The function's logs must show no `Apple revoke failed` line.
5. **Delete the local `.p8`** once it's stored somewhere safe (a password manager).

The MapKit app (`main`) has its own copy of this function from commit `f4e94e37`, which reads a
single `APPLE_CLIENT_ID`. Deploy only one of the two to the shared project, this one.
