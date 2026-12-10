# Sign-in callback: App Link and custom scheme

Android sign-in is Supabase's browser **PKCE** flow (`FlowType.PKCE`). Google opens in a Custom
Tab; Supabase sends the browser back to one of two exact addresses with a one-time `code`; the
app redeems the code with the PKCE verifier it kept (sealed by the Android Keystore) before
leaving. A code caught by anyone else is useless without that verifier.

| Callback | When the app asks for it | Who can receive it |
| --- | --- | --- |
| `https://app.kovamaps.com/auth/android` | Android 12+ and the domain is **verified** for this install | Only Kova (verified App Link) |
| `com.kovamaps.android://login-callback` | Otherwise (older Android, or before verification) | Any app could register the scheme; PKCE makes the code worthless to it |

The app chooses at runtime (`AuthCallback.redirectUrl`), so sign-in keeps working on the custom
scheme until the steps below are done. Only these two addresses are accepted, exactly: same
scheme, host and path, no port, no user info, no fragment, one `code` parameter
(`AuthCallback.parse`). Anything else on app.kovamaps.com is not treated as a sign-in.

## Owner steps (live; not done by this branch)

Do them in this order. **Step 3 (the redirect URL) must be live before step 1 (assetlinks.json):**
once Android 12+ has verified the App Link the app asks Supabase to come back to
`https://app.kovamaps.com/auth/android`, and if that address is not on the allow-list yet
Supabase sends the browser to the Site URL instead and sign-in breaks on those phones.

1. **Serve `https://app.kovamaps.com/.well-known/assetlinks.json`** (kova-web, `public/.well-known/`),
   `Content-Type: application/json`, HTTP 200, no redirects:

   ```json
   [
     {
       "relation": ["delegate_permission/common.handle_all_urls"],
       "target": {
         "namespace": "android_app",
         "package_name": "com.kovamaps.android",
         "sha256_cert_fingerprints": [
           "87:A9:1E:35:A4:6D:E9:D3:D0:07:B4:A6:38:62:78:89:66:C7:18:5D:F3:3E:A1:68:FC:A5:84:BC:28:34:A4:11",
           "<Play App Signing key SHA-256 from Play Console → Setup → App signing, if Play re-signs the app>"
         ]
       }
     }
   ]
   ```

   The first fingerprint is the certificate that signed `android/release/kova-1.0.0-b3.apk`
   (`apksigner verify --print-certs`). If the app is distributed through Play with Play App
   Signing, add Play's app-signing certificate too (Play Console shows a ready-made
   assetlinks snippet). Debug builds are signed with the local debug key and will stay on the
   custom scheme unless its fingerprint is added as well.

2. **Serve a page at `https://app.kovamaps.com/auth/android`** for the rare browser that does not
   hand the link to the app: "Return to the Kova app to finish signing in." It must **not**
   read, log, or forward the `code` query parameter (no analytics on that route).

3. **(First.) Supabase → Authentication → URL Configuration → Redirect URLs**: keep
   `com.kovamaps.android://login-callback` and add `https://app.kovamaps.com/auth/android`
   (exact entries, no wildcards).

4. Check on a device: `adb shell pm get-app-links com.kovamaps.android` should list
   `app.kovamaps.com: verified`. Re-verify after changing the file:
   `adb shell pm verify-app-links --re-verify com.kovamaps.android`.

## Maps SDK key

The only Google key left in the APK is the Maps SDK for Android key in the manifest
(`com.google.android.geo.API_KEY`, from `MAPS_API_KEY` in `local.properties`). Anything in an
APK can be read, so in Google Cloud Console that key must be restricted to:

- **Application restriction:** Android apps — package `com.kovamaps.android` with the SHA-1 of
  every signing certificate (release `66:49:10:81:7D:A6:EF:EB:77:19:F5:39:CB:EE:C3:43:39:0F:F2:13`,
  Play App Signing's SHA-1 if used, and the debug key's for development).
- **API restriction:** Maps SDK for Android only.

Places, Routes and Gemini are no longer called with any key from the app: they go through the
Supabase `google` edge function (kova-web `docs/google-proxy.md`), which holds the server key.
The old unrestricted-API REST key that earlier builds shipped as `BuildConfig` should be
**rotated** once this build is the minimum supported version.
