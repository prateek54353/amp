# Last.fm integration

amp supports optional Last.fm scrobbling. It is disabled by default and requires each person to supply credentials for their own Last.fm API application.

## Set up

1. Create a Last.fm account if you do not already have one.
2. Register your own API application at https://www.last.fm/api/account/create. These are application credentials, not your Last.fm username or password.
3. Copy that application's API key and shared secret.
4. Last.fm currently requires a Pro subscription to create a new API application key. After creation, the scrobbling and authorization methods used by amp remain available without an active Pro subscription.
5. In amp, open **Settings → Last.fm** and enter both values.
6. Tap **Authorize with Last.fm**, approve amp in the browser, return to amp, and tap **I've authorized amp**.
7. Turn on **Enable scrobbling**.

API credentials and the Last.fm session key are stored in the iOS Keychain. They are not written to amp's source code or settings JSON. The authorization token is also kept in Keychain while authorization is pending.

## What gets sent

When enabled and connected, amp sends a now-playing update when a track starts or resumes. It scrobbles after at least half the track has been heard, or four minutes, whichever comes first; tracks 30 seconds or shorter are not scrobbled. Listening time is measured from actual playback time, not the seek position, so pausing and seeking do not inflate listening time.

Scrobbles that cannot be sent immediately are stored locally and retried when connectivity returns, periodically while amp is open, and when the app becomes active. Turning off scrobbling stops future tracking. Disconnecting removes the session key; removing credentials clears the Last.fm credentials and pending queue.

## Privacy

Last.fm receives the track metadata required for now-playing updates and scrobbles (artist, title, album when available, duration, track number when available, and the track's playback-start timestamp). No listening data is sent until the user supplies credentials, authorizes amp, and enables scrobbling.
